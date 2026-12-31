local thinking = require("thinking")
local thinking_display = require("thinking_display")
local output = require("output")
local prompt = require("prompt")
local json = require("json")
local tool_arguments = require("tool_arguments")
local route = require("route")
local transport = require("transport")
local tool_ids = require("tool_id")

local mapper = {}

mapper.CAPABILITY = {
    name = "Bedrock",
    defaults = {
        thinking = "budget",
        sampling = true,
        forced_tool_choice = true,
        structured_output = "tool"
    },
    supported = {
        thinking = { adaptive = true, budget = true, none = true, always = true },
        structured_output = { tool = true },
        deferred_tools = { [false] = true }
    }
}

-- Wire body keys the driver builds structurally; options.request cannot set them.
mapper.REQUEST_KEYS = { "messages", "system", "toolConfig" }

-- Output sent for a request that leaves max_tokens unset; the driver binding's
-- meta.output_policy declares the same value so admission can reserve it.
mapper.DEFAULT_MAX_TOKENS = 2000

local MAX_CACHE_CHECKPOINTS = 4

-- ToolUseBlock.toolUseId and ToolResultBlock.toolUseId: at most 64 characters.
local MAX_TOOL_ID_LENGTH = 64

-- Converse stopReason -> contract finish_reason
mapper.FINISH_REASON_MAP = {} :: {[string]: string}
mapper.FINISH_REASON_MAP["end_turn"] = output.FINISH_REASON.STOP
mapper.FINISH_REASON_MAP["max_tokens"] = output.FINISH_REASON.LENGTH
mapper.FINISH_REASON_MAP["stop_sequence"] = output.FINISH_REASON.STOP
mapper.FINISH_REASON_MAP["tool_use"] = output.FINISH_REASON.TOOL_CALL
mapper.FINISH_REASON_MAP["guardrail_intervened"] = output.FINISH_REASON.CONTENT_FILTER
mapper.FINISH_REASON_MAP["content_filtered"] = output.FINISH_REASON.CONTENT_FILTER

mapper.HTTP_STATUS_MAP = {} :: {[number]: string}
mapper.HTTP_STATUS_MAP[400] = output.ERROR_TYPE.INVALID_REQUEST
mapper.HTTP_STATUS_MAP[401] = output.ERROR_TYPE.AUTHENTICATION
mapper.HTTP_STATUS_MAP[402] = output.ERROR_TYPE.PAYMENT_REQUIRED
mapper.HTTP_STATUS_MAP[403] = output.ERROR_TYPE.AUTHENTICATION
mapper.HTTP_STATUS_MAP[404] = output.ERROR_TYPE.MODEL_ERROR
mapper.HTTP_STATUS_MAP[413] = output.ERROR_TYPE.INVALID_REQUEST
mapper.HTTP_STATUS_MAP[429] = output.ERROR_TYPE.RATE_LIMIT
mapper.HTTP_STATUS_MAP[500] = output.ERROR_TYPE.SERVER_ERROR
mapper.HTTP_STATUS_MAP[502] = output.ERROR_TYPE.SERVER_ERROR
mapper.HTTP_STATUS_MAP[503] = output.ERROR_TYPE.SERVER_ERROR

local function approximate_token_count(text)
    if not text or text == "" then return 0 end
    return math.ceil(string.len(text) / 4)
end

function mapper.classify_error(bedrock_error: any?): (string, string, table?)
    if not bedrock_error then
        return output.ERROR_TYPE.SERVER_ERROR, "Unknown Bedrock error", nil
    end

    local kind = output.ERROR_TYPE.SERVER_ERROR
    local message = bedrock_error.message or "Unknown Bedrock API error"

    if bedrock_error.status_code then
        kind = mapper.HTTP_STATUS_MAP[bedrock_error.status_code] or output.ERROR_TYPE.SERVER_ERROR
    end

    local provider_error = bedrock_error.error
    if bedrock_error.status_code == 429 and provider_error
        and (provider_error.code == "insufficient_quota" or provider_error.type == "insufficient_quota") then
        kind = output.ERROR_TYPE.PAYMENT_REQUIRED
    end

    local details = {
        status_code = bedrock_error.status_code,
        type = bedrock_error.type
    }
    if bedrock_error.metadata then
        if bedrock_error.metadata.request_id then details.request_id = bedrock_error.metadata.request_id end
    end

    return kind, tostring(message), details
end

function mapper.map_tokens(converse_usage)
    if not converse_usage then
        return nil
    end

    local tokens = output.usage(
        converse_usage.inputTokens or 0,
        converse_usage.outputTokens or 0,
        0,
        converse_usage.cacheWriteInputTokens or 0,
        converse_usage.cacheReadInputTokens or 0
    )

    tokens.cache_write_tokens = converse_usage.cacheWriteInputTokens or 0
    tokens.cache_read_tokens = converse_usage.cacheReadInputTokens or 0

    return tokens
end

function mapper.map_finish_reason(stop_reason)
    return mapper.FINISH_REASON_MAP[stop_reason] or stop_reason
end

local media_formats = {
    image = { ["image/gif"] = "gif", ["image/jpeg"] = "jpeg", ["image/jpg"] = "jpeg",
        ["image/pjpeg"] = "jpeg", ["image/png"] = "png", ["image/webp"] = "webp" },
    document = {
        ["application/pdf"] = "pdf", ["text/csv"] = "csv", ["text/html"] = "html",
        ["text/plain"] = "txt", ["text/markdown"] = "md", ["text/x-markdown"] = "md",
        ["application/msword"] = "doc", ["application/vnd.ms-excel"] = "xls",
        ["application/vnd.openxmlformats-officedocument.wordprocessingml.document"] = "docx",
        ["application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"] = "xlsx",
    },
}

-- Some existing callers use the Converse format itself as the MIME subtype.
local document_formats = { pdf = true, csv = true, doc = true, docx = true,
    xls = true, xlsx = true, html = true, txt = true, md = true }

local function media_block(part)
    local source = part.source
    if not source or source.type ~= "base64" then return nil end
    local mime = source.mime_type
    local format
    if mime == nil then
        format = part.type == "image" and "png" or "pdf"
    else
        local key = type(mime) == "string" and (mime:lower() .. ";"):match("^%s*([^;]-)%s*;") or nil
        local formats = media_formats[part.type]
        format = formats and key and formats[key]
        if not format and key and part.type == "document" then
            local subtype = key:match("^[^/]+/([^/]+)$")
            if subtype and document_formats[subtype] then format = subtype end
        end
        if not format then
            return nil, "Unsupported Bedrock " .. part.type .. " MIME type: " .. tostring(mime)
        end
    end
    local block = { format = format, source = { bytes = source.data } }
    if part.type == "document" then block.name = "document" end
    return { [part.type] = block }
end

local function user_content_blocks(content, developer: boolean)
    local content_blocks = {}
    local function text_of(value: string): string
        return developer and prompt.developer_instruction(value) or value
    end
    if type(content) == "string" then
        table.insert(content_blocks, { text = text_of(content) })
    elseif type(content) == "table" then
        for _, part in ipairs(content) do
            if part.type == "text" and part.text then
                table.insert(content_blocks, { text = text_of(part.text) })
            elseif part.type == "image" or part.type == "document" then
                local block, err = media_block(part)
                if err then return nil, err end
                if block then table.insert(content_blocks, block) end
            end
        end
    end
    return content_blocks
end

local function normalize_tool_arguments(raw_arguments)
    local arguments = raw_arguments
    if type(arguments) == "string" then
        local parsed, parse_err = tool_arguments.decode_json(arguments)
        if not parse_err and type(parsed) == "table" then
            arguments = parsed
        else
            arguments = { value = arguments }
        end
    end
    if not arguments or type(arguments) ~= "table" then
        arguments = { run = true }
    end
    if next(arguments) == nil then
        arguments = { run = true }
    end
    return arguments
end

local function last_cacheable_message_position(messages)
    for message_index = #messages, 1, -1 do
        local content: any = messages[message_index].content or {}
        for block_index = #content, 1, -1 do
            local block = content[block_index]
            if block and ((block.text and not prompt.is_blank(block.text)) or block.toolUse or block.toolResult
                or block.image or block.document) then
                return { message = message_index, block = block_index }
            end
        end
    end
    return nil
end

local function select_cache_positions(system_positions, message_positions)
    local unique_system, unique_messages = {}, {}
    local seen_system, seen_messages = {}, {}
    for _, pos in ipairs(system_positions) do
        if not seen_system[pos] then
            unique_system[#unique_system + 1] = pos
            seen_system[pos] = true
        end
    end
    for _, pos in ipairs(message_positions) do
        local key = tostring(pos.message) .. ":" .. tostring(pos.block)
        if not seen_messages[key] then
            unique_messages[#unique_messages + 1] = pos
            seen_messages[key] = true
        end
    end

    local final_system, final_messages = {}, {}
    local system_limit = MAX_CACHE_CHECKPOINTS - (#unique_messages > 0 and 1 or 0)
    for i = 1, math.min(#unique_system, system_limit) do
        final_system[#final_system + 1] = unique_system[i]
    end
    local remaining = MAX_CACHE_CHECKPOINTS - #final_system
    for i = math.max(1, #unique_messages - remaining + 1), #unique_messages do
        final_messages[#final_messages + 1] = unique_messages[i]
    end
    return final_system, final_messages
end

-- A stored thinking or redacted_thinking block as a Converse reasoningContent block.
local function reasoning_content(block)
    if block.type == "thinking" then
        return { reasoningContent = { reasoningText = { text = block.thinking or "", signature = block.signature or "" } } }
    elseif block.type == "redacted_thinking" then
        return { reasoningContent = { redactedContent = block.data } }
    end
    return nil
end

-- Merges consecutive same-role messages into one turn.
local function consolidated_turns(messages)
    local consolidated = {}
    for _, msg in ipairs(messages) do
        if #consolidated > 0 and consolidated[#consolidated].role == msg.role then
            for _, block in ipairs(msg.content) do
                table.insert(consolidated[#consolidated].content, block)
            end
        else
            table.insert(consolidated, msg)
        end
    end
    return consolidated
end

-- An assistant turn with no visible text and no call renders as nothing, thinking
-- included: there is nothing in it to replay against.
local function without_blank_turns(messages)
    local kept = {}
    for _, msg in ipairs(messages) do
        local visible = msg.role ~= "assistant"
        for _, block in ipairs(msg.role == "assistant" and msg.content or {}) do
            if not block.reasoningContent and not block.cachePoint then
                visible = true
            end
        end
        if visible then
            table.insert(kept, msg)
        end
    end
    return kept
end

-- Map contract messages to Converse format
function mapper.map_messages(contract_messages)
    if not contract_messages or #contract_messages == 0 then
        return { messages = {}, system = nil }
    end

    contract_messages = prompt.without_blank_text(contract_messages)
    local order = thinking.new_turn_order()
    local translate_id = tool_ids.mapper(contract_messages,
        { pattern = tool_ids.NATIVE_PATTERN, max_length = MAX_TOOL_ID_LENGTH })
    local function tool_use_id(id)
        if id == nil or id == "" then return "" end
        return translate_id(id)
    end
    local stale_thinking = {}
    local guarded = {}
    local misplaced_guard: string? = nil
    local outdated = thinking.before_tool_additions(contract_messages)

    local function add_reasoning_blocks(content_blocks, msg)
        if not (msg.metadata and msg.metadata.thinking_blocks) then
            return
        end
        for _, thinking_block in ipairs(msg.metadata.thinking_blocks) do
            local reasoning = order.keeps_thinking(thinking_block) and reasoning_content(thinking_block)
            if reasoning then
                order.place_thinking(reasoning, thinking_block)
                if msg.metadata.stale_thinking or outdated[msg] then
                    stale_thinking[reasoning] = true
                end
                table.insert(content_blocks, reasoning)
            end
        end
    end

    local converse_messages = {}
    local system_blocks = {}
    local system_cache_positions = {}
    local message_cache_positions = {}

    for _, msg in ipairs(contract_messages) do
        if msg.role ~= prompt.ROLE.ASSISTANT and msg.role ~= prompt.ROLE.FUNCTION_CALL
            and not prompt.transparent_to_assistant_turn(msg) then
            order.leave_turn()
        end
        if prompt.is_guarded(msg) and msg.role ~= prompt.ROLE.USER then
            misplaced_guard = misplaced_guard or tostring(msg.role)
        end
        if msg.role == prompt.ROLE.SYSTEM and not prompt.is_positional_note(msg) then
            if type(msg.content) == "string" then
                table.insert(system_blocks, { text = msg.content })
            elseif type(msg.content) == "table" then
                for _, part in ipairs(msg.content) do
                    if part.type == "text" then
                        table.insert(system_blocks, { text = part.text })
                    end
                end
            end
        elseif msg.role == "cache_marker" then
            if #converse_messages == 0 then
                for pos = #system_blocks, 1, -1 do
                    if system_blocks[pos].text and system_blocks[pos].text ~= "" then
                        system_cache_positions[#system_cache_positions + 1] = pos
                        break
                    end
                end
            elseif #converse_messages > 0 then
                local position = last_cacheable_message_position(converse_messages)
                if position then
                    message_cache_positions[#message_cache_positions + 1] = position
                end
            end
        elseif msg.role == prompt.ROLE.FUNCTION_RESULT then
            local result_text = type(msg.content) == "string" and msg.content or
                (type(msg.content) == "table" and msg.content[1] and msg.content[1].text) or ""

            table.insert(converse_messages, {
                role = "user",
                content = {
                    {
                        toolResult = {
                            toolUseId = tool_use_id(msg.function_call_id),
                            content = { { text = result_text } },
                            status = msg.is_error == true and "error" or "success"
                        }
                    }
                }
            })
        elseif msg.role == prompt.ROLE.FUNCTION_CALL then
            local arguments = normalize_tool_arguments(msg.function_call.arguments)
            local content_blocks = {}

            order.enter_row(msg)
            add_reasoning_blocks(content_blocks, msg)

            local tool_use = {
                toolUse = {
                    toolUseId = tool_use_id(msg.function_call.id),
                    name = msg.function_call.name or "",
                    input = arguments
                }
            }
            order.place_call(tool_use, msg.function_call.id)
            table.insert(content_blocks, tool_use)

            table.insert(converse_messages, {
                role = "assistant",
                content = content_blocks
            })
        elseif msg.role == prompt.ROLE.ASSISTANT then
            local content_blocks = {}

            local layout = order.enter_row(msg)
            add_reasoning_blocks(content_blocks, msg)

            if layout then
                for _, entry in ipairs(layout.texts) do
                    local text_block = { text = entry.text }
                    order.place_text(text_block, entry.position)
                    table.insert(content_blocks, text_block)
                end
            end

            local content = msg.content
            if type(content) == "string" then
                if not prompt.is_blank(content) and not layout then
                    table.insert(content_blocks, { text = content })
                end
            elseif type(content) == "table" then
                for _, part in ipairs(content) do
                    if part.type == "text" and not prompt.is_blank(part.text) and not layout then
                        table.insert(content_blocks, { text = part.text })
                    elseif part.type == "function_call" then
                        local args = normalize_tool_arguments(part.arguments)
                        local tool_use = {
                            toolUse = {
                                toolUseId = tool_use_id(part.id),
                                name = part.name or "",
                                input = args
                            }
                        }
                        order.place_call(tool_use, part.id)
                        table.insert(content_blocks, tool_use)
                    elseif part.type == "image" or part.type == "document" then
                        local block, err = media_block(part)
                        if err then return nil, err end
                        if block then table.insert(content_blocks, block) end
                    end
                end
            end

            if #content_blocks > 0 then
                table.insert(converse_messages, {
                    role = "assistant",
                    content = content_blocks
                })
            end
        else
            -- User messages, developer guidance and positional notes. Notes
            -- render as user text, so they never rewrite the system blocks;
            -- consolidation appends them as blocks after the user turn they
            -- follow, or they open a user turn after an assistant turn.
            local content_blocks, err = user_content_blocks(msg.content, msg.role == prompt.ROLE.DEVELOPER)
            if err then return nil, err end
            if msg.role == prompt.ROLE.USER and prompt.is_guarded(msg) then
                for _, block in ipairs(content_blocks) do
                    if block.text then guarded[block] = true end
                end
            end
            if #content_blocks > 0 then
                table.insert(converse_messages, {
                    role = "user",
                    content = content_blocks
                })
            end
        end
    end

    local final_system_positions, final_message_positions = select_cache_positions(
        system_cache_positions, message_cache_positions
    )
    -- Insert from the end so earlier block indices remain valid.
    for i = #final_system_positions, 1, -1 do
        local position = math.tointeger(final_system_positions[i])
        if position then
            table.insert(system_blocks, position + 1, { cachePoint = { type = "default" } })
        end
    end
    for i = #final_message_positions, 1, -1 do
        local pos: any = final_message_positions[i]
        if pos then
            local message = (converse_messages :: any)[pos.message]
            local block_index = math.tointeger(pos.block)
            if message and block_index then
                local cache_point = { cachePoint = { type = "default" } }
                order.place_behind(cache_point, message.content[block_index])
                table.insert(message.content, block_index + 1, cache_point)
            end
        end
    end

    local consolidated = consolidated_turns(converse_messages)
    for _, msg in ipairs(consolidated) do
        if msg.role == "assistant" then
            msg.content = order.rebuild(msg.content)
        end
    end

    return {
        -- Converse takes alternating roles, so turns around a removed blank turn merge.
        messages = consolidated_turns(without_blank_turns(consolidated)),
        system = #system_blocks > 0 and system_blocks or nil,
        stale_thinking = next(stale_thinking) and stale_thinking or nil,
        -- Text blocks of guarded user messages, which a call's guardrail evaluates.
        guarded = next(guarded) and guarded or nil,
        misplaced_guard = misplaced_guard
    }
end

-- Map contract tools to Converse toolConfig
function mapper.map_tools(contract_tools)
    local converse_tools = {}
    local name_to_id_map = {}

    if not contract_tools then
        return nil, name_to_id_map
    end

    for _, tool in ipairs(contract_tools) do
        if tool.schema then
            table.insert(converse_tools, {
                toolSpec = {
                    name = tool.name,
                    description = tool.description,
                    inputSchema = {
                        json = tool.schema
                    }
                }
            })
            -- Always set a truthy value so tool-name lookups work even when id is missing
            name_to_id_map[tool.name] = tool.id or tool.registry_id or tool.name
        end
    end

    if #converse_tools == 0 then
        return nil, name_to_id_map
    end

    return converse_tools, name_to_id_map
end

-- Map contract tool_choice to Converse format
function mapper.map_tool_choice(contract_choice, tools)
    if not tools or #tools == 0 then
        return nil
    end

    if not contract_choice or contract_choice == "auto" then
        return nil
    elseif contract_choice == "none" then
        return nil
    elseif contract_choice == "any" then
        return { any = table.create(0, 1) }
    elseif type(contract_choice) == "string" then
        return { tool = { name = contract_choice } }
    end

    return nil
end

-- Map contract options to Converse inferenceConfig + additionalModelRequestFields
function mapper.map_options(contract_options, accepts): (table, table, table, string?)
    local inference_config = {}
    local additional_fields = {}
    local adjusted = {}

    local unsupported = route.unsupported_fact_error(accepts, mapper.CAPABILITY)
    if unsupported then
        return inference_config, additional_fields, adjusted, unsupported
    end

    if not contract_options then
        return inference_config, additional_fields, adjusted
    end

    if contract_options.max_tokens then
        inference_config.maxTokens = contract_options.max_tokens
    end
    if contract_options.temperature then
        inference_config.temperature = contract_options.temperature
    end
    if contract_options.top_p then
        inference_config.topP = contract_options.top_p
    end
    if contract_options.stop_sequences then
        inference_config.stopSequences = contract_options.stop_sequences
    end

    local mode = route.fact(accepts, "thinking", mapper.CAPABILITY)
    if mode == "adaptive" and contract_options.thinking_effort and contract_options.thinking_effort > 0 then
        additional_fields.thinking = { type = "adaptive" }
        additional_fields.output_config = { effort = thinking.effort_level(contract_options.thinking_effort) }
    elseif mode == "always" then
        -- The model thinks on every request; without an effort it keeps the model default.
        additional_fields.thinking = { type = "adaptive" }
        if contract_options.thinking_effort and contract_options.thinking_effort > 0 then
            additional_fields.output_config = { effort = thinking.effort_level(contract_options.thinking_effort) }
        end
    elseif mode == "budget" and contract_options.thinking_effort and contract_options.thinking_effort > 0 then
        local thinking_budget, max_tokens = route.budget_output(contract_options)

        additional_fields.thinking = {
            type = "enabled",
            budget_tokens = thinking_budget
        }

        inference_config.maxTokens = max_tokens
    end

    if additional_fields.thinking then
        local rejected, sampling_err = thinking.rejected_sampling(contract_options, mode)
        if sampling_err then return inference_config, additional_fields, adjusted, sampling_err end
        adjusted = rejected
        if adjusted.temperature then inference_config.temperature = nil end
        if adjusted.top_p then inference_config.topP = nil end
    end

    local display = thinking_display.resolve(contract_options.thinking_display, "bedrock")
    if display and thinking.is_bindable(additional_fields.thinking) then
        additional_fields.thinking.display = display
    end

    -- Claude accepts no top_k while it thinks.
    if contract_options.top_k then
        if additional_fields.thinking then
            adjusted.top_k = { requested = contract_options.top_k }
        else
            additional_fields.top_k = contract_options.top_k
        end
    end

    return inference_config, additional_fields, adjusted
end

local function replays_reasoning(messages): boolean
    for _, message in ipairs(messages or {}) do
        if message.role == "assistant" and type(message.content) == "table" then
            for _, block in ipairs(message.content) do
                if block.reasoningContent then
                    return true
                end
            end
        end
    end
    return false
end

-- Binds the reasoning a Converse payload replays to drop_block. Bedrock takes the beta in
-- the anthropic_beta model field and returns input_transformations only when the payload
-- names it in additionalModelResponseFieldPaths. Returns an error when either list a
-- bound payload extends is not a list. A thinking object that cannot carry a binding
-- sends none of the blocks in `stale_blocks` (from map_messages): unbound, the API
-- would reject them.
function mapper.bind_thinking(payload, stale_blocks): string?
    local fields = payload.additionalModelRequestFields
    if not thinking.is_bindable(fields and fields.thinking) then
        if fields and type(fields.thinking) == "table" then fields.thinking.display = nil end
        thinking.remove_blocks(payload.messages, stale_blocks)
    end
    if not fields then
        return nil
    end
    if replays_reasoning(payload.messages) then
        thinking.bind_replayed_blocks(fields.thinking)
    end
    local updates = thinking.is_bindable(fields.thinking) and fields.thinking.display == "updates"
    if updates then
        if fields.anthropic_beta ~= nil and type(fields.anthropic_beta) ~= "table" then
            return "additionalModelRequestFields.anthropic_beta must be a list of beta names"
        end
        fields.anthropic_beta = transport.merge_unique({ fields.anthropic_beta or {}, { thinking_display.UPDATES_BETA } })
    end
    if not thinking.is_bound(fields.thinking) then
        return nil
    end
    if fields.anthropic_beta ~= nil and type(fields.anthropic_beta) ~= "table" then
        return "additionalModelRequestFields.anthropic_beta must be a list of beta names"
    end
    if payload.additionalModelResponseFieldPaths ~= nil and type(payload.additionalModelResponseFieldPaths) ~= "table" then
        return "additionalModelResponseFieldPaths must be a list of field paths"
    end
    fields.anthropic_beta = transport.merge_unique({ fields.anthropic_beta or {}, { thinking.BINDING_BETA } })
    payload.additionalModelResponseFieldPaths = transport.merge_unique({
        payload.additionalModelResponseFieldPaths or {},
        { "/input_transformations" }
    })
    return nil
end

local GUARDRAIL_KEYS = { identifier = true, version = true, trace = true, stream_processing_mode = true }
local GUARDRAIL_TRACE = { enabled = true, disabled = true, enabled_full = true }
local GUARDRAIL_STREAM_MODES = { sync = true, async = true }

-- The guardrailConfig of options.guardrail: GuardrailConfiguration for Converse,
-- GuardrailStreamConfiguration (with streamProcessingMode) for ConverseStream.
local function guardrail_config(guardrail: any, streaming: boolean): (table?, string?)
    if type(guardrail) ~= "table" then
        return nil, "options.guardrail must be a table with identifier and version"
    end
    for key in pairs(guardrail) do
        if not GUARDRAIL_KEYS[key] then
            return nil, "options.guardrail." .. tostring(key)
                .. " is unknown; allowed keys: identifier, version, trace, stream_processing_mode"
        end
    end
    if type(guardrail.identifier) ~= "string" or guardrail.identifier == "" then
        return nil, "options.guardrail.identifier must be the guardrail's ID or ARN"
    end
    if type(guardrail.version) ~= "string" or guardrail.version == "" then
        return nil, "options.guardrail.version must be a version string such as \"1\" or \"DRAFT\""
    end
    if guardrail.trace ~= nil and not GUARDRAIL_TRACE[guardrail.trace] then
        return nil, "options.guardrail.trace must be one of: enabled, disabled, enabled_full"
    end
    if guardrail.stream_processing_mode ~= nil and not GUARDRAIL_STREAM_MODES[guardrail.stream_processing_mode] then
        return nil, "options.guardrail.stream_processing_mode must be one of: sync, async"
    end
    local config = {
        guardrailIdentifier = guardrail.identifier,
        guardrailVersion = guardrail.version,
        trace = guardrail.trace
    }
    if streaming then
        config.streamProcessingMode = guardrail.stream_processing_mode
    end
    return config, nil
end

-- Puts options.guardrail on the text of the guarded user messages (`mapped.guarded`,
-- from map_messages): each of those text blocks goes as guardContent, which Bedrock
-- then evaluates alone, and the payload names the guardrail. The guardrail goes only
-- with guarded text: named without it, Bedrock evaluates every message.
function mapper.apply_guardrail(payload, mapped, options: any, streaming: boolean): string?
    local guardrail = options and options.guardrail
    if guardrail == nil then
        return nil
    end
    if type(options.request) == "table" and options.request.guardrailConfig ~= nil then
        return "options.guardrail and options.request.guardrailConfig cannot be combined"
    end
    local config, config_err = guardrail_config(guardrail, streaming)
    if config_err then
        return config_err
    end
    if mapped.misplaced_guard then
        return "metadata.guard_content marks the end user's own message; a "
            .. mapped.misplaced_guard .. " message carries it"
    end
    if not mapped.guarded then
        return nil
    end
    for block in pairs(mapped.guarded) do
        block.guardContent = { text = { text = block.text } }
        block.text = nil
    end
    payload.guardrailConfig = config
    return nil
end

-- Try to parse a text block as an embedded tool call.
-- Some models (Llama 3.3 on Bedrock, etc.) return tool calls as JSON inside a
-- text content block instead of using native Converse toolUse blocks.
-- Known formats:
--   {"type": "function", "name": "X", "parameters": {...}}
--   {"name": "X", "arguments": {...}}
--   {"name": "X", "parameters": {...}}
--   {"type": "function", "function": {"name": "X", "arguments": {...}}}
--   <tool_call>{...}</tool_call>
--   <function_call>{...}</function_call>
local function parse_text_tool_call(text, tool_names)
    if not text or text == "" or not tool_names or next(tool_names) == nil then
        return nil
    end

    local stripped = text:gsub("^%s+", ""):gsub("%s+$", "")

    -- Strip common tag wrappers
    local unwrapped = stripped:match("^<tool_call>%s*(.-)%s*</tool_call>$")
        or stripped:match("^<function_call>%s*(.-)%s*</function_call>$")
        or stripped

    -- Extract the first top-level JSON object (models sometimes add prose before/after)
    local json_str = unwrapped:match("^(%b{})")
    if not json_str then
        -- Try to find a JSON object anywhere in the text
        local start_idx = unwrapped:find("{", 1, true)
        if start_idx then
            json_str = unwrapped:sub(start_idx):match("^(%b{})")
        end
    end

    if not json_str then
        return nil
    end

    local parsed, decode_err = json.decode(json_str :: string)
    if decode_err or type(parsed) ~= "table" then
        return nil
    end

    -- Format: {"type": "function", "function": {"name": "X", "arguments": {...}}}
    if parsed.type == "function" and type(parsed["function"]) == "table" then
        local fn = parsed["function"] :: any
        if fn.name and tool_names[fn.name] then
            return { name = fn.name, arguments = fn.arguments or fn.parameters or {} }
        end
    end

    -- Format: {"type": "function", "name": "X", "parameters": {...}} (Llama 3.3)
    -- Format: {"name": "X", "arguments": {...}} or {"name": "X", "parameters": {...}}
    if parsed.name and tool_names[parsed.name] then
        return {
            name = parsed.name,
            arguments = parsed.arguments or parsed.parameters or parsed.input or {}
        }
    end

    return nil
end

-- Extract content from Converse response.
-- `tool_names` is an optional set (name -> id) used to detect text-embedded tool calls.
function mapper.extract_response_content(converse_response, tool_names)
    local content_text = ""
    local tool_calls = {}
    local thinking_blocks = {}

    if not converse_response or not converse_response.output
        or not converse_response.output.message
        or not converse_response.output.message.content then
        return {
            content = content_text,
            tool_calls = tool_calls,
            thinking_blocks = thinking_blocks
        }
    end

    local text_blocks = {}
    local entries = {}

    for _, block in ipairs(converse_response.output.message.content) do
        if block.text then
            content_text = content_text .. block.text
            table.insert(text_blocks, block.text)
            table.insert(entries, { kind = "text", text = block.text })
        elseif block.toolUse then
            table.insert(entries, { kind = "tool_use", id = block.toolUse.toolUseId })
            table.insert(tool_calls, {
                id = block.toolUse.toolUseId or "",
                name = block.toolUse.name or "",
                arguments = block.toolUse.input or {}
            })
        elseif block.reasoningContent and block.reasoningContent.reasoningText then
            local stored = {
                type = "thinking",
                thinking = block.reasoningContent.reasoningText.text or "",
                signature = block.reasoningContent.reasoningText.signature or ""
            }
            table.insert(entries, { kind = "thinking", block = stored })
            table.insert(thinking_blocks, stored)
        elseif block.reasoningContent and block.reasoningContent.redactedContent then
            local stored = { type = "redacted_thinking", data = block.reasoningContent.redactedContent }
            table.insert(entries, { kind = "thinking", block = stored })
            table.insert(thinking_blocks, stored)
        end
    end

    -- Fallback: if tools were requested but no native toolUse blocks came back,
    -- try to parse tool calls out of text content (Llama 3.3 on Bedrock quirk).
    if #tool_calls == 0 and tool_names and next(tool_names) ~= nil then
        for _, text in ipairs(text_blocks) do
            local parsed = parse_text_tool_call(text, tool_names)
            if parsed then
                table.insert(tool_calls, {
                    id = "tooluse_" .. tostring(math.random(100000, 999999)),
                    name = parsed.name,
                    arguments = parsed.arguments
                })
                -- Clear the content_text since the "content" was actually the tool call
                content_text = ""
                entries = {}
                break
            end
        end
    end

    return {
        content = content_text,
        tool_calls = tool_calls,
        thinking_blocks = thinking_blocks,
        content_positions = thinking.record_positions(entries)
    }
end

-- Map tool calls with registry ID resolution
function mapper.map_tool_calls(raw_tool_calls, name_to_id_map)
    local contract_tool_calls = {}
    for _, tool_call in ipairs(raw_tool_calls) do
        table.insert(contract_tool_calls, {
            id = tool_call.id,
            name = tool_call.name,
            arguments = tool_call.arguments,
            raw_arguments = tool_call.raw_arguments,
            arguments_error = tool_call.arguments_error,
            registry_id = name_to_id_map[tool_call.name]
        })
    end
    return contract_tool_calls
end

local function extract_thinking_text(thinking_blocks)
    local parts = {}
    for _, block in ipairs(thinking_blocks) do
        if block.type == "thinking" and block.thinking and block.thinking ~= "" then
            table.insert(parts, block.thinking)
        end
    end
    return table.concat(parts)
end

-- The guardrail assessment of a Converse response, present when the request's guardrail
-- enables its trace. It holds unmasked values, so it goes to successful results only.
function mapper.guardrail_trace(converse_response): any
    local trace = type(converse_response) == "table" and converse_response.trace or nil
    return type(trace) == "table" and trace.guardrail or nil
end

-- Format a full success response from Converse API response
function mapper.format_success_response(converse_response, name_to_id_map, display)
    local extracted = mapper.extract_response_content(converse_response, name_to_id_map)
    local tokens = mapper.map_tokens(converse_response.usage)
    local finish_reason = mapper.map_finish_reason(converse_response.stopReason)
    local thinking_content = extract_thinking_text(extracted.thinking_blocks)

    if tokens and thinking_content ~= "" then
        tokens.thinking_tokens = approximate_token_count(thinking_content)
    end

    -- Tool calls make a tool_call stop (the fallback parser may have recovered them
    -- from text), except a length stop: its last call can be incomplete.
    if #extracted.tool_calls > 0 and finish_reason ~= "tool_call" and finish_reason ~= output.FINISH_REASON.LENGTH then
        finish_reason = "tool_call"
    end

    local result = {
        success = true,
        result = {
            content = extracted.content,
            tool_calls = mapper.map_tool_calls(extracted.tool_calls, name_to_id_map or {})
        },
        tokens = tokens,
        finish_reason = finish_reason,
        metadata = converse_response.metadata or {}
    }

    result.metadata.thinking = thinking_content
    result.metadata.thinking_kind = thinking_display.blocks_kind(extracted.thinking_blocks, display)
    result.metadata.thinking_blocks = extracted.thinking_blocks
    result.metadata.content_positions = extracted.content_positions
    result.metadata.guardrail_trace = mapper.guardrail_trace(converse_response)

    return result
end

-- Format a success response from streaming result
function mapper.format_streaming_response(stream_result, name_to_id_map, usage, finish_reason, response_metadata, display)
    local thinking_blocks = stream_result.thinking or {}
    local thinking_content = extract_thinking_text(thinking_blocks)
    local mapped_tool_calls = mapper.map_tool_calls(stream_result.tool_calls or {}, name_to_id_map or {})
    local tokens = mapper.map_tokens(usage)

    if tokens and thinking_content ~= "" then
        tokens.thinking_tokens = approximate_token_count(thinking_content)
    end

    local result = {
        success = true,
        result = {
            content = stream_result.content or "",
            tool_calls = mapped_tool_calls
        },
        tokens = tokens,
        finish_reason = mapper.map_finish_reason(finish_reason),
        metadata = response_metadata or {}
    }

    result.metadata.thinking = thinking_content
    result.metadata.thinking_kind = thinking_display.blocks_kind(thinking_blocks, display)
    result.metadata.thinking_blocks = thinking_blocks
    result.metadata.content_positions = stream_result.content_positions

    return result
end

return mapper
