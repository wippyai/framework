local claude_client = require("claude_client")
local mapper = require("mapper")
local output = require("output")
local wire_request = require("wire_request")
local json = require("json")
local route = require("route")

type ClassifyError = (http_err: any?) -> (string, string, table?)

local generate_handler = {
    _client = claude_client,
    _mapper = mapper,
    _output = output
}

local function handle_streaming(stream_response, context, stream_config, err)
    local streamer, streamer_err = generate_handler._output.streamer(
        tostring(stream_config.reply_to),
        tostring(stream_config.topic),
        stream_config.buffer_size or 10
    )

    if not streamer then
        return nil, err
            :from({ message = streamer_err or "Failed to create streamer", status_code = 500 })
            :build()
    end

    local tool_calls = {}
    local finish_reason = nil
    local final_usage = nil
    local deferred: any = nil

    local _, stream_err, stream_result = generate_handler._client.process_stream(stream_response, {
        on_content = function(chunk)
            streamer:buffer_content(chunk)
        end,

        on_thinking = function(chunk, kind)
            if context.thinking_display == "updates" then
                kind = chunk ~= "" and "progress" or nil
            end
            streamer:send_thinking(chunk, kind)
        end,

        on_tool_call = function(tool_info, arguments_text: string)
            local mapped_calls = generate_handler._mapper.map_tool_calls({ tool_info }, context.name_to_id_map)
            if mapped_calls[1] then
                table.insert(tool_calls, mapped_calls[1])
                streamer:send_tool_call(
                    tostring(mapped_calls[1].name),
                    arguments_text,
                    tostring(mapped_calls[1].id)
                )
            end
        end,

        on_error = function(error_info)
            local e = err:from(error_info):build()
            deferred = output.send_or_defer_error(streamer, tostring(e:kind()), tostring(e:message()))
        end,

        on_done = function(result)
            streamer:flush()
            finish_reason = result.finish_reason
            final_usage = result.usage
        end
    })

    if stream_err then
        return nil, err
            :from({ message = stream_err, status_code = 500 })
            :details(output.stream_error_details(streamer.sent_any == true, deferred))
            :build()
    end

    return generate_handler._mapper.format_streaming_response(
        stream_result,
        context.name_to_id_map,
        final_usage,
        finish_reason,
        stream_result.metadata,
        context.thinking_display
    )
end

function generate_handler.handler(contract_args)
    local err = output.errors.generate(contract_args)
        :classifier(generate_handler._mapper.classify_error :: ClassifyError)

    if not contract_args.model then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message("Model is required"):build()
    end

    if not contract_args.messages or #contract_args.messages == 0 then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message("Messages are required"):build()
    end

    local context = {
        model = contract_args.model,
        has_tools = (contract_args.tools and #contract_args.tools > 0),
        name_to_id_map = {}
    }

    local cache_ttl = (contract_args.options or {}).cache_ttl
    local cache_ttl_err = mapper.cache_ttl_error(cache_ttl)
    if cache_ttl_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(cache_ttl_err):build()
    end

    local deferred = nil
    if route.fact(contract_args.accepts, "deferred_tools", mapper.CAPABILITY) == true
        and (contract_args.options or {}).expect_tool_additions == true then
        deferred = generate_handler._mapper.plan_deferred_tools(contract_args.messages, contract_args.tools)
    end

    local mapped_messages = generate_handler._mapper.map_messages(contract_args.messages, {
        cache_ttl = cache_ttl,
        deferred = deferred
    })
    if #mapped_messages.messages == 0 then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(output.NO_TURN_MESSAGE):build()
    end
    -- Nothing has reached the client yet, so a streamed call can still move to a fallback.
    local function options_failure(message: string)
        local failure = err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(message)
        if contract_args.stream then
            failure = failure:details(output.stream_error_details(false, nil))
        end
        return failure:build()
    end
    local mapped_options, adjusted, options_err = generate_handler._mapper.map_options(contract_args.options or {}, contract_args.accepts)
    if options_err then
        return nil, options_failure(options_err)
    end
    local strict_err = route.strict_error(tostring(contract_args._provider_id or contract_args.model), contract_args._strict, adjusted)
    if strict_err then
        return nil, options_failure(strict_err)
    end

    local claude_payload = {
        model = contract_args.model,
        messages = mapped_messages.messages,
        max_tokens = mapped_options.max_tokens or mapper.DEFAULT_MAX_TOKENS
    }

    if mapped_messages.system then
        claude_payload.system = mapped_messages.system
    end

    for k, v in pairs(mapped_options) do
        if k ~= "max_tokens" then
            claude_payload[k] = v
        end
    end

    if contract_args.tools and #contract_args.tools > 0 then
        local claude_tools, name_to_id_map = generate_handler._mapper.map_tools(contract_args.tools, deferred)
        local tool_choice, tool_choice_error = generate_handler._mapper.map_tool_choice(
            contract_args.tool_choice,
            claude_tools,
            deferred and mapper.RESERVED_DEFERRED_TOOL.name or nil
        )

        if tool_choice_error then
            return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(tool_choice_error):build()
        end

        if #claude_tools > 0 then
            claude_payload.tools = claude_tools
            if tool_choice then
                claude_payload.tool_choice = tool_choice
            end
        end

        context.name_to_id_map = name_to_id_map
        context.has_tools = true
    end

    local overlay_err = wire_request.apply(claude_payload, (contract_args.options or {}).request, mapper.REQUEST_KEYS)
    if overlay_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(overlay_err):build()
    end

    local request_options = {
        timeout = contract_args.timeout,
        retry = contract_args.retry
    }

    local stream_config = nil
    if contract_args.stream and contract_args.stream.reply_to then
        request_options.stream = true
        stream_config = contract_args.stream
    end

    -- The binding depends on the thinking object as sent, so it is the last change to the payload.
    request_options.beta_features = generate_handler._mapper.bind_thinking(claude_payload, mapped_messages.stale_thinking)
    context.thinking_display = claude_payload.thinking and claude_payload.thinking.display

    local response, request_err = generate_handler._client.request(
        generate_handler._client.ENDPOINTS.MESSAGES,
        claude_payload,
        request_options
    )

    if request_err then
        local failure = err:from(request_err)
        if stream_config then
            failure = failure:details(output.stream_error_details(false, nil))
        end
        return nil, failure:build()
    end

    local result, result_err
    if stream_config then
        result, result_err = handle_streaming(response, context, stream_config, err)
    else
        result = generate_handler._mapper.format_success_response(response, contract_args.model, context.name_to_id_map, context.thinking_display)
    end

    route.attach_adjusted(result, adjusted)
    return result, result_err
end

return generate_handler
