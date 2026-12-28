local json = require("json")
local http_client = require("http_client")
local base64 = require("base64")
local env = require("env")
local ctx = require("ctx")
local transport = require("transport")
local thinking = require("thinking")
local tool_arguments = require("tool_arguments")
local sigv4 = require("sigv4")
local credentials = require("bedrock_credentials")

local stream_redactors = setmetatable({}, { __mode = "k" })

local bedrock_client = {}

-- A toolUse input is JSON the model wrote, so a null member in it is an
-- argument the model set. The response decode drops null members; tool inputs
-- are taken from a decode of the same body that keeps them as json.null.
local function keep_tool_input_nulls(parsed: table, body: string): string?
    if not tool_arguments.preserves_nulls then return nil end
    local message = type(parsed.output) == "table" and parsed.output.message or nil
    if type(message) ~= "table" or type(message.content) ~= "table" then return nil end
    local with_nulls: any = nil
    for i, block in ipairs(message.content) do
        if type(block) == "table" and type(block.toolUse) == "table" then
            if not with_nulls then
                local decoded, decode_err = tool_arguments.decode_json(body)
                if decode_err then return tostring(decode_err) end
                with_nulls = decoded
            end
            block.toolUse.input = with_nulls.output.message.content[i].toolUse.input
        end
    end
    return nil
end

bedrock_client._http_client = http_client
bedrock_client._env = env
bedrock_client._ctx = ctx
bedrock_client._sigv4 = sigv4
bedrock_client._credentials = credentials

bedrock_client.SERVICE = "bedrock"

local function resolve_config()
    local ctx_all = (bedrock_client._ctx.all() or {}) :: {[string]: any}

    local settings = transport.config_reader(ctx_all, bedrock_client._env)
    local resolve_string = settings.get

    local timeout, timeout_err = transport.config_timeout(ctx_all, bedrock_client._env, "BEDROCK_TIMEOUT", 600)

    local region = resolve_string("region", "AWS_REGION")
        or resolve_string("aws_region", "AWS_DEFAULT_REGION")
        or "us-east-1"

    return {
        region = region,
        base_url = resolve_string("base_url", "BEDROCK_BASE_URL")
            or ("https://bedrock-runtime." .. region .. ".amazonaws.com"),
        timeout = timeout,
        timeout_error = timeout_err,
        unresolved = settings.unresolved,
        retry = transport.normalize_retry(ctx_all.retry),
        deadline_at = tonumber(ctx_all.deadline_at),
        headers = ctx_all.headers
    }
end

local function extract_host(url)
    return url:match("^https?://([^/]+)")
end

local function extract_response_metadata(http_response)
    if not http_response or not http_response.headers then
        return {}
    end

    local metadata = {
        request_id = http_response.headers["x-amzn-requestid"]
            or http_response.headers["x-amz-request-id"],
    }

    local rate_limits = {}
    for header, value in pairs(http_response.headers) do
        if header:match("^x%-amzn%-bedrock") then
            local key = header:gsub("x%-amzn%-bedrock%-", ""):gsub("%-", "_")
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
        message = "Bedrock API error: " .. tostring(http_response.status_code)
    }

    local headers = http_response.headers or {}
    local header_request_id = headers["x-amzn-requestid"] or headers["x-amz-request-id"]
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
            elseif parsed.message then
                error_info.message = tostring(parsed.message)
            elseif parsed.Message then
                error_info.message = tostring(parsed.Message)
            end
        end
    end

    error_info.metadata = extract_response_metadata(http_response)
    return error_info
end

-- Make a signed POST request to a bedrock-runtime path
local function signed_request(path, payload, options): (any, transport.RequestError?)
    options = options or {}
    local config = resolve_config()
    local timeout, timeout_err = transport.resolve_timeout(options.timeout, "options.timeout", config.timeout, config.timeout_error)
    if timeout_err then
        if options.stream then timeout_err.stream_started = false end
        return nil, timeout_err
    end

    local creds, creds_err = bedrock_client._credentials.resolve()
    if not creds then
        return nil, {
            status_code = 401,
            message = creds_err or "AWS credentials are required"
        }
    end

    local full_url = config.base_url .. path
    local host = extract_host(config.base_url)

    local body = ""
    if payload then
        body = json.encode(payload)
    end

    local headers: {[string]: string} = {
        ["content-type"] = "application/json",
        ["accept"] = "application/json"
    }

    if config.headers then
        for header_name, header_value in pairs(config.headers) do
            headers[tostring(header_name)] = tostring(header_value)
        end
    end

    local signed_headers, sign_err = bedrock_client._sigv4.sign_request({
        method = "POST",
        host = host,
        uri = path,
        headers = headers,
        body = body,
        region = config.region,
        service = bedrock_client.SERVICE,
        access_key = creds.access_key,
        secret_key = creds.secret_key,
        session_token = creds.session_token
    })

    if sign_err then
        return nil, {
            status_code = 0,
            message = "Request signing failed: " .. tostring(sign_err)
        }
    end

    local request_opts: {[string]: any} = {
        timeout = timeout,
        body = body
    }
    request_opts.headers = signed_headers

    if options.stream then
        request_opts.stream = true
    end

    local function send_once()
        return transport.dispatch(bedrock_client._http_client, "POST", full_url, request_opts, config.deadline_at)
    end

    local retry = transport.request_retry(options.retry, config.retry)
    local response, request_error = transport.send(send_once, parse_error_response, retry, config.deadline_at)
    if not response then
        return nil, transport.redact_error(request_error, transport.request_secrets(signed_headers, config.headers))
    end

    if options.stream and response.stream then
        local stream_response = {
            stream = response.stream,
            status_code = response.status_code,
            headers = response.headers,
            metadata = extract_response_metadata(response)
        }
        stream_redactors[stream_response] = function(value)
            return transport.redact_error(value, transport.request_secrets(signed_headers, config.headers))
        end
        return stream_response
    end

    local body = tostring(response.body)
    local parsed, parse_err = json.decode(body)
    local inputs_err = not parse_err and type(parsed) == "table" and keep_tool_input_nulls(parsed, body)
    if parse_err or inputs_err then
        return nil, transport.redact_error({
            status_code = response.status_code,
            message = "Failed to parse Bedrock response: " .. tostring(parse_err or inputs_err),
            metadata = extract_response_metadata(response)
        }, transport.request_secrets(signed_headers, config.headers))
    end

    parsed.metadata = extract_response_metadata(response)
    return parsed
end

-- The model id is one URI label: an ARN carries ":" and "/", which the label
-- escapes. SigV4 signs the sent path, so the signature escapes it a second time.
local function model_path(model_id, operation: string): string
    return "/model/" .. sigv4.uri_encode(tostring(model_id)) .. "/" .. operation
end

-- InvokeModel: POST /model/{modelId}/invoke
function bedrock_client.invoke(model_id, payload, options)
    local path = model_path(model_id, "invoke")
    return signed_request(path, payload, options)
end

-- Converse: POST /model/{modelId}/converse
function bedrock_client.converse(model_id, payload, options)
    local path = model_path(model_id, "converse")
    local response, err = signed_request(path, payload, options)
    if response and response.additionalModelResponseFields then
        response.metadata.input_transformations = response.additionalModelResponseFields.input_transformations
    end
    return response, err
end

-- ConverseStream: POST /model/{modelId}/converse-stream (returns eventstream)
function bedrock_client.converse_stream(model_id, payload, options)
    options = options or {}
    options.stream = true
    local path = model_path(model_id, "converse-stream")
    return signed_request(path, payload, options)
end

-- Byte length of each eventstream header value type; types 6 (bytes) and 7 (string)
-- carry a 2-byte length prefix instead.
local HEADER_VALUE_SIZES: {[integer]: integer} = {
    [0] = 0, [1] = 0, [2] = 1, [3] = 2, [4] = 4, [5] = 8, [8] = 8, [9] = 16,
}

-- Parse eventstream headers from binary header block. Only string-valued headers
-- are kept; other types are skipped by size so the headers after them survive.
local function parse_eventstream_headers(buf: string, headers_length: integer): {[string]: string}
    local headers: {[string]: string} = {}
    local pos: integer = 1
    while pos <= headers_length do
        local name_len: integer = string.byte(buf, pos) :: integer
        pos = pos + 1
        local name = buf:sub(pos, pos + name_len - 1)
        pos = pos + name_len
        local header_type: integer = string.byte(buf, pos) :: integer
        pos = pos + 1

        local fixed = HEADER_VALUE_SIZES[header_type]
        if fixed then
            pos = pos + fixed
        elseif header_type == 6 or header_type == 7 then
            local val_len: integer = string.unpack(">I2", buf, pos) :: integer
            pos = pos + 2
            headers[name] = buf:sub(pos, pos + val_len - 1)
            pos = pos + val_len
        else
            break
        end
    end
    return headers
end

-- Parse one message starting at pos. Returns nil while the buffer does not yet hold
-- the whole message; otherwise payload, headers and the position after the message.
local function parse_eventstream_message(buf: string, pos: integer): (string?, {[string]: string}?, integer?, string?)
    if #buf - pos + 1 < 12 then
        return nil, nil, nil
    end

    local total_length: integer = string.unpack(">I4", buf, pos) :: integer
    local headers_length: integer = string.unpack(">I4", buf, pos + 4) :: integer

    -- Every frame includes a 12-byte prelude and a 4-byte message CRC. Reject
    -- impossible lengths before waiting for more bytes or advancing the cursor.
    if total_length < 16 then
        return nil, nil, nil, "Invalid eventstream: message length must be at least 16 bytes"
    end
    if headers_length > total_length - 16 then
        return nil, nil, nil, "Invalid eventstream: headers exceed the message length"
    end

    if #buf - pos + 1 < total_length then
        return nil, nil, nil
    end

    local headers = parse_eventstream_headers(buf:sub(pos + 12, pos + 11 + headers_length), headers_length)

    local payload_offset: integer = pos + 12 + headers_length
    local payload_length: integer = total_length - 12 - headers_length - 4
    local payload = ""
    if payload_length > 0 then
        payload = buf:sub(payload_offset, payload_offset + payload_length - 1)
    end
    return payload, headers, pos + total_length
end

-- Turn one eventstream message into an event table, or nil if it carries nothing.
-- For InvokeModel: events have {"bytes": "base64..."} payload wrapping inner JSON with "type" field
-- For ConverseStream: events have event type in headers (:event-type) and payload is the body directly
-- Exception/error messages are keyed by :exception-type / :error-code rather than :event-type;
-- they become {_exception = {type, message}}.
local function decode_eventstream_message(payload: string, headers: {[string]: string})
    local message_type = headers[":message-type"]
    local decoded = nil
    if #payload > 0 then
        local value, decode_err = json.decode(payload)
        if not decode_err then
            decoded = value
        end
    end

    if message_type == "exception" or message_type == "error" then
        local body = (type(decoded) == "table" and decoded or {}) :: any
        local message = body.message or body.Message or headers[":error-message"]
        if not message then
            message = #payload > 0 and payload or "Stream error"
        end
        return {
            _exception = {
                type = headers[":exception-type"] or headers[":error-code"] or message_type,
                message = tostring(message),
            }
        }
    end

    if type(decoded) ~= "table" then
        return nil
    end

    if decoded.bytes then
        local raw = base64.decode(tostring(decoded.bytes))
        if raw then
            local inner, inner_err = json.decode(raw)
            if not inner_err and inner then
                return inner
            end
        end
        return nil
    end

    local event_type = headers[":event-type"]
    if event_type then
        local event = {}
        event[event_type] = decoded
        return event
    end
    return decoded
end

-- Read eventstream messages as they arrive and hand each decoded event to on_event
-- right away. on_event returns an error string to stop reading.
local function read_eventstream(stream, on_event: (any) -> string?): string?
    local buf = ""

    while true do
        local chunk, err = stream:read(0)

        if err then
            return tostring(err)
        end

        -- nil is end of stream; an empty read only means no bytes were ready yet.
        if chunk == nil then
            break
        end

        if #chunk > 0 then
            if buf == "" then
                buf = chunk
            else
                buf = buf .. chunk
            end
            local pos: integer = 1

            while true do
                local payload, headers, next_pos, parse_err = parse_eventstream_message(buf, pos)
                if parse_err then
                    return parse_err
                end
                if not next_pos then
                    break
                end
                pos = next_pos :: integer

                local event = decode_eventstream_message(payload :: string, headers :: {[string]: string})
                if event then
                    local stop_err = on_event(event)
                    if stop_err then
                        return stop_err
                    end
                end
            end

            if pos > #buf then
                buf = ""
            elseif pos > 1 then
                buf = buf:sub(pos)
            end
        end
    end

    if #buf > 0 then
        return "Truncated eventstream: " .. tostring(#buf) .. " trailing bytes"
    end
    return nil
end

-- Process ConverseStream eventstream, dispatching to callbacks as each event arrives
function bedrock_client.process_converse_stream(stream_response, callbacks)
    local redact_error = stream_redactors[stream_response]
    if not stream_response or not stream_response.stream then
        return nil, "Invalid stream response"
    end

    callbacks = callbacks or {}
    local on_content = callbacks.on_content or function(_chunk: string) end
    local on_tool_call = callbacks.on_tool_call or function(_info: any, _arguments_text: string) end
    local on_thinking = callbacks.on_thinking or function(_chunk: string, _kind: string?) end
    local on_error = callbacks.on_error or function(_info: any) end
    local on_done = callbacks.on_done or function(_result: any) end

    local content_chunks: {string} = {}
    local tool_calls = {}
    local thinking_blocks = {}
    local thinking_text_chunks: {[number]: {string}} = {}
    local thinking_sig_chunks: {[number]: {string}} = {}
    local finish_reason = nil
    local usage = {}
    local content_blocks = {}
    local error_reported = false
    local metadata = stream_response.metadata or {}
    local redacted_bytes_chunks: {[number]: {string}} = {}
    local layout = {}
    local layout_text_chunks: {[number]: {string}} = {}

    local function finalize_block_chunks(index: number)
        local tchunks = layout_text_chunks[index]
        if tchunks and layout[index] then
            layout[index].text = table.concat(tchunks)
            layout_text_chunks[index] = nil
        end
        local th_chunks = thinking_text_chunks[index]
        if th_chunks and thinking_blocks[index] then
            thinking_blocks[index].thinking = table.concat(th_chunks)
            thinking_text_chunks[index] = nil
        end
        local sig_chunks = thinking_sig_chunks[index]
        if sig_chunks and thinking_blocks[index] then
            thinking_blocks[index].signature = table.concat(sig_chunks)
            thinking_sig_chunks[index] = nil
        end
    end

    local function finalize_all_chunks()
        for index, tchunks in pairs(layout_text_chunks) do
            if layout[index] then
                layout[index].text = table.concat(tchunks)
            end
        end
        layout_text_chunks = {}
        for index, th_chunks in pairs(thinking_text_chunks) do
            if thinking_blocks[index] then
                thinking_blocks[index].thinking = table.concat(th_chunks)
            end
        end
        thinking_text_chunks = {}
        for index, sig_chunks in pairs(thinking_sig_chunks) do
            if thinking_blocks[index] then
                thinking_blocks[index].signature = table.concat(sig_chunks)
            end
        end
        thinking_sig_chunks = {}
    end

    local function handle_event(event): string?
        -- Converse stream events use top-level keys instead of a "type" field
        if event._exception then
            local exc = event._exception
            if redact_error then exc = redact_error(exc) end
            error_reported = true
            on_error({ message = exc.message, type = exc.type })
            return tostring(exc.message)
        elseif event.messageStart then
            -- Nothing to extract at message start for Converse
        elseif event.contentBlockStart then
            local data = event.contentBlockStart
            local index = data.contentBlockIndex or 0
            local start_block = data.start or {}

            content_blocks[index] = start_block

            if start_block.toolUse then
                layout[index] = { kind = "tool_use", id = start_block.toolUse.toolUseId }
                tool_calls[index] = {
                    id = start_block.toolUse.toolUseId or "",
                    name = start_block.toolUse.name or "",
                    partial_json_chunks = {}
                }
            end
        elseif event.contentBlockDelta then
            local data = event.contentBlockDelta
            local index = data.contentBlockIndex or 0
            local delta = data.delta or {}

            if delta.text then
                local text_chunk = tostring(delta.text)
                if text_chunk ~= "" then
                    content_chunks[#content_chunks + 1] = text_chunk
                end
                local tchunks = layout_text_chunks[index]
                if not tchunks then
                    layout[index] = layout[index] or { kind = "text", text = "" }
                    tchunks = {}
                    layout_text_chunks[index] = tchunks
                end
                if text_chunk ~= "" then
                    tchunks[#tchunks + 1] = text_chunk
                end
                on_content(text_chunk)
            elseif delta.reasoningContent then
                -- ConverseStream opens reasoning blocks with their first delta, not contentBlockStart.
                local rc = delta.reasoningContent
                if rc.redactedContent then
                    -- Each delta is its own base64 blob; the block's bytes are encoded once at contentBlockStop.
                    local bytes = base64.decode(tostring(rc.redactedContent))
                    if not bytes then
                        error_reported = true
                        on_error({ message = "Invalid base64 in redactedContent delta" })
                        return "Invalid base64 in redactedContent delta"
                    end
                    thinking_blocks[index] = thinking_blocks[index] or { type = "redacted_thinking", data = "" }
                    local rchunks = redacted_bytes_chunks[index]
                    if not rchunks then
                        rchunks = {}
                        redacted_bytes_chunks[index] = rchunks
                    end
                    rchunks[#rchunks + 1] = bytes
                    layout[index] = { kind = "thinking", block = thinking_blocks[index] }
                else
                    local block = thinking_blocks[index] or { type = "thinking", thinking = "", signature = "" }
                    thinking_blocks[index] = block
                    layout[index] = { kind = "thinking", block = block }
                    if rc.text then
                        local rc_text = tostring(rc.text)
                        on_thinking(rc_text, "summary")
                        if rc_text ~= "" then
                            local th_chunks = thinking_text_chunks[index]
                            if not th_chunks then
                                th_chunks = {}
                                thinking_text_chunks[index] = th_chunks
                            end
                            th_chunks[#th_chunks + 1] = rc_text
                        end
                    end
                    if rc.signature and rc.signature ~= "" then
                        local sig_chunks = thinking_sig_chunks[index]
                        if not sig_chunks then
                            sig_chunks = {}
                            thinking_sig_chunks[index] = sig_chunks
                        end
                        sig_chunks[#sig_chunks + 1] = rc.signature
                    end
                end
            elseif delta.toolUse then
                if tool_calls[index] and delta.toolUse.input and delta.toolUse.input ~= "" then
                    local pchunks = tool_calls[index].partial_json_chunks
                    pchunks[#pchunks + 1] = delta.toolUse.input
                end
            end
        elseif event.contentBlockStop then
            local index = (event.contentBlockStop.contentBlockIndex or 0)
            finalize_block_chunks(index)

            if redacted_bytes_chunks[index] then
                thinking_blocks[index].data = base64.encode(table.concat(redacted_bytes_chunks[index]))
                redacted_bytes_chunks[index] = nil
            end

            if tool_calls[index] and tool_calls[index].partial_json_chunks then
                local json_str = table.concat(tool_calls[index].partial_json_chunks)
                -- A toolUse block without input deltas carries an empty input object.
                local arguments, raw_arguments, arguments_error = {}, nil, nil
                if json_str ~= "" then
                    arguments, raw_arguments, arguments_error = tool_arguments.decode(json_str)
                end

                tool_calls[index] = {
                    id = tool_calls[index].id,
                    name = tool_calls[index].name,
                    arguments = arguments,
                    raw_arguments = raw_arguments,
                    arguments_error = arguments_error
                }
                -- The callback also takes the input's JSON text as the model streamed it.
                on_tool_call(tool_calls[index], json_str ~= "" and json_str or "{}")
            end
        elseif event.messageStop then
            finish_reason = event.messageStop.stopReason
            local response_fields = event.messageStop.additionalModelResponseFields
            if response_fields then
                metadata.input_transformations = response_fields.input_transformations
            end
        elseif event.metadata then
            if event.metadata.usage then
                usage = event.metadata.usage
            end
            if type(event.metadata.trace) == "table" then
                metadata.guardrail_trace = event.metadata.trace.guardrail
            end
        end
        return nil
    end

    local stream_err = read_eventstream(stream_response.stream, handle_event)
    if stream_err then
        if redact_error then stream_err = redact_error(stream_err) end
        if not error_reported then
            on_error({ message = stream_err })
        end
        return nil, stream_err
    end

    finalize_all_chunks()
    local full_content = table.concat(content_chunks)

    local final_tool_calls = {}
    for _, tool_call in ipairs(transport.in_index_order(tool_calls)) do
        if type(tool_call) == "table" and tool_call.id then
            table.insert(final_tool_calls, tool_call)
        end
    end

    local result = {
        content = full_content,
        tool_calls = final_tool_calls,
        thinking = transport.in_index_order(thinking_blocks),
        content_positions = thinking.record_positions(transport.in_index_order(layout)),
        finish_reason = finish_reason,
        usage = usage,
        metadata = metadata
    }

    on_done(result)
    return full_content, nil, result
end

return bedrock_client
