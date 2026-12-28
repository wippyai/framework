local json = require("json")
local openai_mapper = require("openai_mapper")
local http_client = require("http_client")
local env = require("env")
local ctx = require("ctx")
local transport = require("transport")

local stream_redactors = setmetatable({}, { __mode = "k" })

type OpenAIConfig = {
    api_key: string?,
    base_url: string,
    organization: string?,
    timeout: number?,
    timeout_error: transport.RequestError?,
    unresolved: {[string]: string},
    retry: transport.Retry?,
    deadline_at: number?,
    headers: {[string]: string}?
}

type ResponseMetadata = {
    request_id: string?,
    organization: string?,
    processing_ms: number?,
    version: string?,
    rate_limits: {[string]: string | number}?
}

local openai_client = {}

openai_client._http_client = http_client
openai_client._env = env
openai_client._ctx = ctx

local function resolve_config()
    local ctx_all = (openai_client._ctx.all() or {}) :: {[string]: any}

    local settings = transport.config_reader(ctx_all, openai_client._env)
    local resolve_string = settings.get

    local timeout, timeout_err = transport.config_timeout(ctx_all, openai_client._env, "OPENAI_TIMEOUT", 600)

    local config = {
        api_key = resolve_string("api_key", "OPENAI_API_KEY"),
        base_url = resolve_string("base_url", "OPENAI_BASE_URL") or "https://api.openai.com/v1",
        organization = resolve_string("organization", "OPENAI_ORGANIZATION"),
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
        request_id = http_response.headers["x-request-id"],
        organization = http_response.headers["openai-organization"],
        processing_ms = tonumber(http_response.headers["openai-processing-ms"]),
        version = http_response.headers["openai-version"]
    }

    local rate_limits = {}
    for header, value in pairs(http_response.headers) do
        if header:match("^x%-ratelimit") then
            local key = header:gsub("x%-ratelimit%-", ""):gsub("%-", "_")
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
        message = "OpenAI API error: " .. tostring(http_response.status_code)
    }

    local headers = http_response.headers or {}
    if headers["x-request-id"] then
        error_info.request_id = tostring(headers["x-request-id"])
    end

    local error_body = http_response.body
    if http_response.stream and (not error_body or error_body == "" or error_body == "no body") then
        error_body = transport.read_error_body(http_response.stream)
    end

    if error_body and error_body ~= "" and error_body ~= "no body" then
        local parsed, decode_err = json.decode(tostring(error_body))
        if not decode_err and parsed and parsed.error then
            error_info.message = parsed.error.message or error_info.message
            error_info.code = parsed.error.code
            error_info.param = parsed.error.param
            error_info.type = parsed.error.type
        end
    end

    error_info.metadata = extract_response_metadata(http_response)
    return error_info
end

local function prepare_headers(api_key, organization, method, additional_headers): {[string]: string}
    local headers: {[string]: string} = {}
    headers["Authorization"] = "Bearer " .. tostring(api_key)

    if method == "POST" or method == "PUT" or method == "PATCH" then
        headers["Content-Type"] = "application/json"
    end

    if organization then
        headers["OpenAI-Organization"] = tostring(organization)
    end

    if additional_headers then
        for header_name, header_value in pairs(additional_headers) do
            headers[tostring(header_name)] = tostring(header_value)
        end
    end

    return headers
end

function openai_client.request(endpoint_path, payload, options)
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
            message = transport.required_message("OpenAI API key is required", config.unresolved.api_key)
        }
    end

    local full_url = config.base_url .. endpoint_path
    local headers: {[string]: string} = prepare_headers(config.api_key, config.organization, method, config.headers)

    local http_options: {[string]: any} = {
        headers = headers,
        timeout = timeout,
    }

    if method == "POST" or method == "PUT" or method == "PATCH" then
        payload = payload or {}
        if options.stream then
            payload.stream = true
            http_options.stream = true
        end
        http_options.body = json.encode(payload)
    end

    local function send_once()
        return transport.dispatch(openai_client._http_client, method, full_url, http_options, config.deadline_at)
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

    local parsed, parse_err = json.decode(response.body or "")
    if parse_err then
        return nil, transport.redact_error({
            status_code = response.status_code,
            message = "Failed to parse OpenAI response: " .. parse_err,
            metadata = extract_response_metadata(response)
        }, transport.request_secrets(headers, config.headers))
    end

    if type(parsed) ~= "table" then
        return nil, transport.redact_error({
            status_code = response.status_code,
            message = "Invalid OpenAI response: expected a JSON object",
            metadata = extract_response_metadata(response)
        }, transport.request_secrets(headers, config.headers))
    end

    parsed.metadata = extract_response_metadata(response)
    return parsed
end

-- Process a /v1/responses streaming SSE response.
-- Each chunk is a `data: <json>` line; the JSON carries a `type` field that
-- names the event (e.g. response.output_text.delta). Multiple events are
-- separated by a blank line (\n\n).
function openai_client.process_stream(stream_response, callbacks): (string?, any, any)
    local redact_error = stream_redactors[stream_response]
    if not stream_response or not stream_response.stream then
        return nil, "Invalid stream response"
    end

    local content_chunks: {string} = {}
    local final_response = nil
    local final_usage = nil
    local response_id = nil
    local response_status = nil
    local incomplete_reason = nil
    local metadata = stream_response.metadata or {}

    local pending_calls: {[string]: any} = {}
    local pending_call_list: {any} = {}
    local sent_calls: {[string]: boolean} = {}

    callbacks = callbacks or {}
    local on_content = callbacks.on_content or function(...) end
    local on_tool_call = callbacks.on_tool_call or function(...) end
    local on_reasoning = callbacks.on_reasoning or function(...) end
    local on_error = callbacks.on_error or function(...) end
    local on_done = callbacks.on_done or function(...) end

    local function ensure_pending_call(key: string, output_index: any): any
        local entry = pending_calls[key]
        if not entry then
            entry = {
                key = key,
                output_index = output_index,
                seq = #pending_call_list + 1,
                arguments = nil,
                argument_chunks = {}
            }
            pending_calls[key] = entry
            pending_call_list[#pending_call_list + 1] = entry
        elseif output_index ~= nil and entry.output_index == nil then
            entry.output_index = output_index
        end
        return entry
    end

    local function materialize_arguments(call: any): string
        if call.arguments ~= nil then
            return call.arguments
        end
        local args = call.argument_chunks and table.concat(call.argument_chunks) or ""
        call.arguments = args
        call.argument_chunks = nil
        return args
    end

    local function ordered_calls(): {any}
        local list = {}
        for _, call in ipairs(pending_call_list) do
            list[#list + 1] = call
        end
        if #list > 1 then
            table.sort(list, function(a, b)
                local ai = type(a.output_index) == "number" and a.output_index or math.huge
                local bi = type(b.output_index) == "number" and b.output_index or math.huge
                if ai ~= bi then return ai < bi end
                return a.seq < b.seq
            end)
        end
        return list
    end

    local function emit_call(item_id: string)
        local call = pending_calls[item_id]
        if not call or not call.call_id or not call.name then return end
        if sent_calls[call.call_id] then return end
        sent_calls[call.call_id] = true
        on_tool_call({
            id = call.call_id,
            name = call.name,
            arguments = materialize_arguments(call)
        })
    end

    local function build_result(full_content: string, response_override: any)
        local tool_calls_out = {}
        for _, call in ipairs(ordered_calls()) do
            if call.call_id and call.name then
                table.insert(tool_calls_out, {
                    id = call.call_id,
                    name = call.name,
                    arguments = materialize_arguments(call)
                })
            end
        end

        local terminal_response = response_override or final_response
        local terminal_usage = terminal_response and terminal_response.usage or final_usage
        local terminal_status = terminal_response and terminal_response.status or response_status
        local terminal_response_id = terminal_response and terminal_response.id or response_id
        local terminal_incomplete_reason = incomplete_reason
        if terminal_response and terminal_response.incomplete_details then
            terminal_incomplete_reason = terminal_response.incomplete_details.reason
        end

        return {
            content = full_content,
            tool_calls = tool_calls_out,
            usage = terminal_usage,
            status = terminal_status,
            incomplete_reason = terminal_incomplete_reason,
            response_id = terminal_response_id,
            response = terminal_response,
            metadata = metadata
        }
    end

    local function close_stream()
        local stream: any = stream_response.stream
        if type(stream.close) == "function" then
            pcall(function() stream:close() end)
        end
    end

    -- A Responses backend may deliver the assistant message only inside the
    -- terminal response payload, without output_text deltas. The output array
    -- holds the whole message, so take the text from there when the delta
    -- stream produced none.
    local function recover_terminal_content(full_content: string, terminal_response: any): string
        if full_content ~= "" then return full_content end
        if not terminal_response or not terminal_response.output then return full_content end
        local text = openai_mapper.collect_output_text(terminal_response.output)
        if text == "" then return full_content end
        on_content(text)
        return text
    end

    local function finish_stream(response_override: any): (string, any)
        for _, call in ipairs(ordered_calls()) do
            emit_call(call.key)
        end
        local full_content = table.concat(content_chunks)
        full_content = recover_terminal_content(full_content, response_override or final_response)
        local result: any = build_result(full_content, response_override)
        close_stream()
        on_done(result)
        return full_content, result
    end

    local finished = false
    local finished_content = ""
    local finished_result: any = nil
    local failed_error_info: any = nil

    local ok, err, is_read_err = transport.read_sse(stream_response.stream, function(_event_type, data_line)
        if data_line == "" or data_line == "[DONE]" then
            return false
        end

        local parsed, parse_err = json.decode(data_line)
        if parse_err or type(parsed) ~= "table" then
            return false
        end

        local etype = parsed.type

        if etype == "response.created" or etype == "response.in_progress" then
            if parsed.response then
                if parsed.response.id then response_id = parsed.response.id end
                if parsed.response.status then response_status = parsed.response.status end
            end
        elseif etype == "response.output_item.added" then
            local item = parsed.item
            if item and item.type == "function_call" then
                local key = item.id or item.call_id
                if key then
                    local entry = ensure_pending_call(key, parsed.output_index)
                    entry.call_id = item.call_id or entry.call_id
                    entry.name = item.name or entry.name
                    if item.arguments and item.arguments ~= "" then
                        entry.arguments = item.arguments
                        entry.argument_chunks = nil
                    end
                end
            end
        elseif etype == "response.output_text.delta" then
            if parsed.delta and parsed.delta ~= "" then
                content_chunks[#content_chunks + 1] = parsed.delta
                on_content(parsed.delta)
            end
        elseif etype == "response.function_call_arguments.delta" then
            local key = parsed.item_id
            if key then
                local entry = ensure_pending_call(key, parsed.output_index)
                if parsed.delta and parsed.delta ~= "" then
                    if entry.arguments ~= nil then
                        entry.argument_chunks = { entry.arguments, parsed.delta }
                        entry.arguments = nil
                    else
                        local chunks = entry.argument_chunks
                        chunks[#chunks + 1] = parsed.delta
                    end
                end
            end
        elseif etype == "response.function_call_arguments.done" then
            local key = parsed.item_id
            if key then
                local entry = ensure_pending_call(key, parsed.output_index)
                if parsed.arguments then
                    entry.arguments = parsed.arguments
                    entry.argument_chunks = nil
                end
                if parsed.name then
                    entry.name = parsed.name
                end
                emit_call(key)
            end
        elseif etype == "response.output_item.done" then
            local item = parsed.item
            if item and item.type == "function_call" then
                local key = item.id or item.call_id
                if key then
                    local entry = ensure_pending_call(key, parsed.output_index)
                    entry.call_id = item.call_id or entry.call_id
                    entry.name = item.name or entry.name
                    if item.arguments and item.arguments ~= "" then
                        entry.arguments = item.arguments
                        entry.argument_chunks = nil
                    end
                    emit_call(key)
                end
            end
        elseif etype == "response.reasoning_summary_text.delta" or etype == "response.reasoning_text.delta" then
            if parsed.delta and parsed.delta ~= "" then
                on_reasoning(parsed.delta, etype == "response.reasoning_text.delta" and "text" or "summary")
            end
        elseif etype == "response.completed" then
            if parsed.response then
                final_response = parsed.response
                final_usage = parsed.response.usage
                response_status = parsed.response.status or "completed"
                response_id = parsed.response.id or response_id
                if parsed.response.incomplete_details then
                    incomplete_reason = parsed.response.incomplete_details.reason
                end
                -- response.completed is the terminal event. Some
                -- Responses transports keep the HTTP connection alive,
                -- so waiting for EOF can block an otherwise finished turn.
                finished_content, finished_result = finish_stream(parsed.response)
                finished = true
                return true
            end
        elseif etype == "response.incomplete" then
            if parsed.response then
                final_response = parsed.response
                final_usage = parsed.response.usage
                response_status = parsed.response.status or "incomplete"
                if parsed.response.incomplete_details then
                    incomplete_reason = parsed.response.incomplete_details.reason
                end
                finished_content, finished_result = finish_stream(parsed.response)
                finished = true
                return true
            end
        elseif etype == "response.failed" or etype == "error" or etype == "response.error" then
            local err_payload = parsed.response and parsed.response.error or parsed.error or parsed
            local error_info = {
                message = (err_payload and err_payload.message) or "Responses stream failed",
                code = err_payload and err_payload.code,
                type = err_payload and err_payload.type,
                param = err_payload and err_payload.param
            }
            if redact_error then error_info = redact_error(error_info) end
            on_error(error_info)
            close_stream()
            failed_error_info = error_info
            return true, error_info.message
        end

        return false
    end)

    if not ok then
        if is_read_err then
            if redact_error then err = redact_error(err) end
            on_error(err)
            return nil, err
        end
        return nil, failed_error_info.message, { error = failed_error_info }
    end

    if finished then
        return finished_content, nil, finished_result
    end

    local error_info = {
        message = "OpenAI Responses stream ended before a terminal event",
        status_code = 500
    }
    on_error(error_info)
    close_stream()
    return nil, error_info.message, { error = error_info }
end

return openai_client
