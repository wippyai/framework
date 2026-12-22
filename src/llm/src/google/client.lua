local json = require("json")
local tool_arguments = require("tool_arguments")
local http_client = require("http_client")
local output = require("output")
local transport = require("transport")
local mapper = require("google_mapper")

local stream_redactors = setmetatable({}, { __mode = "k" })

local function redact_request_error(value, http_options, method)
    local configured_headers = {}
    for name in pairs(http_options.headers) do
        if name ~= "Accept" and (name ~= "Content-Type" or method == "GET") then
            configured_headers[name] = true
        end
    end
    return transport.redact_error(value, transport.request_secrets(http_options.headers, configured_headers))
end

type StreamInput = {
    stream: any,
    metadata: table?,
}

type StreamResult = {
    content: string,
    tool_calls: {any},
    finish_reason: string?,
    usage: any?,
    metadata: table,
}

type StreamCallbacks = {
    on_content: ((text: string) -> nil)?,
    on_tool_call: ((part: any) -> nil)?,
    on_thinking: ((text: string, kind: string?) -> nil)?,
    on_error: ((error_info: any) -> nil)?,
    on_done: ((result: StreamResult) -> nil)?,
}

local client = {
    _http_client = http_client
}

-- functionCall args are JSON the model wrote, so a null member in them is an
-- argument the model set. The response decode drops null members; args are
-- taken from a decode of the same body that keeps them as json.null.
local function keep_function_call_nulls(parsed: table, body: string): string?
    if not tool_arguments.preserves_nulls or type(parsed.candidates) ~= "table" then return nil end
    local with_nulls: any = nil
    for c, candidate in ipairs(parsed.candidates) do
        local parts = type(candidate) == "table" and type(candidate.content) == "table"
            and candidate.content.parts or nil
        if type(parts) == "table" then
            for p, part in ipairs(parts) do
                if type(part) == "table" and type(part.functionCall) == "table" then
                    if not with_nulls then
                        local decoded, decode_err = tool_arguments.decode_json(body)
                        if decode_err then return tostring(decode_err) end
                        with_nulls = decoded
                    end
                    part.functionCall.args = with_nulls.candidates[c].content.parts[p].functionCall.args
                end
            end
        end
    end
    return nil
end

local function extract_response_metadata(response_body: any)
    if not response_body then
        return {}
    end

    local metadata = {}

    metadata.model_version = response_body.modelVersion
    metadata.response_id = response_body.responseId
    metadata.create_time = response_body.createTime

    return metadata
end

local function parse_error_response(http_response: transport.HttpResponse): transport.RequestError
    local error_info: transport.RequestError = {
        status_code = http_response.status_code,
        message = "Google API error: " .. tostring(http_response.status_code)
    }

    local error_body = http_response.body
    if not error_body and http_response.stream then
        error_body = transport.read_error_body(http_response.stream)
    end

    if error_body then
        local parsed, decode_err = json.decode(error_body)
        if not decode_err and parsed then
            error_info.metadata = extract_response_metadata(parsed)
            if parsed.error then
                error_info.message = parsed.error.message or error_info.message
                error_info.code = parsed.error.code
                error_info.param = parsed.error.param
                error_info.type = parsed.error.type
            end
        end
    end

    return error_info
end

function client.process_stream(stream_response: StreamInput, callbacks: StreamCallbacks?): (string?, string?, StreamResult?)
    local redact_error = stream_redactors[stream_response]
    if not stream_response or not stream_response.stream then
        return nil, "Invalid stream response"
    end

    callbacks = callbacks or {}
    local on_content = callbacks.on_content or function(_text: string) end
    local on_tool_call = callbacks.on_tool_call or function(_part: any) end
    local on_thinking = callbacks.on_thinking or function(_text: string, _kind: string?) end
    local on_error = callbacks.on_error or function(_error_info: any) end
    local on_done = callbacks.on_done or function(_result: StreamResult) end

    local full_content = ""
    local thoughts = ""
    local tool_calls: {any} = {}
    local finish_reason: string? = nil
    local usage: any = nil
    local metadata = stream_response.metadata or {}

    -- Transport reads are arbitrary byte chunks, not SSE events. Keep partial lines
    -- and dispatch only a complete event (including multi-line data fields).
    local pending = ""
    local data_lines = {}
    local done = false
    local stream_error_info = nil
    local function dispatch_event(): string?
        if #data_lines == 0 then return nil end
        local data_line = table.concat(data_lines, "\n")
        data_lines = {}
        if data_line == "[DONE]" then done = true; return nil end
        local parsed, parse_err = json.decode(data_line)
        local args_err = not parse_err and type(parsed) == "table" and keep_function_call_nulls(parsed, data_line)
        if parse_err or type(parsed) ~= "table" or args_err then
            local message = "Invalid Google stream event: " .. tostring(parse_err or args_err or "expected object")
            return redact_error and redact_error(message) or message
        end

        if parsed.error then
            stream_error_info = {
                message = parsed.error.message or "Google stream error",
                code = parsed.error.code,
                status = parsed.error.status
            }
            if redact_error then stream_error_info = redact_error(stream_error_info) end
            return tostring(stream_error_info.message)
        end

        if parsed.modelVersion then metadata.model_version = parsed.modelVersion end
        if parsed.responseId then metadata.response_id = parsed.responseId end

        if parsed.candidates and parsed.candidates[1] then
            local candidate = parsed.candidates[1]
            if candidate.content and candidate.content.parts then
                for _, part in ipairs(candidate.content.parts) do
                    if part.functionCall then
                        mapper.map_tool_calls({ part })
                        table.insert(tool_calls, part)
                        on_tool_call(part)
                    elseif part.text then
                        local text = tostring(part.text)
                        if part.thought == true then
                            thoughts = thoughts .. text
                            on_thinking(text, "summary")
                        else
                            full_content = full_content .. text
                            on_content(text)
                        end
                    end
                end
            end
            if candidate.finishReason then
                finish_reason = tostring(candidate.finishReason)
            end
        end

        if parsed.usageMetadata then usage = parsed.usageMetadata end
        return nil
    end

    local function consume_line(line: string): string?
        line = line:gsub("\r$", "")
        if line == "" then return dispatch_event() end
        if line:sub(1, 1) == ":" then return nil end
        local field, value = line:match("^([^:]+):(.*)$")
        if field == "data" then
            if value:sub(1, 1) == " " then value = value:sub(2) end
            data_lines[#data_lines + 1] = value
        end
        return nil
    end

    while not done do
        local chunk, err = stream_response.stream:read()
        if err then
            if redact_error then err = redact_error(err) end
            on_error({ message = err }); return nil, err
        end
        if not chunk then
            -- Some gateways omit the final blank line. Do not discard a final event,
            -- but reject a torn/malformed JSON payload rather than silently losing it.
            if pending ~= "" then
                err = consume_line(pending)
                pending = ""
            end
            if not err and not done then err = dispatch_event() end
            if err then on_error(stream_error_info or { message = err }); return nil, err end
            break
        end
        pending = pending .. chunk
        while not done do
            local newline = pending:find("[\r\n]")
            if not newline then break end
            local width = 1
            if pending:sub(newline, newline) == "\r" then
                -- Wait for a possibly split CRLF; a lone CR is also an SSE delimiter.
                if newline == #pending then break end
                if pending:sub(newline + 1, newline + 1) == "\n" then width = 2 end
            end
            local line = pending:sub(1, newline - 1)
            pending = pending:sub(newline + width)
            err = consume_line(line)
            if err then on_error(stream_error_info or { message = err }); return nil, err end
        end
    end

    metadata.thinking = thoughts
    metadata.thinking_kind = thoughts ~= "" and "summary" or "none"
    local result: StreamResult = {
        content = full_content,
        tool_calls = tool_calls,
        finish_reason = finish_reason,
        usage = usage,
        metadata = metadata
    }

    on_done(result)
    return full_content, nil, result
end

--- Process a streaming response and send chunks via output.streamer.
--- Returns an aggregated Google-like response compatible with map_success_response().
local function handle_stream_response(response, http_options, method)
    local reply_to = http_options.stream_reply_to :: string?
    local topic = http_options.stream_topic :: string?
    local streamer = output.streamer(reply_to, topic, http_options.stream_buffer_size or 10)
    if not streamer then
        return nil, {
            status_code = 500,
            message = "Failed to create streamer"
        }
    end

    local full_content = ""
    local tool_call_parts: {any} = {}
    local finish_reason: string? = nil
    local usage_metadata: any = nil
    local response_metadata: table = {}
    local deferred: any = nil

    local callbacks = {
        on_content = function(chunk: string)
            full_content = full_content .. chunk
            streamer:buffer_content(chunk)
        end,

        on_tool_call = function(tool_part: any)
            table.insert(tool_call_parts, tool_part)
            if tool_part.functionCall then
                streamer:send_tool_call(
                    tostring(tool_part.functionCall.name),
                    json.encode(tool_part.functionCall.args or {}),
                    tool_part._call_id
                )
            end
        end,

        on_thinking = function(text: string, kind: string?)
            streamer:send_thinking(text, kind)
        end,

        on_error = function(error_info: any)
            deferred = output.send_or_defer_error(streamer, "server_error", tostring(error_info.message))
        end,

        on_done = function(result: StreamResult)
            streamer:flush()
            finish_reason = result.finish_reason
            usage_metadata = result.usage
            response_metadata = result.metadata
        end,
    }

    local stream_response = { stream = response.stream, metadata = {} }
    stream_redactors[stream_response] = function(value)
        return redact_request_error(value, http_options, method)
    end
    local _, stream_err = client.process_stream(stream_response, callbacks :: StreamCallbacks)

    if stream_err then
        return nil, {
            status_code = 500,
            message = "Stream processing failed: " .. tostring(stream_err),
            stream_started = streamer.sent_any,
            deferred_error_type = deferred and deferred.type,
            deferred_error_message = deferred and deferred.message
        }
    end

    -- Reconstruct Google-like response
    local parts = {}
    if response_metadata.thinking and response_metadata.thinking ~= "" then
        table.insert(parts, { text = response_metadata.thinking, thought = true })
    end
    if full_content ~= "" then
        table.insert(parts, { text = full_content })
    end
    for _, tc_part in ipairs(tool_call_parts) do
        table.insert(parts, tc_part)
    end

    return {
        candidates = {
            {
                content = { parts = parts, role = "model" },
                finishReason = finish_reason
            }
        },
        usageMetadata = usage_metadata,
        modelVersion = response_metadata.model_version,
        responseId = response_metadata.response_id,
        metadata = response_metadata,
        status_code = response.status_code or 200
    }
end

function client.request(method, url, http_options, retry: transport.Retry?, deadline_at: number?)
    http_options.headers["Accept"] = "application/json"

    if http_options.stream then
        url = url .. "?alt=sse"
        http_options.headers["Accept"] = "text/event-stream"
    end

    if method ~= "GET" then
        method = "POST"
        http_options.headers["Content-Type"] = "application/json"
    end

    local function send_once()
        return transport.dispatch(client._http_client, method, url, http_options, deadline_at)
    end

    local response, request_error = transport.send(send_once, parse_error_response, retry, deadline_at)
    if not response then
        if http_options.stream and request_error ~= nil then
            local failure: any = request_error
            failure.stream_started = false
        end
        return nil, redact_request_error(request_error, http_options, method)
    end

    -- Streaming: process stream, send chunks via streamer, return aggregated response
    if http_options.stream and response.stream then
        return handle_stream_response(response, http_options, method)
    end

    local body = response.body or ""
    local parsed, parse_err = json.decode(body)
    local args_err = not parse_err and type(parsed) == "table" and keep_function_call_nulls(parsed, body)
    if parse_err or args_err then
        local parse_error = {
            status_code = response.status_code,
            message = "Failed to parse Google response: " .. tostring(parse_err or args_err),
            metadata = {}
        }
        return nil, redact_request_error(parse_error, http_options, method)
    end

    parsed.metadata = extract_response_metadata(parsed)
    parsed.status_code = response.status_code

    return parsed
end

return client
