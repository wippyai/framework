local bedrock_client = require("bedrock_client")
local mapper = require("mapper")
local output = require("output")
local wire_request = require("wire_request")
local json = require("json")
local route = require("route")

type ClassifyError = (http_err: any?) -> (string, string, table?)

local structured_output_handler = {
    _client = bedrock_client,
    _mapper = mapper,
    _output = output
}

local function validate_schema(schema)
    local schema_errors = {}

    if not schema or type(schema) ~= "table" then
        table.insert(schema_errors, "Schema must be a table")
        return false, schema_errors
    end

    if schema.type ~= "object" then
        table.insert(schema_errors, "Root schema must be type 'object'")
    end

    if schema.additionalProperties ~= false then
        table.insert(schema_errors, "Root schema must have 'additionalProperties: false' for reliable structured output")
    end

    if schema.properties and type(schema.properties) == "table" then
        local property_names = {}
        for name, _ in pairs(schema.properties) do
            table.insert(property_names, name)
        end

        if not schema.required or type(schema.required) ~= "table" then
            table.insert(schema_errors, "Schema must have 'required' array when properties are defined")
        else
            local missing = {}
            for _, prop_name in ipairs(property_names) do
                local found = false
                for _, req_prop in ipairs(schema.required) do
                    if req_prop == prop_name then
                        found = true
                        break
                    end
                end
                if not found then
                    table.insert(missing, prop_name)
                end
            end

            if #missing > 0 then
                table.insert(schema_errors, "All properties must be marked as required: " .. table.concat(missing, ", "))
            end
        end
    end

    return #schema_errors == 0, schema_errors
end

function structured_output_handler.handler(contract_args)
    local err = output.errors.structured_output(contract_args)
        :classifier(structured_output_handler._mapper.classify_error :: ClassifyError)

    if not contract_args.model then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message("Model is required"):build()
    end

    if not contract_args.messages or #contract_args.messages == 0 then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message("Messages are required"):build()
    end

    if not contract_args.schema then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message("Schema is required for structured output"):build()
    end

    local schema_valid, schema_errors = validate_schema(contract_args.schema)
    if not schema_valid then
        return nil, err
            :kind(output.ERROR_TYPE.INVALID_REQUEST)
            :message("Invalid schema: " .. table.concat(schema_errors, "; "))
            :details({ schema_errors = schema_errors })
            :build()
    end

    local forced_err = route.forced_tool_output_error(contract_args.accepts, structured_output_handler._mapper.CAPABILITY)
    if forced_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(forced_err):build()
    end

    local mapped, media_err = structured_output_handler._mapper.map_messages(contract_args.messages)
    if media_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(media_err):build()
    end
    if #mapped.messages == 0 then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(output.NO_TURN_MESSAGE):build()
    end
    local inference_config, additional_fields, adjusted, options_err = structured_output_handler._mapper.map_options(contract_args.options or {}, contract_args.accepts)
    if options_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(options_err):build()
    end
    local strict_err = route.strict_error(tostring(contract_args._provider_id or contract_args.model), contract_args._strict, adjusted)
    if strict_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(strict_err):build()
    end

    if not inference_config.maxTokens then
        inference_config.maxTokens = mapper.DEFAULT_MAX_TOKENS
    end

    -- Build tool for structured output extraction
    local structured_tool = {
        toolSpec = {
            name = "structured_output",
            description = "Generate structured output matching the required schema. Use this tool to return data in the exact format specified.",
            inputSchema = {
                json = contract_args.schema
            }
        }
    }

    -- Use toolChoice.any with a single tool: equivalent to forcing that tool,
    -- but compatible with models that reject specific tool choice (e.g. Mistral).
    local converse_payload = {
        messages = mapped.messages,
        toolConfig = {
            tools = { structured_tool },
            toolChoice = { any = table.create(0, 1) }
        }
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

    local guardrail_err = structured_output_handler._mapper.apply_guardrail(converse_payload, mapped,
        contract_args.options, false)
    if guardrail_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(guardrail_err):build()
    end

    local overlay_err = wire_request.apply(converse_payload, (contract_args.options or {}).request, mapper.REQUEST_KEYS)
    if overlay_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(overlay_err):build()
    end

    -- The binding depends on the thinking object as sent, so it is the last change to the payload.
    local bind_err = structured_output_handler._mapper.bind_thinking(converse_payload, mapped.stale_thinking)
    if bind_err then
        return nil, err:kind(output.ERROR_TYPE.INVALID_REQUEST):message(bind_err):build()
    end

    local response, request_err = structured_output_handler._client.converse(
        contract_args.model,
        converse_payload,
        { timeout = contract_args.timeout, retry = contract_args.retry }
    )

    if request_err then
        return nil, err:from(request_err):build()
    end
    local usage = type(response) == "table" and response.usage
    if type(usage) == "table" then
        for _, key in ipairs({ "inputTokens", "outputTokens", "cacheWriteInputTokens", "cacheReadInputTokens" }) do
            if usage[key] ~= nil and type(usage[key]) ~= "number" then usage = nil; break end
        end
    end
    local tokens = type(usage) == "table" and structured_output_handler._mapper.map_tokens(usage) or nil
    local stop_reason = type(response) == "table" and response.stopReason or nil
    local finish_reason = type(stop_reason) == "string" and structured_output_handler._mapper.map_finish_reason(stop_reason) or nil
    err:response(tokens, finish_reason)

    -- Extract tool_use block from response (mapper handles text-JSON fallback
    -- for models that return tool calls as text instead of native toolUse blocks)
    local extracted = structured_output_handler._mapper.extract_response_content(
        response,
        { structured_output = true }
    )

    if finish_reason == output.FINISH_REASON.CONTENT_FILTER then
        local message = "Bedrock stopped the structured output request (stopReason " .. stop_reason .. ")"
        if extracted.content ~= "" then
            message = message .. ": " .. extracted.content
        end
        return nil, err
            :kind(output.ERROR_TYPE.CONTENT_FILTER)
            :message(message)
            :details({ request_id = response.metadata and response.metadata.request_id or nil })
            :build()
    end

    local tool_use_input = nil
    for _, tc in ipairs(extracted.tool_calls) do
        if tc.name == "structured_output" then
            tool_use_input = tc.arguments
            break
        end
    end

    if not tool_use_input then
        return nil, err
            :kind(output.ERROR_TYPE.SERVER_ERROR)
            :message("Model failed to use the structured_output tool")
            :details(response and response.metadata or nil)
            :build()
    end

    local result = {
        success = true,
        result = {
            data = tool_use_input
        },
        tokens = structured_output_handler._mapper.map_tokens(response.usage),
        finish_reason = "stop",
        metadata = structured_output_handler._mapper.format_success_response(response, {},
            converse_payload.additionalModelRequestFields and converse_payload.additionalModelRequestFields.thinking
                and converse_payload.additionalModelRequestFields.thinking.display).metadata
    }
    result.metadata.guardrail_trace = structured_output_handler._mapper.guardrail_trace(response)
    route.attach_adjusted(result, adjusted)
    return result
end

return structured_output_handler
