local json = require("json")
local thinking_display = require("thinking_display")
local tool_arguments = require("tool_arguments")
local output = require("output")
local uuid = require("uuid")
local route = require("route")
local prompt = require("prompt")

local mapper = {}

mapper.CAPABILITY = {
    name = "Google",
    defaults = { thinking = "none" },
    supported = {
        thinking = { adaptive = true, none = true },
        structured_output = { native = true },
        deferred_tools = { [false] = true }
    }
}

-- Wire body keys the driver builds structurally; options.request cannot set them.
mapper.REQUEST_KEYS = { "contents", "systemInstruction", "tools", "toolConfig" }
-- Structured output also owns the schema it sends.
-- Gemini accepts both field casings and a JSON-schema variant of the schema field.
mapper.STRUCTURED_REQUEST_KEYS = {
    "contents", "systemInstruction", "tools", "toolConfig",
    "generationConfig.responseSchema", "generationConfig.response_schema",
    "generationConfig.responseJsonSchema", "generationConfig.response_json_schema",
    "generationConfig.response_mime_type", "generationConfig.responseMimeType"
}

-- Remove elements that are not supported by Google
local function filter_tool_schema(schema)
    local function recursive_filter(obj)
        if type(obj) ~= "table" then
            return obj
        end

        obj.multipleOf = nil
        obj.additionalProperties = nil

        for key, value in pairs(obj) do
            if type(value) == "table" then
                obj[key] = recursive_filter(value)
            end
        end

        return obj
    end

    schema.examples = nil

    return recursive_filter(schema)
end

local function map_error_type(status_code, message, code, provider_type)
    if status_code == 402 or (status_code == 429
        and (code == "insufficient_quota" or provider_type == "insufficient_quota")) then
        return output.ERROR_TYPE.PAYMENT_REQUIRED
    end

    local error_type = output.ERROR_TYPE.SERVER_ERROR

    if status_code == 400 then
        error_type = output.ERROR_TYPE.INVALID_REQUEST
    elseif status_code == 401 or status_code == 403 then
        error_type = output.ERROR_TYPE.AUTHENTICATION
    elseif status_code == 404 then
        error_type = output.ERROR_TYPE.MODEL_ERROR
    elseif status_code == 429 then
        error_type = output.ERROR_TYPE.RATE_LIMIT
    elseif status_code and status_code >= 500 then
        error_type = output.ERROR_TYPE.SERVER_ERROR
    end

    if message then
        local lower_msg = message:lower()
        if lower_msg:match("context length") or lower_msg:match("maximum.+tokens") or lower_msg:match("string too long") then
            error_type = output.ERROR_TYPE.CONTEXT_LENGTH
        elseif lower_msg:match("content policy") or lower_msg:match("content filter") then
            error_type = output.ERROR_TYPE.CONTENT_FILTER
        elseif lower_msg:match("timeout") or lower_msg:match("timed out") then
            error_type = output.ERROR_TYPE.TIMEOUT
        elseif lower_msg:match("network") or lower_msg:match("connection") then
            error_type = output.ERROR_TYPE.NETWORK_ERROR
        end
    end

    return error_type
end

local function convert_image_content(content_part)
    if content_part.type == "image" and content_part.source then
        if content_part.source.type == "url" and content_part.source.mime_type then
            return {
                fileData = {
                    mimeType = content_part.source.mime_type,
                    fileUri = content_part.source.url
                }
            }
        elseif content_part.source.type == "base64" and content_part.source.mime_type and content_part.source.data then
            return {
                inlineData = {
                    mimeType = content_part.source.mime_type,
                    data = content_part.source.data
                }
            }
        end
    end
    return content_part
end

local function normalize_content(content)
    -- Handle empty/nil content
    if content == "" or content == nil then
        return { { text = "" } }
    end

    -- Handle string content
    if type(content) == "string" then
        return { { text = content } }
    end

    -- Handle array content
    if type(content) == "table" then
        local processed_content = {}
        for i, part in ipairs(content) do
            if part.type == "text" then
                local text_content = part.text
                while type(text_content) == "table" and text_content.text do
                    text_content = text_content.text
                end

                local text_part = {
                    text = tostring(text_content or "")
                }

                processed_content[i] = text_part
            else
                processed_content[i] = convert_image_content(part)
            end
        end
        return processed_content
    end

    return content
end

function mapper.map_messages(contract_messages, options)
    options = options or {}
    contract_messages = prompt.without_blank_text(contract_messages)
    local processed_messages = {}
    local system_instructions = {}
    local provider_call_ids = {}
    local call_parts, result_parts = {}, {}
    local function flush_tool_round()
        if #call_parts > 0 then
            local previous = processed_messages[#processed_messages]
            if previous and previous.role == "model" then
                for _, part in ipairs(call_parts) do table.insert(previous.parts, part) end
            else
                table.insert(processed_messages, { role = "model", parts = call_parts })
            end
        end
        if #result_parts > 0 then
            table.insert(processed_messages, { role = "user", parts = result_parts })
        end
        call_parts, result_parts = {}, {}
    end
    local i = 1

    while i <= #contract_messages do
        local msg = contract_messages[i]
        local positional = prompt.is_positional_note(msg)
        if msg.role ~= "function_call" and msg.role ~= "function_result" and msg.role ~= "cache_marker" then
            flush_tool_round()
        end

        if msg.role == "system" and not positional then
            table.insert(system_instructions, { text = mapper.standardize_content(msg.content) })
            i = i + 1
        elseif msg.role == "user" or msg.role == "developer" or positional then
            table.insert(processed_messages, { role = "user", parts = normalize_content(msg.content) })
            i = i + 1
        elseif msg.role == "assistant" then
            local assistant_msg = mapper.standardize_content(msg.content)
            if not prompt.is_blank(assistant_msg) then
                table.insert(processed_messages, { role = "model", parts = {{ text = assistant_msg }} })
            end

            i = i + 1
        elseif msg.role == "function_result" then
            local tool_content = nil

            if type(msg.content) == "table" then
                -- If it's an array containing a text part, extract the text
                if #msg.content == 1 and msg.content[1].type == "text" then
                    tool_content = msg.content[1].text
                else
                    -- Otherwise assume the table IS the structured content the function returned
                    tool_content = msg.content
                end
            elseif type(msg.content) == "string" then
                local decoded, decode_err = json.decode(msg.content)
                if not decode_err then
                    tool_content = decoded -- Use decoded table/value
                else
                    -- If not valid JSON, pass the raw string as content
                    tool_content = msg.content
                end
            elseif msg.content ~= nil then
                -- Handle other non-nil types (boolean, number)
                tool_content = msg.content
            else
                -- Default to empty object or string if content is nil
                tool_content = ""
            end

            local response = msg.is_error == true and { error = tool_content } or { content = tool_content }
            table.insert(result_parts, {
                functionResponse = {
                    id = provider_call_ids[msg.function_call_id],
                    name = msg.name,
                    response = response
                }
            })
            i = i + 1
        elseif msg.role == "function_call" then
            local arguments = msg.function_call.arguments
            if type(arguments) == "string" then
                local decoded_obj = nil
                if arguments:match("^%s*{") then
                    local wrapped, parse_err = tool_arguments.decode_json("[" .. arguments .. "]")
                    if not parse_err and type(wrapped) == "table" and #wrapped == 1 and type(wrapped[1]) == "table" then
                        decoded_obj = wrapped[1]
                    end
                end
                arguments = decoded_obj or { _raw_arguments = arguments }
            elseif arguments ~= nil and type(arguments) ~= "table" then
                arguments = { _raw_arguments = arguments }
            end

            local part = {
                functionCall = {
                    name = msg.function_call.name,
                    args = (type(arguments) == "table" and next(arguments) ~= nil) and arguments or nil
                }
            }
            if msg.function_call.provider_metadata and msg.function_call.provider_metadata.thought_signature then
                part.thoughtSignature = msg.function_call.provider_metadata.thought_signature
            end
            local provider_id = msg.function_call.provider_metadata
                and msg.function_call.provider_metadata.function_call_id
            if type(provider_id) == "string" and provider_id ~= "" then
                part.functionCall.id = provider_id
                if msg.function_call.id then provider_call_ids[msg.function_call.id] = provider_id end
            end
            table.insert(call_parts, part)
            i = i + 1
        else
            -- Skip unknown message types
            i = i + 1
        end
    end
    flush_tool_round()
    return processed_messages, system_instructions
end

function mapper.map_tools(contract_tools)
    if not contract_tools or #contract_tools == 0 then
        return nil
    end

    local tools = {}

    -- A table schema is reduced to the OpenAPI subset `parameters` accepts. A
    -- json.raw schema is JSON Schema text sent as written, member order
    -- included, through `parametersJsonSchema`, which takes JSON Schema as is.
    for _, tool in ipairs(contract_tools) do
        if tool.name and tool.schema then
            local declaration: table = { name = tool.name, description = tool.description }
            if type(tool.schema) == "userdata" then
                declaration.parametersJsonSchema = tool.schema
            else
                declaration.parameters = filter_tool_schema(tool.schema)
            end
            table.insert(tools, declaration)
        end
    end

    return tools
end

function mapper.map_tool_config(contract_choice, available_tools)
    if not contract_choice or contract_choice == "auto" or contract_choice == "any" or contract_choice == "" then
        return {mode = "AUTO"}, nil
    elseif contract_choice == "none" then
        return {mode = "NONE"}, nil
    elseif type(contract_choice) == "string" then
        -- Specific tool name - verify it exists
        for _, tool in ipairs(available_tools or {}) do
            if tool.name == contract_choice then
                return {
                    mode = "ANY",
                    allowedFunctionNames = { contract_choice }
                }, nil
            end
        end
        return nil, "Tool '" .. contract_choice .. "' not found in available tools"
    end

    return "AUTO", nil
end

function mapper.map_options(contract_options, accepts)
    local unsupported = route.unsupported_fact_error(accepts, mapper.CAPABILITY)
    if unsupported then
        return nil, unsupported
    end
    if not contract_options then return {} end

    local options = {
        maxOutputTokens = contract_options.max_tokens,
        temperature = contract_options.temperature,
        stopSequences = contract_options.stop_sequences,
        topP = contract_options.top_p,
        seed = contract_options.seed,
        presencePenalty = contract_options.presence_penalty,
        frequencyPenalty = contract_options.frequency_penalty
    }
    local display = thinking_display.resolve(contract_options.thinking_display, "google")
    if display and route.fact(accepts, "thinking", mapper.CAPABILITY) ~= "none" then
        options.thinkingConfig = { includeThoughts = display == "summarized" }
    end
    return options
end

function mapper.map_tool_calls(content_parts)
    if not content_parts or #content_parts == 0 then
        return {}
    end

    local contract_tool_calls = {}
    for _, content_part in ipairs(content_parts) do
        if content_part.functionCall then
            -- Allocate once: streamed updates and the final response must use the same ID.
            local provider_id = content_part.functionCall.id
            if type(provider_id) ~= "string" or provider_id == "" then provider_id = nil end
            if not content_part._call_id then
                if provider_id then
                    content_part._call_id = provider_id
                else
                    local id, err = uuid.v7()
                    if err then error(err) end
                    content_part._call_id = (content_part.functionCall.name or "func") .. "_" .. id
                end
            end
            local call = {
                id = content_part._call_id,
                name = content_part.functionCall.name,
                arguments = content_part.functionCall.args or {},
            }
            if content_part.thoughtSignature or provider_id then
                call.provider_metadata = {
                    thought_signature = content_part.thoughtSignature,
                    function_call_id = provider_id,
                }
            end
            table.insert(contract_tool_calls, call)
        end
    end

    return contract_tool_calls
end

local FINISH_REASON_MAP = {}
FINISH_REASON_MAP["STOP"] = output.FINISH_REASON.STOP
FINISH_REASON_MAP["MAX_TOKENS"] = output.FINISH_REASON.LENGTH
FINISH_REASON_MAP["SAFETY"] = output.FINISH_REASON.CONTENT_FILTER
FINISH_REASON_MAP["RECITATION"] = output.FINISH_REASON.CONTENT_FILTER
FINISH_REASON_MAP["LANGUAGE"] = output.FINISH_REASON.CONTENT_FILTER
FINISH_REASON_MAP["BLOCKLIST"] = output.FINISH_REASON.CONTENT_FILTER
FINISH_REASON_MAP["PROHIBITED_CONTENT"] = output.FINISH_REASON.CONTENT_FILTER
FINISH_REASON_MAP["SPII"] = output.FINISH_REASON.CONTENT_FILTER
FINISH_REASON_MAP["IMAGE_SAFETY"] = output.FINISH_REASON.CONTENT_FILTER
FINISH_REASON_MAP["MALFORMED_FUNCTION_CALL"] = output.FINISH_REASON.ERROR
FINISH_REASON_MAP["OTHER"] = output.FINISH_REASON.ERROR

function mapper.map_finish_reason(openai_finish_reason)
    return FINISH_REASON_MAP[tostring(openai_finish_reason)] or output.FINISH_REASON.ERROR
end

function mapper.map_tokens(google_usage)
    if not google_usage then
        return nil
    end

    local tokens = {
        prompt_tokens = google_usage.promptTokenCount or 0,
        completion_tokens = google_usage.candidatesTokenCount or 0,
        total_tokens = google_usage.totalTokenCount or 0,
        cache_write_tokens = 0,
        cache_read_tokens = 0,
        thinking_tokens = google_usage.thoughtsTokenCount
    }

    if google_usage.cachedContentTokenCount then
        local cached = tonumber(google_usage.cachedContentTokenCount) or 0
        tokens.cache_read_tokens = cached
        tokens.prompt_tokens = tokens.prompt_tokens - cached
    end

    return tokens
end

function mapper.map_success_response(google_response)
    if not google_response or not google_response.candidates or #google_response.candidates == 0 then
        error("Invalid Google response structure")
    end

    local content = ""
    local thoughts = ""
    local candidate = google_response.candidates[1]

    local tool_calls = {}
    if candidate.content and candidate.content.parts then
        for _, content_part in ipairs(candidate.content.parts) do
            if content_part.thought == true then
                thoughts = thoughts .. (content_part.text or "")
            elseif content_part.text then
                content = content .. content_part.text
            elseif content_part.functionCall then
                table.insert(tool_calls, content_part)
            end
        end
    end

    local response = {
        success = true,
        metadata = google_response.metadata or {}
    }
    thinking_display.capture(response.metadata, thoughts, "summary")
    local mapped_tool_calls = {}
    if #tool_calls > 0 then
        mapped_tool_calls = mapper.map_tool_calls(tool_calls)
    end

    response.result = {
        content = content,
        tool_calls = mapped_tool_calls
    }

    local mapped_reason = mapper.map_finish_reason(candidate.finishReason or "UNKNOWN")
    if #tool_calls > 0 and mapped_reason == output.FINISH_REASON.STOP then
        response.finish_reason = output.FINISH_REASON.TOOL_CALL
    else
        response.finish_reason = mapped_reason
    end

    response.tokens = mapper.map_tokens(google_response.usageMetadata)

    return response
end

function mapper.classify_error(google_error: any?): (string, string, table?)
    if not google_error then
        return output.ERROR_TYPE.SERVER_ERROR, "Unknown Google error", nil
    end

    local message = google_error.message or "Google API error"
    local kind = map_error_type(google_error.status_code, message, google_error.code, google_error.type)

    local details = {
        status_code = google_error.status_code,
        code = google_error.code,
        type = google_error.type
    }
    if google_error.metadata then
        if google_error.metadata.request_id then details.request_id = google_error.metadata.request_id end
    end

    return kind, tostring(message), details
end

-- Standardize content to a simple string (for instructions)
function mapper.standardize_content(content)
    if type(content) == "string" then
        return content
    elseif type(content) == "table" then
        local result = ""
        for _, part in ipairs(content) do
            if part.type == "text" and type(part.text) == "string" and part.text ~= "" then
                result = result .. part.text
            end
        end
        return result
    end
    return ""
end

return mapper
