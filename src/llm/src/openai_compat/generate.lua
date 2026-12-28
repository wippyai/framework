local openai_client = require("openai_client")
local openai_mapper = require("openai_mapper")
local output = require("output")
local wire_request = require("wire_request")
local ctx = require("ctx")

type ClassifyError = (http_err: any?) -> (string, string, table?)

local generate_handler = {
    _client = openai_client,
    _mapper = openai_mapper,
    _output = output,
    _ctx = ctx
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

    local content_chunks: {string} = {}
    local tool_calls = {}
    local finish_reason = nil
    local final_usage = nil
    local reasoning_details = nil
    local reasoning_text = nil
    local reasoning_plain = false
    local deferred: any = nil

    local _, stream_err, _ = generate_handler._client.process_stream(stream_response, {
        on_content = function(chunk)
            streamer:buffer_content(chunk)
            if chunk ~= "" then
                content_chunks[#content_chunks + 1] = chunk
            end
        end,

        on_tool_call = function(tool_info)
            local mapped_calls = generate_handler._mapper.map_tool_calls({
                {
                    id = tool_info.id,
                    ["function"] = {
                        name = tool_info.name,
                        arguments = tool_info.arguments
                    }
                }
            }, context.tool_name_map)

            if mapped_calls[1] then
                table.insert(tool_calls, mapped_calls[1])
                streamer:send_tool_call(
                    tostring(mapped_calls[1].name),
                    tool_info.arguments,
                    tostring(mapped_calls[1].id)
                )
            end
        end,

        on_reasoning = function(reasoning_chunk, kind)
            if streamer.send_thinking then
                streamer:send_thinking(reasoning_chunk, kind)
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
            reasoning_details = result.reasoning_details
            reasoning_text = result.reasoning
            reasoning_plain = result.reasoning_plain == true
        end
    })

    if stream_err then
        return nil, err
            :from({ message = stream_err, status_code = 500 })
            :details(output.stream_error_details(streamer.sent_any == true, deferred))
            :build()
    end

    local response = {
        success = true,
        result = {
            content = table.concat(content_chunks),
            tool_calls = tool_calls
        },
        tokens = generate_handler._mapper.map_tokens(final_usage),
        finish_reason = generate_handler._mapper.map_finish_reason(finish_reason),
        metadata = stream_response.metadata or {}
    }

    generate_handler._mapper.map_thinking(response.metadata, reasoning_details, reasoning_text, reasoning_plain)

    return response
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
        tool_name_map = {},
        err = err
    }

    local declared_form = generate_handler._ctx.get("text_content")
    local text_content, text_content_err = generate_handler._mapper.text_content(declared_form)
    if text_content_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(text_content_err):build()
    end

    local system_placement, system_placement_err =
        generate_handler._mapper.system_placement(generate_handler._ctx.get("system_placement"))
    if system_placement_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(system_placement_err):build()
    end

    local reasoning_replay, reasoning_replay_err =
        generate_handler._mapper.reasoning_replay(generate_handler._ctx.get("reasoning_replay"))
    if reasoning_replay_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(reasoning_replay_err):build()
    end

    local messages = generate_handler._mapper.map_messages(contract_args.messages, {
        model = contract_args.model,
        text_content = text_content,
        system_placement = system_placement,
        reasoning_replay = reasoning_replay
    })

    local openai_payload = {
        model = contract_args.model,
        messages = messages
    }

    local mapped_options, options_err = generate_handler._mapper.map_options(contract_args.options, contract_args.accepts)
    if options_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(options_err):build()
    end
    for key, value in pairs(mapped_options) do
        openai_payload[key] = value
    end

    if contract_args.tools and #contract_args.tools > 0 then
        local openai_tools, tool_name_map = generate_handler._mapper.map_tools(contract_args.tools)
        local tool_choice, tool_choice_error = generate_handler._mapper.map_tool_choice(
            contract_args.tool_choice,
            contract_args.tools
        )

        if tool_choice_error then
            return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(tool_choice_error):build()
        end

        openai_payload.tools = openai_tools
        openai_payload.tool_choice = tool_choice
        context.tool_name_map = tool_name_map
        context.has_tools = true
    end

    local overlay_err = wire_request.apply(openai_payload, (contract_args.options or {}).request, openai_mapper.REQUEST_KEYS)
    if overlay_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(overlay_err):build()
    end

    local request_options = {
        timeout = contract_args.timeout,
        retry = contract_args.retry,
    }

    local stream_config = nil
    if contract_args.stream and contract_args.stream.reply_to then
        request_options.stream = true
        stream_config = contract_args.stream
    end

    local response, request_err = generate_handler._client.request(
        "/chat/completions",
        openai_payload,
        request_options
    )

    if request_err then
        local failure = err:from(request_err)
        if stream_config then
            failure = failure:details(output.stream_error_details(false, nil))
        end
        return nil, failure:build()
    end

    if stream_config then
        return handle_streaming(response, context, stream_config, err)
    end

    local success, mapped_response, mapped_err = pcall(function()
        return generate_handler._mapper.map_success_response(response, context)
    end)

    if not success then
        return nil, err
            :from({ message = mapped_response or "Failed to process OpenAI response", status_code = 500 })
            :build()
    end

    if mapped_err then
        return nil, mapped_err
    end

    return mapped_response
end

return generate_handler
