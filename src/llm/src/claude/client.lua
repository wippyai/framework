local json = require("json")
local http_client = require("http_client")
local env = require("env")
local ctx = require("ctx")
local transport = require("transport")
local thinking = require("thinking")
local tool_arguments = require("tool_arguments")

local stream_redactors = setmetatable({}, { __mode = "k" })

type ClaudeConfig = {
    api_key: string?,
    base_url: string,
    api_version: string,
    beta_features: {string},
    timeout: number?,
    timeout_error: transport.RequestError?,
    unresolved: {[string]: string},
    retry: transport.Retry?,
    deadline_at: number?,
    headers: {[string]: string}?
}

type ResponseMetadata = {
    request_id: string?,
    processing_ms: number?,
    rate_limits: {[string]: string | number}?
}

local claude_client = {}

-- A tool_use input is JSON the model wrote, so a null member in it is an
-- argument the model set. The response decode drops null members; tool inputs
-- are taken from a decode of the same body that keeps them as json.null.
local function keep_tool_input_nulls(parsed: table, body: string): string?
    if not tool_arguments.preserves_nulls then return nil end
    if type(parsed.content) ~= "table" then return nil end
    local with_nulls: any = nil
    for i, block in ipairs(parsed.content) do
        if type(block) == "table" and block.type == "tool_use" then
            if not with_nulls then
                local decoded, decode_err = tool_arguments.decode_json(body)
                if decode_err then return tostring(decode_err) end
                with_nulls = decoded
            end
            block.input = with_nulls.content[i].input
        end
    end
    return nil
end

claude_client._http_client = http_client
claude_client._env = env
claude_client._ctx = ctx

claude_client.ENDPOINTS = {
    MESSAGES = "/v1/messages"
}

local function resolve_config()
    local ctx_all = (claude_client._ctx.all() or {}) :: {[string]: any}

    local settings = transport.config_reader(ctx_all, claude_client._env)
    local resolve_string = settings.get

    local timeout, timeout_err = transport.config_timeout(ctx_all, claude_client._env, "ANTHROPIC_TIMEOUT", 600)

    local config = {
        api_key = resolve_string("api_key", "ANTHROPIC_API_KEY"),
        base_url = resolve_string("base_url", "ANTHROPIC_BASE_URL") or "https://api.anthropic.com",
        api_version = resolve_string("api_version", "ANTHROPIC_API_VERSION") or "2023-06-01",
        beta_features = ctx_all.beta_features or {},
        timeout = timeout,
        timeout_error = timeout_err,
        unresolved = settings.unresolved,
        retry = transport.normalize_retry(ctx_all.retry),
        deadline_at = tonumber(ctx_all.deadline_at),
        headers = ctx_all.headers
    }
    return config
end

local function extract_response_metadata(http_response)
    if not http_response or not http_response.headers then
        return {}
    end

    local metadata = {
        request_id = http_response.headers["request-id"] or http_response.headers["x-request-id"],
        processing_ms = tonumber(http_response.headers["processing-ms"])
    }

    local rate_limits = {}
    for header, value in pairs(http_response.headers) do
        if header:match("^anthropic%-ratelimit") then
            local key = header:gsub("anthropic%-ratelimit%-", ""):gsub("%-", "_")
            rate_limits[key] = tonumber(value) or value
        end
    end

    if next(rate_limits) then
        metadata.rate_limits = rate_limits
    end

    return metadata
end

local function parse_error_response(http_response: transport.HttpResponse): transport.RequestError
    local error_info: transport.RequestError = {
        status_code = http_response.status_code,
        message = "Claude API error: " .. tostring(http_response.status_code)
    }

    local headers = http_response.headers or {}
    local header_request_id = headers["request-id"] or headers["x-request-id"]
    if header_request_id then
        error_info.request_id = tostring(header_request_id)
    end

    local error_body = http_response.body
    if http_response.stream then
        error_body = transport.read_error_body(http_response.stream)
    end

    if error_body and #error_body > 0 then
        local parsed, parse_err = json.decode(error_body)
        if not parse_err and parsed then
            if parsed.error then
                error_info.error = parsed.error
                error_info.message = parsed.error.message or error_info.message
            end
            if parsed.request_id then
                error_info.request_id = tostring(parsed.request_id)
            end
        end
    end

    error_info.metadata = extract_response_metadata(http_response)
    return error_info
end

-- Separates a configured anthropic-beta header, in any letter case, from the other
-- configured headers so its betas join the single merged beta header.
local function split_beta_header(headers: {[string]: string}?): ({[string]: string}, {string})
    local others: {[string]: string} = {}
    local betas: {string} = {}
    for name, value in pairs(headers or {}) do
        if string.lower(tostring(name)) == "anthropic-beta" then
            for beta in string.gmatch(tostring(value), "[^,]+") do
                local trimmed = beta:match("^%s*(.-)%s*$")
                if trimmed ~= "" then
                    table.insert(betas, trimmed)
                end
            end
        else
            others[tostring(name)] = tostring(value)
        end
    end
    return others, betas
end

local function prepare_headers(api_key, api_version, beta_features, method, additional_headers): {[string]: string}
    local headers: {[string]: string} = {}
    headers["x-api-key"] = tostring(api_key)
    headers["anthropic-version"] = tostring(api_version)

    if method == "POST" or method == "PUT" or method == "PATCH" then
        headers["content-type"] = "application/json"
    end

    if beta_features and #beta_features > 0 then
        headers["anthropic-beta"] = table.concat(beta_features, ",")
    end

    if additional_headers then
        for header_name, header_value in pairs(additional_headers) do
            headers[tostring(header_name)] = tostring(header_value)
        end
    end

    return headers
end

function claude_client.request(endpoint_path, payload, options): (any, transport.RequestError?)
    options = options or {}
    local method = options.method or "POST"

    local config = resolve_config()
    local timeout, timeout_err = transport.resolve_timeout(options.timeout, "options.timeout", config.timeout, config.timeout_error)
    if timeout_err then
        if options.stream then timeout_err.stream_started = false end
        return nil, timeout_err
    end

    if not config.api_key then
        return nil, {
            status_code = 401,
            message = transport.required_message("Claude API key is required", config.unresolved.api_key)
        }
    end

    local full_url = config.base_url .. endpoint_path
    local configured_headers, header_betas = split_beta_header(config.headers)
    local beta_features = transport.merge_unique({ config.beta_features or {}, header_betas, options.beta_features or {} })
    local headers: {[string]: string} = prepare_headers(config.api_key, config.api_version, beta_features, method, configured_headers)

    local http_options: {[string]: any} = {
        headers = headers,
        timeout = timeout,
    }

    if method == "POST" or method == "PUT" or method == "PATCH" then
        payload = payload or {}

        if options.stream then
            payload.stream = true
        end

        http_options.body = json.encode(payload)

        if options.stream then
            http_options.stream = true
        end
    end

    local function send_once()
        return transport.dispatch(claude_client._http_client, method, full_url, http_options, config.deadline_at)
    end

    local retry = transport.request_retry(options.retry, config.retry)
    local response, request_error = transport.send(send_once, parse_error_response, retry, config.deadline_at)
    if not response then
        return nil, transport.redact_error(request_error, transport.request_secrets(headers, config.headers))
    end

    if options.stream and response.stream then
        local stream_response = {
            stream = response.stream,
            status_code = response.status_code,
            headers = response.headers,
            metadata = extract_response_metadata(response)
        }
        stream_redactors[stream_response] = function(value)
            return transport.redact_error(value, transport.request_secrets(headers, config.headers))
        end
        return stream_response
    end

    local body = response.body or ""
    local parsed, parse_err = json.decode(body)
    local inputs_err = not parse_err and type(parsed) == "table" and keep_tool_input_nulls(parsed, body)
    if parse_err or inputs_err then
        return nil, transport.redact_error({
            status_code = response.status_code,
            message = "Failed to parse Claude response: " .. tostring(parse_err or inputs_err),
            metadata = extract_response_metadata(response)
        }, transport.request_secrets(headers, config.headers))
    end

    parsed.metadata = extract_response_metadata(response)
    parsed.metadata.input_transformations = parsed.input_transformations
    return parsed
end

local function stream_result(full_content, tool_calls, thinking_blocks, layout, finish_reason, usage, metadata)
    local final_tool_calls = {}
    for _, tool_call in ipairs(transport.in_index_order(tool_calls)) do
        if type(tool_call) == "table" and tool_call.id then
            table.insert(final_tool_calls, tool_call)
        end
    end

    return {
        content = full_content,
        tool_calls = final_tool_calls,
        thinking = transport.in_index_order(thinking_blocks),
        content_positions = thinking.record_positions(transport.in_index_order(layout)),
        finish_reason = finish_reason,
        usage = usage,
        metadata = metadata
    }
end

function claude_client.process_stream(stream_response, callbacks)
    local redact_error = stream_redactors[stream_response]
    if not stream_response or not stream_response.stream then
        return nil, "Invalid stream response"
    end

    callbacks = callbacks or {}
    local on_content = callbacks.on_content or function(...) end
    local on_tool_call = callbacks.on_tool_call or function(...) end
    local on_thinking = callbacks.on_thinking or function(...) end
    local on_error = callbacks.on_error or function(...) end
    local on_done = callbacks.on_done or function(...) end

    local full_content = ""
    local tool_calls = {}
    local thinking_blocks = {}
    local finish_reason = nil
    local usage = {}
    local content_blocks = {}
    local layout = {}
    local leftover = ""
    local eof = false
    local metadata = stream_response.metadata or {}

    while not eof do
        local chunk, err = stream_response.stream:read()

        if err then
            if redact_error then err = redact_error(err) end
            on_error({ message = err })
            return nil, err
        end

        if not chunk then
            if leftover == "" then
                break
            end
            chunk = leftover .. "\n\n"
            leftover = ""
            eof = true
        end

        if chunk == "" then
            goto continue
        end

        if leftover ~= "" then
            chunk = leftover .. chunk
            leftover = ""
        end

        chunk = transport.lf_lines(chunk)

        local last_boundary = 0
        local pos = 1
        while true do
            local found = chunk:find("\n\n", pos, true)
            if not found then break end
            last_boundary = found + 1
            pos = found + 2
        end

        if last_boundary == 0 then
            leftover = chunk
            goto continue
        end

        local complete = chunk:sub(1, last_boundary)
        if last_boundary < #chunk then
            leftover = chunk:sub(last_boundary + 1)
        end

        for event_type, data_json in complete:gmatch("event: ([^\n]+)\ndata: ([^\n]+)") do
            local data, decode_err = json.decode(tostring(data_json))
            if decode_err or not data then
                goto continue_event
            end

            if event_type == "message_start" then
                if data.message and data.message.usage then
                    usage = data.message.usage
                end
                if data.message then
                    metadata.input_transformations = data.message.input_transformations
                end
            elseif event_type == "content_block_start" then
                if data.index ~= nil and data.content_block then
                    content_blocks[data.index] = data.content_block

                    if data.content_block.type == "thinking" then
                        thinking_blocks[data.index] = {
                            type = "thinking",
                            thinking = data.content_block.thinking or "",
                            signature = data.content_block.signature or ""
                        }
                    elseif data.content_block.type == "redacted_thinking" then
                        thinking_blocks[data.index] = {
                            type = "redacted_thinking",
                            data = data.content_block.data
                        }
                    end
                    if thinking_blocks[data.index] then
                        layout[data.index] = { kind = "thinking", block = thinking_blocks[data.index] }
                    elseif data.content_block.type == "tool_use" then
                        layout[data.index] = { kind = "tool_use", id = data.content_block.id }
                    end
                end
            elseif event_type == "content_block_delta" then
                local index = data.index or 0
                local delta = data.delta or {}

                if delta.type == "text_delta" then
                    local text_chunk = delta.text or ""
                    full_content = full_content .. text_chunk
                    layout[index] = layout[index] or { kind = "text", text = "" }
                    layout[index].text = layout[index].text .. text_chunk
                    on_content(text_chunk)
                elseif delta.type == "thinking_delta" then
                    local thinking_chunk = delta.thinking or ""
                    on_thinking(thinking_chunk, "summary")

                    if thinking_blocks[index] then
                        thinking_blocks[index].thinking = thinking_blocks[index].thinking .. thinking_chunk
                    end
                elseif delta.type == "signature_delta" then
                    local signature_chunk = delta.signature or ""

                    if thinking_blocks[index] then
                        thinking_blocks[index].signature = thinking_blocks[index].signature .. signature_chunk
                    end
                elseif delta.type == "input_json_delta" then
                    if not tool_calls[index] then
                        tool_calls[index] = { partial_json = "" }
                    end
                    tool_calls[index].partial_json = tool_calls[index].partial_json .. (delta.partial_json or "")
                end
            elseif event_type == "content_block_stop" then
                local index = data.index or 0

                if content_blocks[index] and content_blocks[index].type == "tool_use" then
                    local json_str = ""
                    if tool_calls[index] and tool_calls[index].partial_json then
                        json_str = tool_calls[index].partial_json
                    end

                    -- A tool_use block without input deltas carries an empty input object.
                    local arguments, raw_arguments, arguments_error = {}, nil, nil
                    if json_str ~= "" then
                        arguments, raw_arguments, arguments_error = tool_arguments.decode(json_str)
                    end

                    local tool_call = {
                        id = content_blocks[index].id or "",
                        name = content_blocks[index].name or "",
                        arguments = arguments,
                        raw_arguments = raw_arguments,
                        arguments_error = arguments_error
                    }

                    tool_calls[index] = tool_call
                    -- The callback also takes the input's JSON text as the model streamed it.
                    on_tool_call(tool_call, json_str ~= "" and json_str or "{}")
                end
            elseif event_type == "message_delta" then
                if data.delta then
                    finish_reason = data.delta.stop_reason
                end
                if data.usage then
                    for k, v in pairs(data.usage) do
                        usage[k] = v
                    end
                end
            elseif event_type == "message_stop" then
                local result = stream_result(full_content, tool_calls, thinking_blocks, layout, finish_reason, usage, metadata)
                on_done(result)
                return full_content, nil, result
            elseif event_type == "error" then
                if data and data.error then
                    if redact_error then data.error = redact_error(data.error) end
                    on_error(data.error)
                    return nil, data.error.message
                end
            end

            ::continue_event::
        end

        ::continue::
    end

    local message = "Claude stream ended before message_stop"
    on_error({ message = message, status_code = 500 })
    return nil, message
end

return claude_client
