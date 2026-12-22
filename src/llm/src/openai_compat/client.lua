local json = require("json")
local http_client = require("http_client")
local env = require("env")
local ctx = require("ctx")
local transport = require("transport")
local openai_mapper = require("openai_mapper")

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

    local timeout, timeout_err = transport.config_timeout(ctx_all, openai_client._env, "OPENAI_COMPAT_TIMEOUT", 600)

    local config = {
        api_key = resolve_string("api_key", "OPENAI_COMPAT_API_KEY"),
        base_url = resolve_string("base_url", "OPENAI_COMPAT_BASE_URL") or "https://api.openai.com/v1",
        organization = resolve_string("organization", "OPENAI_COMPAT_ORGANIZATION"),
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

    -- Add rate limit information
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

-- Parse error from OpenAI HTTP response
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

            -- Handle OpenRouter-style nested error metadata
            if parsed.error.metadata and parsed.error.metadata.raw then
                error_info.nested_error = parsed.error.metadata.raw
                error_info.provider_name = parsed.error.metadata.provider_name and tostring(parsed.error.metadata.provider_name)

                -- Try to parse the nested error for more specific info
                local nested_parsed, nested_err = json.decode(tostring(parsed.error.metadata.raw))
                if not nested_err and nested_parsed then
                    if nested_parsed.message then
                        error_info.detailed_message = tostring(nested_parsed.message)
                    end
                end
            end
        end
    end

    error_info.metadata = extract_response_metadata(http_response)

    return error_info
end

-- Prepare HTTP headers for OpenAI request
local function prepare_headers(api_key, organization, method, additional_headers): {[string]: string}
    local headers: {[string]: string} = {}
    headers["Authorization"] = "Bearer " .. tostring(api_key)

    -- Only add Content-Type for methods that have a body
    if method == "POST" or method == "PUT" or method == "PATCH" then
        headers["Content-Type"] = "application/json"
    end

    if organization then
        headers["OpenAI-Organization"] = tostring(organization)
    end

    -- Merge additional headers from context
    if additional_headers then
        for header_name, header_value in pairs(additional_headers) do
            headers[tostring(header_name)] = tostring(header_value)
        end
    end

    return headers
end

-- Main HTTP request function
function openai_client.request(endpoint_path, payload, options)
    options = options or {}
    local method = options.method or "POST"

    local config = resolve_config()
    local timeout, timeout_err = transport.resolve_timeout(options.timeout, "options.timeout", config.timeout, config.timeout_error)
    if timeout_err then
        if options.stream then timeout_err.stream_started = false end
        return nil, timeout_err
    end

    -- Validate API key
    if not config.api_key then
        local error_response = {
            status_code = 401,
            message = transport.required_message("OpenAI API key is required", config.unresolved.api_key)
        }
        return nil, error_response
    end

    -- Prepare request
    local full_url = config.base_url .. endpoint_path
    local headers: {[string]: string} = prepare_headers(config.api_key, config.organization, method, config.headers)

    local http_options: {[string]: any} = {
        headers = headers,
        timeout = timeout,
    }

    -- Handle payload and streaming for methods that support body
    if method == "POST" or method == "PUT" or method == "PATCH" then
        payload = payload or {}

        -- Handle streaming payload modifications BEFORE encoding
        if options.stream then
            payload.stream = true
            payload.stream_options = {
                include_usage = true
            }
        else
            if config.base_url:match("openrouter") then
                payload.usage = { include = true }
            end
        end

        http_options.body = json.encode(payload)

        -- Handle streaming http options
        if options.stream then
            http_options.stream = true
        end
    end

    local function send_once()
        return transport.dispatch(openai_client._http_client, method, full_url, http_options, config.deadline_at)
    end

    local retry = transport.request_retry(options.retry, config.retry)
    local response, request_error = transport.send(send_once, parse_error_response, retry, config.deadline_at)
    if not response then
        return nil, transport.redact_error(request_error, transport.request_secrets(headers, config.headers))
    end

    -- Handle streaming response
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

    -- Parse non-streaming response
    local parsed, parse_err = json.decode(response.body or "")
    if parse_err then
        local parse_error = {
            status_code = response.status_code,
            message = "Failed to parse OpenAI response: " .. parse_err,
            metadata = extract_response_metadata(response)
        }
        return nil, transport.redact_error(parse_error, transport.request_secrets(headers, config.headers))
    end

    if type(parsed) ~= "table" then
        return nil, transport.redact_error({
            status_code = response.status_code,
            message = "Invalid OpenAI response: expected a JSON object",
            metadata = extract_response_metadata(response)
        }, transport.request_secrets(headers, config.headers))
    end

    -- Add metadata to the response
    parsed.metadata = extract_response_metadata(response)

    return parsed
end

-- Process streaming response
function openai_client.process_stream(stream_response, callbacks)
    local redact_error = stream_redactors[stream_response]
    if not stream_response or not stream_response.stream then
        return nil, "Invalid stream response"
    end

    local full_content = ""
    local finish_reason = nil
    local usage = nil
    local metadata = stream_response.metadata or {}

    -- Track tool calls across chunks
    local tool_calls_accumulator = {}
    local sent_tool_calls = {}

    -- Keep the original details and the text emitted to callers in wire order.
    local reasoning_accumulator = {}
    local reasoning_chunks = {}

    -- Default callbacks
    callbacks = callbacks or {}
    local on_content = callbacks.on_content or function(...) end
    local on_tool_call = callbacks.on_tool_call or function(...) end
    local on_reasoning = callbacks.on_reasoning or function(...) end
    local on_error = callbacks.on_error or function(...) end
    local on_done = callbacks.on_done or function(...) end

    -- Plain reasoning text, as opposed to provider summaries, decides the stored kind.
    local reasoning_plain = false
    local function emit_reasoning(text: string, kind: string)
        reasoning_chunks[#reasoning_chunks + 1] = text
        if kind == "text" then reasoning_plain = true end
        on_reasoning(text, kind)
    end

    local leftover = ""

    while true do
        local chunk, err = stream_response.stream:read()

        if err then
            if redact_error then err = redact_error(err) end
            on_error(err)
            return nil, err
        end

        if not chunk then
            break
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

        local error_json = complete:match('data:%s*({.-"error":.-)%s*\n')
        if error_json then
            local parsed_error, parse_err = json.decode(tostring(error_json))
            if not parse_err and parsed_error and parsed_error.error then
                local error_info = {
                    message = parsed_error.error.message,
                    code = parsed_error.error.code,
                    type = parsed_error.error.type,
                    param = parsed_error.error.param
                }
                if redact_error then error_info = redact_error(error_info) end
                on_error(error_info)
                return nil, error_info.message, { error = error_info }
            end
        end

        for data_line in complete:gmatch('data:%s*(.-)%s*\n') do
            -- Skip empty data lines
            if data_line == "" then
                goto continue_line
            end

            -- Check for [DONE] marker
            if data_line == "[DONE]" then
                -- Process any remaining tool calls
                for id, tool_call in pairs(tool_calls_accumulator) do
                    if tool_call.name and tool_call.arguments and not sent_tool_calls[id] then
                        sent_tool_calls[id] = true
                        on_tool_call({
                            id = id,
                            name = tool_call.name,
                            arguments = tool_call.arguments
                        })
                    end
                end

                -- Create final result with reasoning if present
                local result = {
                    content = full_content,
                    finish_reason = finish_reason,
                    usage = usage,
                    metadata = metadata
                }

                -- Add reasoning details if accumulated
                if next(reasoning_accumulator) then
                    result.reasoning_details = reasoning_accumulator
                end
                if #reasoning_chunks > 0 then
                    result.reasoning = table.concat(reasoning_chunks)
                    result.reasoning_plain = reasoning_plain
                end

                on_done(result)
                return full_content, nil, result
            end

            -- Parse the JSON data
            local parsed, parse_err = json.decode(tostring(data_line))
            if parse_err or type(parsed) ~= "table" then
                local message = "Invalid OpenAI stream event: " .. tostring(parse_err or "expected a JSON object")
                if redact_error then message = redact_error(message) end
                on_error({ message = message, status_code = 500 })
                return nil, message
            end

            -- Process the delta if present
            if parsed.choices and parsed.choices[1] then
                local choice = parsed.choices[1]

                -- Handle content delta
                if choice.delta and choice.delta.content then
                    local content_chunk = choice.delta.content
                    full_content = full_content .. content_chunk
                    on_content(content_chunk)
                end

                -- Prefer detail text within a delta, where `reasoning` can mirror it.
                local details = choice.delta and choice.delta.reasoning_details
                local has_detail_text = false
                if type(details) == "table" then
                    for _, detail in ipairs(details) do
                        reasoning_accumulator[#reasoning_accumulator + 1] = detail
                        local text = type(detail) == "table" and detail.text
                        local summary = type(detail) == "table" and detail.summary
                        if type(text) == "string" and text ~= "" then
                            has_detail_text = true
                            emit_reasoning(text, "text")
                        elseif type(summary) == "string" and summary ~= "" then
                            has_detail_text = true
                            emit_reasoning(summary, "summary")
                        end
                    end
                end
                if not has_detail_text then
                    local text = openai_mapper.reasoning_text(choice.delta)
                    if text then emit_reasoning(text, "text") end
                end

                -- Handle tool call deltas
                if choice.delta and choice.delta.tool_calls then
                    for _, tool_call_delta in ipairs(choice.delta.tool_calls) do
                        local index = tool_call_delta.index
                        local id = tool_call_delta.id

                        -- Initialize tool call entry if new
                        if id and not tool_calls_accumulator[id] then
                            tool_calls_accumulator[id] = {
                                id = id,
                                index = index,
                                arguments = "",
                                name = nil
                            }
                        elseif not id and tool_call_delta.index ~= nil then
                            -- Find ID for this index
                            for tc_id, tc in pairs(tool_calls_accumulator) do
                                if tc.index == index then
                                    id = tc_id
                                    break
                                end
                            end
                        end

                        -- Update tool call info if we have a valid ID
                        if id then
                            if tool_call_delta.index ~= nil then
                                tool_calls_accumulator[id].index = tool_call_delta.index
                            end

                            if tool_call_delta["function"] then
                                if tool_call_delta["function"].name then
                                    tool_calls_accumulator[id].name = tool_call_delta["function"].name
                                end

                                if tool_call_delta["function"].arguments then
                                    tool_calls_accumulator[id].arguments =
                                        (tool_calls_accumulator[id].arguments or "") ..
                                        tool_call_delta["function"].arguments
                                end
                            end

                            -- Check if tool call is complete
                            local tool_call = tool_calls_accumulator[id] :: any
                            local is_complete, _ = json.decode(tostring(tool_call.arguments))
                            if tool_call.name and tool_call.arguments and not sent_tool_calls[id] and
                                (choice.finish_reason == "tool_calls" or is_complete) then
                                sent_tool_calls[id] = true
                                on_tool_call({
                                    id = id,
                                    name = tool_call.name,
                                    arguments = tool_call.arguments
                                })
                            end
                        end
                    end
                end

                -- Record finish reason if present
                if choice.finish_reason then
                    finish_reason = choice.finish_reason

                    -- Final check for tool calls on finish
                    if choice.finish_reason == "tool_calls" then
                        for id, tool_call in pairs(tool_calls_accumulator) do
                            if tool_call.name and tool_call.arguments and not sent_tool_calls[id] then
                                sent_tool_calls[id] = true
                                on_tool_call({
                                    id = id,
                                    name = tool_call.name,
                                    arguments = tool_call.arguments
                                })
                            end
                        end
                    end
                end
            end

            -- Capture usage info if present
            if parsed.usage then
                usage = parsed.usage
            end

            ::continue_line::
        end

        ::continue::
    end

    if finish_reason == nil then
        local message = "OpenAI stream ends before a finish reason or [DONE]"
        on_error({ message = message, status_code = 500 })
        return nil, message
    end

    -- Process any remaining tool calls
    for id, tool_call in pairs(tool_calls_accumulator) do
        if tool_call.name and tool_call.arguments and not sent_tool_calls[id] then
            sent_tool_calls[id] = true
            on_tool_call({
                id = id,
                name = tool_call.name,
                arguments = tool_call.arguments
            })
        end
    end

    -- Create final result with reasoning if present
    local result = {
        content = full_content,
        finish_reason = finish_reason,
        usage = usage,
        metadata = metadata
    }

    -- Add reasoning details if accumulated
    if next(reasoning_accumulator) then
        result.reasoning_details = reasoning_accumulator
    end
    if #reasoning_chunks > 0 then
        result.reasoning = table.concat(reasoning_chunks)
        result.reasoning_plain = reasoning_plain
    end

    on_done(result)
    return full_content, nil, result
end

return openai_client
