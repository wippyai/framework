local bedrock_client = require("bedrock_client")
local mapper = require("mapper")
local output = require("output")
local wire_request = require("wire_request")
local route = require("route")

type ClassifyError = (http_err: any?) -> (string, string, table?)

local generate_handler = {
    _client = bedrock_client,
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

    local _, stream_err, stream_result = generate_handler._client.process_converse_stream(stream_response, {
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
        name_to_id_map = {}
    }

    local mapped, media_err = generate_handler._mapper.map_messages(contract_args.messages)
    if media_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(media_err):build()
    end
    if #mapped.messages == 0 then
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
    local inference_config, additional_fields, adjusted, options_err = generate_handler._mapper.map_options(contract_args.options or {}, contract_args.accepts)
    if options_err then
        return nil, options_failure(options_err)
    end
    local strict_err = route.strict_error(tostring(contract_args._provider_id or contract_args.model), contract_args._strict, adjusted)
    if strict_err then
        return nil, options_failure(strict_err)
    end

    if not inference_config.maxTokens then
        inference_config.maxTokens = mapper.DEFAULT_MAX_TOKENS
    end

    local converse_payload = {
        messages = mapped.messages
    }

    if mapped.system then
        converse_payload.system = mapped.system
    end

    if next(inference_config) then
        converse_payload.inferenceConfig = inference_config
    end

    if next(additional_fields) then
        converse_payload.additionalModelRequestFields = additional_fields
    end

    if contract_args.tools and #contract_args.tools > 0 then
        local converse_tools, name_to_id_map = generate_handler._mapper.map_tools(contract_args.tools)

        if converse_tools then
            converse_payload.toolConfig = {
                tools = converse_tools
            }

            local tool_choice = generate_handler._mapper.map_tool_choice(
                contract_args.tool_choice,
                converse_tools
            )
            if tool_choice then
                converse_payload.toolConfig.toolChoice = tool_choice
            end
        end

        context.name_to_id_map = name_to_id_map
    end

    local streaming = (contract_args.stream and contract_args.stream.reply_to) and true or false
    local guardrail_err = generate_handler._mapper.apply_guardrail(converse_payload, mapped,
        contract_args.options, streaming)
    if guardrail_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(guardrail_err):build()
    end

    local overlay_err = wire_request.apply(converse_payload, (contract_args.options or {}).request, mapper.REQUEST_KEYS)
    if overlay_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(overlay_err):build()
    end

    local request_options = {
        timeout = contract_args.timeout,
        retry = contract_args.retry
    }

    -- The binding depends on the thinking object as sent, so it is the last change to the payload.
    local bind_err = generate_handler._mapper.bind_thinking(converse_payload, mapped.stale_thinking)
    if bind_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(bind_err):build()
    end
    local fields = converse_payload.additionalModelRequestFields
    context.thinking_display = fields and fields.thinking and fields.thinking.display

    if streaming then
        local stream_response, stream_err = generate_handler._client.converse_stream(
            contract_args.model,
            converse_payload,
            request_options
        )

        if stream_err then
            return nil, err:from(stream_err):details(output.stream_error_details(false, nil)):build()
        end

        local result, result_err = handle_streaming(stream_response, context, contract_args.stream, err)
        route.attach_adjusted(result, adjusted)
        return result, result_err
    end

    local response, request_err = generate_handler._client.converse(
        contract_args.model,
        converse_payload,
        request_options
    )

    if request_err then
        return nil, err:from(request_err):build()
    end

    local result = generate_handler._mapper.format_success_response(response, context.name_to_id_map, context.thinking_display)
    route.attach_adjusted(result, adjusted)
    return result
end

return generate_handler
