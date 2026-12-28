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

    local content_chunks: {string} = {}
    local tool_calls = {}
    local tool_json_chunks: {[number]: {string}} = {}
    local thinking_blocks = {}
    local thinking_text_chunks: {[number]: {string}} = {}
    local thinking_sig_chunks: {[number]: {string}} = {}
    local finish_reason = nil
    local usage = {}
    local content_blocks = {}
    local layout = {}
    local layout_text_chunks: {[number]: {string}} = {}
    local metadata = stream_response.metadata or {}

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

    local completed = false
    local completed_content = ""
    local completed_result: any = nil

    local ok, err, is_read_err = transport.read_sse(stream_response.stream, function(event_type, data_json)
        local data, decode_err = json.decode(data_json)
        if decode_err or type(data) ~= "table" then
            return false
        end

        local ev = event_type or data.type

        if ev == "message_start" then
            if data.message and data.message.usage then
                usage = data.message.usage
            end
            if data.message then
                metadata.input_transformations = data.message.input_transformations
            end
        elseif ev == "content_block_start" then
            if data.index ~= nil and data.content_block then
                local idx = data.index
                content_blocks[idx] = data.content_block

                if data.content_block.type == "thinking" then
                    local initial_thinking = data.content_block.thinking or ""
                    local initial_sig = data.content_block.signature or ""
                    thinking_blocks[idx] = {
                        type = "thinking",
                        thinking = initial_thinking,
                        signature = initial_sig
                    }
                    thinking_text_chunks[idx] = initial_thinking ~= "" and { initial_thinking } or {}
                    thinking_sig_chunks[idx] = initial_sig ~= "" and { initial_sig } or {}
                elseif data.content_block.type == "redacted_thinking" then
                    thinking_blocks[idx] = {
                        type = "redacted_thinking",
                        data = data.content_block.data
                    }
                end
                if thinking_blocks[idx] then
                    layout[idx] = { kind = "thinking", block = thinking_blocks[idx] }
                elseif data.content_block.type == "tool_use" then
                    layout[idx] = { kind = "tool_use", id = data.content_block.id }
                end
            end
        elseif ev == "content_block_delta" then
            local index = data.index or 0
            local delta = data.delta or {}

            if delta.type == "text_delta" then
                local text_chunk = delta.text or ""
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
            elseif delta.type == "thinking_delta" then
                local thinking_chunk = delta.thinking or ""
                on_thinking(thinking_chunk, "summary")

                if thinking_blocks[index] and thinking_chunk ~= "" then
                    local th_chunks = thinking_text_chunks[index]
                    if not th_chunks then
                        th_chunks = {}
                        thinking_text_chunks[index] = th_chunks
                    end
                    th_chunks[#th_chunks + 1] = thinking_chunk
                end
            elseif delta.type == "signature_delta" then
                local signature_chunk = delta.signature or ""

                if thinking_blocks[index] and signature_chunk ~= "" then
                    local sig_chunks = thinking_sig_chunks[index]
                    if not sig_chunks then
                        sig_chunks = {}
                        thinking_sig_chunks[index] = sig_chunks
                    end
                    sig_chunks[#sig_chunks + 1] = signature_chunk
                end
            elseif delta.type == "input_json_delta" then
                local part = delta.partial_json or ""
                local chunks = tool_json_chunks[index]
                if not chunks then
                    chunks = {}
                    tool_json_chunks[index] = chunks
                end
                if part ~= "" then
                    chunks[#chunks + 1] = part
                end
            end
        elseif ev == "content_block_stop" then
            local index = data.index or 0
            finalize_block_chunks(index)

            if content_blocks[index] and content_blocks[index].type == "tool_use" then
                local chunks = tool_json_chunks[index]
                local json_str = chunks and table.concat(chunks) or ""
                tool_json_chunks[index] = nil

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
        elseif ev == "message_delta" then
            if data.delta then
                finish_reason = data.delta.stop_reason
            end
            if data.usage then
                for k, v in pairs(data.usage) do
                    usage[k] = v
                end
            end
        elseif ev == "message_stop" then
            finalize_all_chunks()
            completed_content = table.concat(content_chunks)
            completed_result = stream_result(completed_content, tool_calls, thinking_blocks, layout, finish_reason, usage, metadata)
            on_done(completed_result)
            completed = true
            return true
        elseif ev == "error" then
            if data.error then
                if redact_error then data.error = redact_error(data.error) end
                on_error(data.error)
                return true, data.error.message
            end
        end

        return false
    end)

    if not ok then
        if is_read_err then
            if redact_error then err = redact_error(err) end
            on_error({ message = err })
            return nil, err
        end
        return nil, err
    end

    if completed then
        return completed_content, nil, completed_result
    end

    local message = "Claude stream ended before message_stop"
    on_error({ message = message, status_code = 500 })
    return nil, message
end

return claude_client
