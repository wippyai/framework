local thinking = require("thinking")
local thinking_display = require("thinking_display")
local output = require("output")
local prompt = require("prompt")
local json = require("json")
local tool_arguments = require("tool_arguments")
local tool_ids = require("tool_id")
local route = require("route")

local mapper = {}

mapper.CAPABILITY = {
    name = "Claude",
    defaults = {
        thinking = "budget",
        sampling = true,
        forced_tool_choice = true,
        structured_output = "tool",
        deferred_tools = false
    },
    supported = {
        thinking = { adaptive = true, budget = true, none = true, always = true },
        structured_output = { native = true, tool = true },
        deferred_tools = { [true] = true, [false] = true }
    }
}

-- Keeps the cached tool section unchanged when deferred tools are added later.
mapper.RESERVED_DEFERRED_TOOL = {
    name = "reserved_deferred_slot",
    description = "Reserved.",
    input_schema = { type = "object" },
    defer_loading = true
}

-- Wire body keys the driver builds structurally; options.request cannot set them.
mapper.REQUEST_KEYS = { "model", "messages", "system", "tools", "tool_choice", "stream" }
-- Structured output also owns the schema it sends.
mapper.STRUCTURED_REQUEST_KEYS = { "model", "messages", "system", "tools", "tool_choice", "stream", "output_config.format" }

mapper.FINISH_REASON_MAP = {} :: {[string]: string}
mapper.FINISH_REASON_MAP["end_turn"] = output.FINISH_REASON.STOP
mapper.FINISH_REASON_MAP["max_tokens"] = output.FINISH_REASON.LENGTH
mapper.FINISH_REASON_MAP["stop_sequence"] = output.FINISH_REASON.STOP
mapper.FINISH_REASON_MAP["tool_use"] = output.FINISH_REASON.TOOL_CALL

mapper.CLAUDE_ERROR_TYPE_MAP = {} :: {[string]: string}
mapper.CLAUDE_ERROR_TYPE_MAP["invalid_request_error"] = output.ERROR_TYPE.INVALID_REQUEST
mapper.CLAUDE_ERROR_TYPE_MAP["authentication_error"] = output.ERROR_TYPE.AUTHENTICATION
mapper.CLAUDE_ERROR_TYPE_MAP["permission_error"] = output.ERROR_TYPE.AUTHENTICATION
mapper.CLAUDE_ERROR_TYPE_MAP["not_found_error"] = output.ERROR_TYPE.MODEL_ERROR
mapper.CLAUDE_ERROR_TYPE_MAP["request_too_large"] = output.ERROR_TYPE.INVALID_REQUEST
mapper.CLAUDE_ERROR_TYPE_MAP["rate_limit_error"] = output.ERROR_TYPE.RATE_LIMIT
mapper.CLAUDE_ERROR_TYPE_MAP["api_error"] = output.ERROR_TYPE.SERVER_ERROR
mapper.CLAUDE_ERROR_TYPE_MAP["overloaded_error"] = output.ERROR_TYPE.SERVER_ERROR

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
mapper.HTTP_STATUS_MAP[529] = output.ERROR_TYPE.SERVER_ERROR

-- Output sent for a request that leaves max_tokens unset; the driver binding's
-- meta.output_policy declares the same value so admission can reserve it.
mapper.DEFAULT_MAX_TOKENS = 2000

-- Claude API cache control limit
local MAX_CACHE_BREAKPOINTS = 4

local function cache_control(ttl: string?): table
    if ttl == "1h" then
        return { type = "ephemeral", ttl = ttl }
    end
    return { type = "ephemeral" }
end

function mapper.cache_ttl_error(ttl: any): string?
    if ttl == nil or ttl == "5m" or ttl == "1h" then
        return nil
    end
    return "cache_ttl must be \"5m\" or \"1h\", got " .. tostring(ttl)
end

-- Approximate token count from text (rough estimation: ~4 chars per token)
local function approximate_token_count(text)
    if not text or text == "" then return 0 end
    return math.ceil(string.len(text) / 4)
end

local function last_cacheable_message_position(messages)
    for message_index = #messages, 1, -1 do
        local content = messages[message_index].content or {}
        for block_index = #content, 1, -1 do
            local block = content[block_index]
            if block and (
                (block.type == "text" and not prompt.is_blank(block.text))
                or block.type == "tool_use" or block.type == "tool_result"
                or block.type == "image" or block.type == "document"
            ) then
                return { message = message_index, block = block_index }
            end
        end
    end
    return nil
end

-- Deduplicate mapped positions and leave room for the newest history boundary.
local function collapse_cache_positions(system_positions, message_positions)
    local unique_system = {}
    local unique_messages = {}
    local seen_system = {}
    local seen_messages = {}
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

    local final_system = {}
    local final_message = {}
    local system_limit = MAX_CACHE_BREAKPOINTS - (#unique_messages > 0 and 1 or 0)
    for i = 1, math.min(#unique_system, system_limit) do
        final_system[#final_system + 1] = unique_system[i]
    end

    local remaining_slots = MAX_CACHE_BREAKPOINTS - #final_system
    local start_idx = math.max(1, #unique_messages - remaining_slots + 1)
    for i = start_idx, #unique_messages do
        final_message[#final_message + 1] = unique_messages[i]
    end

    return final_system, final_message
end

function mapper.classify_error(claude_error: any?): (string, string, table?)
    if not claude_error then
        return output.ERROR_TYPE.SERVER_ERROR, "Unknown Claude error", nil
    end

    local kind = output.ERROR_TYPE.SERVER_ERROR
    local message = "Unknown Claude API error"

    if claude_error.error and claude_error.error.type then
        kind = mapper.CLAUDE_ERROR_TYPE_MAP[claude_error.error.type] or output.ERROR_TYPE.SERVER_ERROR
        message = claude_error.error.message or claude_error.message or message
    elseif claude_error.status_code then
        kind = mapper.HTTP_STATUS_MAP[claude_error.status_code] or output.ERROR_TYPE.SERVER_ERROR
        message = claude_error.message or message
    elseif claude_error.message then
        message = claude_error.message
    end

    local provider_error = claude_error.error
    if claude_error.status_code == 402 or (claude_error.status_code == 429 and provider_error
        and (provider_error.code == "insufficient_quota" or provider_error.type == "insufficient_quota")) then
        kind = output.ERROR_TYPE.PAYMENT_REQUIRED
    end

    local details = {
        status_code = claude_error.status_code,
        type        = claude_error.error and claude_error.error.type
    }
    if claude_error.metadata then
        if claude_error.metadata.request_id then details.request_id = claude_error.metadata.request_id end
    end

    return kind, tostring(message), details
end

function mapper.map_tokens(claude_usage)
    if not claude_usage then
        return nil
    end

    local tokens = output.usage(
        claude_usage.input_tokens or 0,
        claude_usage.output_tokens or 0,
        0, -- thinking_tokens - calculated separately
        claude_usage.cache_creation_input_tokens or 0,
        claude_usage.cache_read_input_tokens or 0
    )

    -- Contract-standard names
    tokens.cache_write_tokens = claude_usage.cache_creation_input_tokens or 0
    tokens.cache_read_tokens = claude_usage.cache_read_input_tokens or 0
    local by_ttl: {[string]: number} = {}
    local creation = claude_usage.cache_creation
    if type(creation) == "table" then
        for key, value in pairs(creation) do
            local ttl = type(key) == "string" and key:match("^ephemeral_(.+)_input_tokens$") or nil
            local amount = tonumber(value)
            if ttl and amount and amount > 0 then
                by_ttl[ttl] = amount
            end
        end
    end
    if next(by_ttl) ~= nil then
        tokens.cache_write_by_ttl = by_ttl
    end

    -- Preserve Claude-specific field names
    tokens.cache_creation_input_tokens = claude_usage.cache_creation_input_tokens or 0
    tokens.cache_read_input_tokens = claude_usage.cache_read_input_tokens or 0

    return tokens
end

function mapper.map_finish_reason(claude_stop_reason)
    return mapper.FINISH_REASON_MAP[claude_stop_reason] or claude_stop_reason
end

-- Fields an earlier stored shape carried on a block type the Messages API does not
-- accept them on.
local STALE_THINKING_FIELDS: {[string]: {[string]: boolean}} = {
    thinking = { data = true },
    redacted_thinking = { thinking = true, signature = true }
}

-- A thinking or redacted_thinking block as the API takes it back: every field passes
-- through unchanged except the stale fields of its type and the recorded response
-- position, which only orders the replay; other blocks yield nil.
local function thinking_block_shape(block)
    local stale = STALE_THINKING_FIELDS[block.type]
    if not stale then
        return nil
    end
    local shaped = {}
    for key, value in pairs(block) do
        if not stale[key] and key ~= "position" then
            shaped[key] = value
        end
    end
    if block.type == "thinking" then
        shaped.thinking = shaped.thinking or ""
        shaped.signature = shaped.signature or ""
    end
    return shaped
end

local function extract_thinking_content_from_blocks(thinking_blocks)
    local thinking_content = ""
    for _, block in ipairs(thinking_blocks) do
        if block.type == "thinking" and block.thinking then
            thinking_content = thinking_content .. block.thinking
        end
    end
    return thinking_content
end

local function convert_image_content(content_part)
    if content_part.type == "image" and content_part.source then
        if content_part.source.type == "base64" then
            return {
                type = "image",
                source = {
                    type = "base64",
                    media_type = content_part.source.mime_type,
                    data = content_part.source.data
                }
            }
        elseif content_part.source.type == "url" then
            return {
                type = "image",
                source = {
                    type = "url",
                    url = content_part.source.url
                }
            }
        end
    elseif content_part.type == "document" and content_part.source then
        if content_part.source.type == "base64" then
            return {
                type = "document",
                source = {
                    type = "base64",
                    media_type = content_part.source.mime_type,
                    data = content_part.source.data
                }
            }
        end
    end
    local copy = {}
    for key, value in pairs(content_part) do copy[key] = value end
    return copy
end

local function process_content_array(content)
    if type(content) == "string" then
        return content
    elseif type(content) == "table" then
        local processed = {}
        for _, part in ipairs(content) do
            table.insert(processed, convert_image_content(part))
        end
        return processed
    end
    return content
end

local function note_blocks(content, developer: boolean): {any}
    local blocks: {any} = {}
    local function text_of(value: string): string
        return developer and prompt.developer_instruction(value) or value
    end
    if type(content) == "string" then
        if content ~= "" then
            table.insert(blocks, { type = "text", text = text_of(content) })
        end
    elseif type(content) == "table" then
        for _, part in ipairs(content) do
            if part.type == "text" then
                if part.text and part.text ~= "" then
                    table.insert(blocks, { type = "text", text = text_of(part.text) })
                end
            else
                table.insert(blocks, convert_image_content(part))
            end
        end
    end
    return blocks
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

local function consolidate_messages(messages)
    if #messages <= 1 then
        return messages
    end

    local result = {}

    for i, msg in ipairs(messages) do
        if msg.role == "assistant" and #result > 0 and result[#result].role == "assistant" then
            for _, content_part in ipairs(msg.content) do
                if content_part ~= "" and content_part ~= nil then
                    table.insert(result[#result].content, content_part)
                end
            end
        else
            table.insert(result, msg)
        end
    end

    return result
end

-- An assistant turn with no visible text and no call renders as nothing, thinking
-- included: there is nothing in it to replay against.
local function without_blank_turns(messages)
    local kept = {}
    for _, msg in ipairs(messages) do
        local visible = msg.role ~= "assistant"
        for _, block in ipairs(msg.role == "assistant" and msg.content or {}) do
            if block.type ~= "thinking" and block.type ~= "redacted_thinking" then
                visible = true
            end
        end
        if visible then
            table.insert(kept, msg)
        end
    end
    return kept
end

local function native_tool_type(tool)
    local claude_meta = (tool :: any).meta and (tool :: any).meta.claude or nil
    return (type(claude_meta) == "table" and claude_meta.type) or (tool :: any).type
end

function mapper.plan_deferred_tools(contract_messages, contract_tools)
    if type(contract_tools) ~= "table" or #contract_tools == 0 then
        return nil
    end

    local custom = {}
    local native = {}
    for _, tool in ipairs(contract_tools) do
        if tool.name == mapper.RESERVED_DEFERRED_TOOL.name then
            return nil
        end
        if native_tool_type(tool) then
            native[tool.name] = true
        elseif tool.schema ~= nil then
            custom[tool.name] = true
        end
    end

    local late = {}
    local is_late = {}
    for _, msg in ipairs(contract_messages or {}) do
        local additions = msg.role == prompt.ROLE.FUNCTION_RESULT and type(msg.metadata) == "table"
            and msg.metadata.tool_additions or nil
        if type(additions) == "table" then
            for _, name in ipairs(additions) do
                if type(name) == "string" and custom[name] and not is_late[name] then
                    is_late[name] = true
                    table.insert(late, name)
                end
            end
        end
    end

    local offered = 0
    for _, tool in ipairs(contract_tools) do
        if native[tool.name] or (custom[tool.name] and not is_late[tool.name]) then
            offered = offered + 1
        end
    end
    if offered == 0 then
        return nil
    end

    return { late = late, is_late = is_late, eager_additions = native }
end

local function announced_references(msg, deferred)
    if not deferred or type(msg.metadata) ~= "table" or type(msg.metadata.tool_additions) ~= "table" then
        return nil
    end
    local references = {}
    for _, name in ipairs(msg.metadata.tool_additions) do
        if deferred.is_late[name] then
            table.insert(references, { type = "tool_reference", tool_name = name })
        end
    end
    if #references == 0 then
        return nil
    end
    return references
end

function mapper.map_messages(contract_messages, options)
    if not contract_messages or #contract_messages == 0 then
        return {
            messages = {},
            system = nil
        }
    end

    local cache_ttl = options and options.cache_ttl
    local deferred = options and options.deferred

    contract_messages = prompt.without_blank_text(contract_messages)
    local tool_id = tool_ids.mapper(contract_messages, { pattern = tool_ids.NATIVE_PATTERN })
    local order = thinking.new_turn_order()
    local stale_thinking = {}
    local outdated = thinking.before_tool_additions(contract_messages, deferred and deferred.eager_additions)

    local function add_thinking_blocks(content_blocks, msg)
        if not (msg.metadata and msg.metadata.thinking_blocks) then
            return
        end
        for _, thinking_block in ipairs(msg.metadata.thinking_blocks) do
            if order.keeps_thinking(thinking_block) then
                local wire_block = thinking_block_shape(thinking_block) or thinking_block
                order.place_thinking(wire_block, thinking_block)
                if msg.metadata.stale_thinking or outdated[msg] then
                    stale_thinking[wire_block] = true
                end
                table.insert(content_blocks, wire_block)
            end
        end
    end

    local claude_messages = {}
    local system_blocks = {}
    local system_cache_positions = {}
    local message_cache_positions = {}
    local in_system_phase = true
    local moved_texts = {}

    for i, msg in ipairs(contract_messages) do
        if msg.role ~= prompt.ROLE.ASSISTANT and msg.role ~= prompt.ROLE.FUNCTION_CALL
            and not prompt.transparent_to_assistant_turn(msg) then
            order.leave_turn()
        end
        if prompt.is_positional_note(msg) or msg.role == prompt.ROLE.DEVELOPER then
            -- Notes join the user turn they follow as blocks after that turn's
            -- content. Existing blocks are never edited, so the rendering does
            -- not depend on where cache markers sit and every earlier block
            -- stays byte-identical across requests.
            in_system_phase = false
            local blocks = note_blocks(msg.content, msg.role == prompt.ROLE.DEVELOPER)
            local last_msg = claude_messages[#claude_messages]
            if not last_msg or last_msg.role ~= "user" then
                -- A note at the start or after an assistant turn opens a user
                -- turn: the request never ends on an assistant turn (a prefill
                -- that current models reject) and model output is never amended.
                if #blocks > 0 then
                    table.insert(claude_messages, { role = "user", content = blocks })
                end
            else
                for _, block in ipairs(blocks) do
                    table.insert(last_msg.content, block)
                end
            end
        elseif msg.role == prompt.ROLE.SYSTEM then
            if type(msg.content) == "string" then
                table.insert(system_blocks, {
                    type = "text",
                    text = msg.content
                })
            elseif type(msg.content) == "table" then
                for _, part in ipairs(msg.content) do
                    table.insert(system_blocks, convert_image_content(part))
                end
            end
        elseif msg.role == "cache_marker" then
            if in_system_phase then
                -- Cache marker applies to system blocks
                for pos = #system_blocks, 1, -1 do
                    if system_blocks[pos].type == "text" and system_blocks[pos].text ~= "" then
                        table.insert(system_cache_positions, pos)
                        break
                    end
                end
            else
                local position = last_cacheable_message_position(claude_messages)
                if position then
                    table.insert(message_cache_positions, position)
                end
            end
        elseif msg.role == prompt.ROLE.FUNCTION_RESULT then
            in_system_phase = false
            local result_text = type(msg.content) == "string" and msg.content or
                (type(msg.content) == "table" and msg.content[1] and msg.content[1].text) or ""

            local result_content = result_text
            local references = announced_references(msg, deferred)
            if references then
                result_content = references
                if not prompt.is_blank(result_text) then
                    table.insert(moved_texts, {
                        type = "text",
                        text = tostring(msg.name or "tool") .. " result: " .. result_text
                    })
                end
            end

            table.insert(claude_messages, {
                role = "user",
                content = {
                    {
                        type = "tool_result",
                        tool_use_id = tool_id(msg.function_call_id),
                        is_error = msg.is_error == true and true or nil,
                        content = result_content
                    }
                }
            })

            -- A cache marker or a hoisted system message can sit between sibling
            -- results. Keep ordinary text behind every result in the round.
            if #moved_texts > 0 then
                local following = i + 1
                while contract_messages[following] and prompt.transparent_to_assistant_turn(contract_messages[following]) do
                    following = following + 1
                end
                if not contract_messages[following] or contract_messages[following].role ~= prompt.ROLE.FUNCTION_RESULT then
                    local result_blocks = claude_messages[#claude_messages].content
                    for _, block in ipairs(moved_texts) do
                        table.insert(result_blocks, block)
                    end
                    moved_texts = {}
                end
            end
        elseif msg.role == prompt.ROLE.FUNCTION_CALL then
            in_system_phase = false
            local arguments = normalize_tool_arguments(msg.function_call.arguments)
            local content_blocks = {}

            order.enter_row(msg)
            add_thinking_blocks(content_blocks, msg)

            local tool_use = {
                type = "tool_use",
                id = tool_id(msg.function_call.id),
                name = msg.function_call.name,
                input = arguments
            }
            order.place_call(tool_use, msg.function_call.id)
            table.insert(content_blocks, tool_use)

            table.insert(claude_messages, {
                role = "assistant",
                content = content_blocks
            })
        elseif msg.role == prompt.ROLE.ASSISTANT then
            in_system_phase = false
            local content_blocks = {}

            local layout = order.enter_row(msg)
            add_thinking_blocks(content_blocks, msg)

            local regular_content = process_content_array(msg.content)

            if layout then
                for _, entry in ipairs(layout.texts) do
                    local text_block = { type = "text", text = entry.text }
                    order.place_text(text_block, entry.position)
                    table.insert(content_blocks, text_block)
                end
            end

            if type(regular_content) == "string" and not prompt.is_blank(regular_content) and not layout then
                table.insert(content_blocks, {
                    type = "text",
                    text = regular_content
                })
            elseif type(regular_content) == "table" then
                for _, part in ipairs(regular_content) do
                    if part.type == "function_call" then
                        local arguments = normalize_tool_arguments(part.arguments)
                        local tool_use = {
                            type = "tool_use",
                            id = tool_id(part.id),
                            name = part.name,
                            input = arguments
                        }
                        order.place_call(tool_use, part.id)
                        table.insert(content_blocks, tool_use)
                    elseif part.type == "text" and not prompt.is_blank(part.text) and not layout then
                        table.insert(content_blocks, part)
                    elseif part.type ~= "text" then
                        table.insert(content_blocks, part)
                    end
                end
            end

            table.insert(claude_messages, {
                role = msg.role,
                content = content_blocks
            })
        else
            -- User messages and other types
            in_system_phase = false
            local content = process_content_array(msg.content)
            if type(content) == "string" then
                content = {{ type = "text", text = content }}
            end
            table.insert(claude_messages, {
                role = msg.role,
                content = content
            })
        end
    end

    -- Collapse cache positions if needed
    local final_system_positions, final_message_positions = collapse_cache_positions(
        system_cache_positions, message_cache_positions
    )

    -- Apply cache control to system blocks
    if #final_system_positions > 0 and #system_blocks > 0 then
        for _, pos in ipairs(final_system_positions) do
            if pos > 0 and pos <= #system_blocks then
                system_blocks[pos].cache_control = cache_control(cache_ttl)
            end
        end
    end

    -- Apply cache control to claude messages
    if #final_message_positions > 0 and #claude_messages > 0 then
        for _, pos in ipairs(final_message_positions) do
            local msg: any = (claude_messages :: any)[pos.message]
            if msg and msg.content and msg.content[pos.block] then
                msg.content[pos.block].cache_control = cache_control(cache_ttl)
            end
        end
    end

    claude_messages = consolidate_messages(claude_messages)
    for _, msg in ipairs(claude_messages) do
        if msg.role == "assistant" then
            msg.content = order.rebuild(msg.content)
        end
    end
    claude_messages = without_blank_turns(claude_messages)

    return {
        messages = claude_messages,
        system = #system_blocks > 0 and system_blocks or nil,
        stale_thinking = next(stale_thinking) and stale_thinking or nil
    }
end

function mapper.map_tools(contract_tools, deferred)
    local claude_tools = {}
    local name_to_id_map = {}

    if not contract_tools then
        return claude_tools, name_to_id_map
    end

    local late_tools = {}

    for _, tool in ipairs(contract_tools) do
        local claude_meta = (tool :: any).meta and (tool :: any).meta.claude or nil
        local native_type = native_tool_type(tool)

        if native_type then
            -- Native Claude tool (computer_use, etc.)
            local claude_tool = {
                type = native_type,
                name = tool.name
            }

            -- Copy parameters from meta.claude or tool.parameters
            local params = claude_meta or tool.parameters
            if params then
                for key, value in pairs(params) do
                    if key ~= "type" then
                        claude_tool[key] = value
                    end
                end
            end

            table.insert(claude_tools, claude_tool)
            name_to_id_map[tool.name] = tool.id or tool.registry_id
        elseif tool.schema then
            -- Custom tool with schema
            local claude_tool = {
                name = tool.name,
                description = tool.description,
                input_schema = tool.schema
            }
            if deferred and deferred.is_late[tool.name] then
                claude_tool.defer_loading = true
                late_tools[tool.name] = claude_tool
            else
                table.insert(claude_tools, claude_tool)
            end
            name_to_id_map[tool.name] = tool.id or tool.registry_id
        end
    end

    if deferred then
        local reserved = {}
        for key, value in pairs(mapper.RESERVED_DEFERRED_TOOL) do
            reserved[key] = value
        end
        table.insert(claude_tools, reserved)
        for _, name in ipairs(deferred.late) do
            if late_tools[name] then
                table.insert(claude_tools, late_tools[name])
            end
        end
    end

    return claude_tools, name_to_id_map
end

function mapper.map_tool_choice(contract_choice, available_tools, reserved_name: string?)
    if not available_tools or #available_tools == 0 then
        return nil
    end

    if not contract_choice or contract_choice == "auto" then
        return { type = "auto" }
    elseif contract_choice == "none" then
        return { type = "none" }
    elseif contract_choice == "any" then
        return { type = "any" }
    elseif type(contract_choice) == "string" then
        for _, tool in ipairs(available_tools) do
            if tool.name == contract_choice and tool.name ~= reserved_name then
                return { type = "tool", name = contract_choice }
            end
        end
        return nil, "Tool '" .. contract_choice .. "' not found in available tools"
    end

    return nil, "Invalid tool_choice format"
end

function mapper.map_options(contract_options, accepts): (table, table, string?)
    local claude_options = {}
    local adjusted = {}

    local unsupported = route.unsupported_fact_error(accepts, mapper.CAPABILITY)
    if unsupported then
        return claude_options, adjusted, unsupported
    end

    if not contract_options then
        return claude_options, adjusted
    end

    claude_options.temperature = contract_options.temperature
    claude_options.max_tokens = contract_options.max_tokens
    claude_options.top_p = contract_options.top_p
    claude_options.stop_sequences = contract_options.stop_sequences

    local mode = route.fact(accepts, "thinking", mapper.CAPABILITY)

    if mode == "adaptive" then
        if contract_options.thinking_effort and contract_options.thinking_effort > 0 then
            claude_options.thinking = { type = "adaptive" }
            claude_options.output_config = { effort = thinking.effort_level(contract_options.thinking_effort) }
        end
    elseif mode == "always" then
        -- The model thinks on every request; without an effort it keeps the model default.
        claude_options.thinking = { type = "adaptive" }
        if contract_options.thinking_effort and contract_options.thinking_effort > 0 then
            claude_options.output_config = { effort = thinking.effort_level(contract_options.thinking_effort) }
        end
    elseif mode == "budget" and contract_options.thinking_effort and contract_options.thinking_effort > 0 then
        local thinking_budget, max_tokens = route.budget_output(contract_options)

        claude_options.thinking = {
            type = "enabled",
            budget_tokens = thinking_budget
        }

        -- Extended thinking requires temperature 1; the provider default is
        -- already 1, so a caller value other than 1 is dropped, never sent.
        if contract_options.temperature ~= nil and contract_options.temperature ~= 1 then
            adjusted.temperature = { requested = contract_options.temperature }
            claude_options.temperature = nil
        end

        claude_options.max_tokens = max_tokens
    end

    local display = thinking_display.resolve(contract_options.thinking_display, "claude")
    if display and thinking.is_bindable(claude_options.thinking) then
        claude_options.thinking.display = display
    end
    return claude_options, adjusted
end

local function replays_thinking(messages): boolean
    for _, message in ipairs(messages or {}) do
        if message.role == "assistant" and type(message.content) == "table" then
            for _, block in ipairs(message.content) do
                if block.type == "thinking" or block.type == "redacted_thinking" then
                    return true
                end
            end
        end
    end
    return false
end

-- Binds the thinking blocks a Messages payload replays to drop_block and returns the
-- request betas its block_binding requires, or nil when the payload carries none. A
-- thinking object that cannot carry a binding sends none of the blocks in
-- `stale_blocks` (from map_messages): unbound, the API would reject them.
function mapper.bind_thinking(payload, stale_blocks): {string}?
    if not thinking.is_bindable(payload.thinking) then
        if type(payload.thinking) == "table" then payload.thinking.display = nil end
        thinking.remove_blocks(payload.messages, stale_blocks)
    end
    if replays_thinking(payload.messages) then
        thinking.bind_replayed_blocks(payload.thinking)
    end
    local betas = {}
    if thinking.is_bound(payload.thinking) then table.insert(betas, thinking.BINDING_BETA) end
    if thinking.is_bindable(payload.thinking) and payload.thinking.display == "updates" then
        table.insert(betas, thinking_display.UPDATES_BETA)
    end
    return #betas > 0 and betas or nil
end

function mapper.extract_response_content(claude_response)
    local content_text = ""
    local tool_calls = {}
    local thinking_blocks = {}
    local entries = {}

    if not claude_response or not claude_response.content then
        return {
            content = content_text,
            tool_calls = tool_calls,
            thinking_blocks = thinking_blocks
        }
    end

    for _, block in ipairs(claude_response.content) do
        if block.type == "text" then
            content_text = content_text .. (block.text or "")
            table.insert(entries, { kind = "text", text = block.text })
        elseif block.type == "tool_use" then
            table.insert(entries, { kind = "tool_use", id = block.id })
            table.insert(tool_calls, {
                id = block.id,
                name = block.name or "",
                arguments = block.input or {}
            })
        elseif block.type == "thinking" or block.type == "redacted_thinking" then
            local shaped = thinking_block_shape(block)
            table.insert(entries, { kind = "thinking", block = shaped })
            table.insert(thinking_blocks, shaped)
        end
    end

    return {
        content = content_text,
        tool_calls = tool_calls,
        thinking_blocks = thinking_blocks,
        content_positions = thinking.record_positions(entries)
    }
end

function mapper.map_tool_calls(claude_tool_calls, name_to_id_map)
    local contract_tool_calls = {}

    for _, tool_call in ipairs(claude_tool_calls) do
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

function mapper.format_success_response(claude_response, model, name_to_id_map, display)
    local resp = claude_response :: any
    local extracted = mapper.extract_response_content(resp)
    local tokens = mapper.map_tokens(resp.usage)
    local finish_reason = mapper.map_finish_reason(resp.stop_reason)
    local thinking_content = extract_thinking_content_from_blocks(extracted.thinking_blocks :: any)

    -- Calculate approximate thinking tokens from thinking string
    if tokens and thinking_content and thinking_content ~= "" then
        tokens.thinking_tokens = approximate_token_count(thinking_content)
    end

    local result = {
        success = true,
        result = {
            content = extracted.content,
            tool_calls = mapper.map_tool_calls(extracted.tool_calls, name_to_id_map or {})
        },
        tokens = tokens,
        finish_reason = finish_reason,
        metadata = resp.metadata or {}
    }

    result.metadata.thinking = thinking_content
    result.metadata.thinking_kind = thinking_display.blocks_kind(extracted.thinking_blocks, display)
    result.metadata.thinking_blocks = extracted.thinking_blocks
    result.metadata.content_positions = extracted.content_positions

    return result
end

function mapper.format_streaming_response(client_result, name_to_id_map, usage, finish_reason, response_metadata, display)
    local thinking_blocks = client_result.thinking or {}
    local thinking_content = extract_thinking_content_from_blocks(thinking_blocks :: any)
    local mapped_tool_calls = mapper.map_tool_calls(client_result.tool_calls or {}, name_to_id_map or {})

    local tokens = mapper.map_tokens(usage)

    -- Calculate approximate thinking tokens from thinking string
    if tokens and thinking_content and thinking_content ~= "" then
        tokens.thinking_tokens = approximate_token_count(thinking_content)
    end

    local result = {
        success = true,
        result = {
            content = client_result.content or "",
            tool_calls = mapped_tool_calls
        },
        tokens = tokens,
        finish_reason = mapper.map_finish_reason(finish_reason),
        metadata = response_metadata or {}
    }

    result.metadata.thinking = thinking_content
    result.metadata.thinking_kind = thinking_display.blocks_kind(thinking_blocks, display)
    result.metadata.thinking_blocks = thinking_blocks
    result.metadata.content_positions = client_result.content_positions

    return result
end

return mapper
