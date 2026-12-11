local json = require("json")
local thinking_display = require("thinking_display")
local output = require("output")
local route = require("route")
local prompt = require("prompt")
local tool_arguments = require("tool_arguments")

local openai_mapper = {}
local MAX_CACHE_BREAKPOINTS = 4

openai_mapper.CAPABILITY = {
    name = "OpenAI-compatible",
    defaults = { thinking = "none" },
    supported = {
        thinking = { adaptive = true, none = true },
        structured_output = { native = true },
        deferred_tools = { [false] = true }
    }
}

-- Wire body keys the driver builds structurally; options.request cannot set them.
openai_mapper.REQUEST_KEYS = { "model", "messages", "tools", "tool_choice", "stream", "stream_options", "usage" }
-- Structured output also owns the schema it sends.
openai_mapper.STRUCTURED_REQUEST_KEYS = {
    "model", "messages", "tools", "tool_choice", "stream", "stream_options", "usage", "response_format"
}

-- Error type mapping from HTTP status codes and message content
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

-- Check if model is a Claude model (for cache control support)
local function is_claude_model(model_name)
    if not model_name then return false end
    local lower_model = model_name:lower()
    return lower_model:match("claude") ~= nil
end

-- Chat-completions tool and assistant messages use string content. Only structured
-- text parts can carry an explicit breakpoint without changing their shape.
local function last_cacheable_text_part(message)
    if not message or type(message.content) ~= "table" then return nil end
    for i = #message.content, 1, -1 do
        local part = message.content[i]
        if part.type == "text" and part.text and part.text ~= "" then
            return part
        end
    end
    return nil
end

-- Extract reasoning text from reasoning_details (OpenRouter)
function openai_mapper.extract_reasoning_text(reasoning_details)
    if not reasoning_details then return "" end
    local chunks = {}
    for _, detail in ipairs(reasoning_details) do
        local text = type(detail) == "table" and (detail.text or detail.summary)
        if type(text) == "string" then
            chunks[#chunks + 1] = text
        end
    end
    return table.concat(chunks)
end

-- The reasoning text a message or stream delta carries outside reasoning_details:
-- `reasoning` (vLLM, OpenRouter) or `reasoning_content` (earlier vLLM, SGLang, DeepSeek).
function openai_mapper.reasoning_text(source: any): string?
    if type(source) ~= "table" then return nil end
    local text = source.reasoning
    if type(text) == "string" and text ~= "" then return text end
    text = source.reasoning_content
    if type(text) == "string" and text ~= "" then return text end
    return nil
end

-- Keep the selected text and retain the provider detail entries for callers.
function openai_mapper.map_thinking(metadata: table, reasoning_details: any, reasoning_text: string?, has_plain_text: boolean?)
    if has_plain_text == nil then has_plain_text = reasoning_text ~= nil and reasoning_text ~= "" end
    local kind, withheld = has_plain_text and "text" or nil, false
    for _, detail in ipairs(reasoning_details or {}) do
        if type(detail) == "table" then
            if detail.type == "reasoning.encrypted" and detail.data ~= nil then withheld = true end
            if type(detail.text) == "string" and detail.text ~= "" then kind = "text" end
            if type(detail.summary) == "string" and detail.summary ~= "" then kind = kind or "summary" end
        end
    end
    local text = reasoning_text or ""
    if reasoning_details then
        text = reasoning_text or openai_mapper.extract_reasoning_text(reasoning_details)
        metadata.reasoning_details = reasoning_details
    end
    thinking_display.capture(metadata, text, kind, withheld)
end

-- Convert universal image format to OpenAI format
local function convert_image_content(content_part)
    if content_part.type == "image" and content_part.source then
        if content_part.source.type == "url" then
            return {
                type = "image_url",
                image_url = { url = content_part.source.url }
            }
        elseif content_part.source.type == "base64" and content_part.source.mime_type then
            local data_url = "data:" .. content_part.source.mime_type .. ";base64," .. content_part.source.data
            return {
                type = "image_url",
                image_url = { url = data_url }
            }
        end
    end
    return content_part
end

-- Normalize content to structured format (for system/user messages)
local function normalize_content(content)
    -- Handle empty/nil content
    if content == "" or content == nil then
        return { { type = "text", text = "" } }
    end

    -- Handle string content
    if type(content) == "string" then
        return { { type = "text", text = content } }
    end

    -- Handle array content
    if type(content) == "table" then
        local processed_content = {}
        for i, part in ipairs(content) do
            if part.type == "text" then
                -- Handle nested text structures
                local text_content = part.text
                while type(text_content) == "table" and text_content.text do
                    text_content = text_content.text
                end

                -- Ensure string and proper field order
                local text_part = {
                    type = "text",
                    text = tostring(text_content or "")
                }

                -- Preserve cache_control if already present
                if part.cache_control then
                    text_part.cache_control = part.cache_control
                end

                processed_content[i] = text_part
            else
                processed_content[i] = convert_image_content(part)
            end
        end
        return processed_content
    end

    return content
end

-- MESSAGE MAPPING FUNCTIONS

local TEXT_CONTENT_FORMS = { parts = true, string = true }
local SYSTEM_PLACEMENTS = { preserve = true, leading = true }
local REASONING_REPLAYS = {
    none = true,
    reasoning_content = true,
    reasoning = true,
    reasoning_details = true,
}

-- A false context value explicitly clears an inherited driver option.
-- Use the default wire form in both cleared and absent contexts.
function openai_mapper.text_content(form: any): (string?, string?)
    if form == nil or form == false then return "parts", nil end
    if type(form) ~= "string" or not TEXT_CONTENT_FORMS[form] then
        return nil, "text_content must be parts or string"
    end
    return form, nil
end

function openai_mapper.system_placement(mode: any): (string?, string?)
    if mode == nil or mode == false then return "preserve", nil end
    if type(mode) ~= "string" or not SYSTEM_PLACEMENTS[mode] then
        return nil, "system_placement must be preserve or leading"
    end
    return mode, nil
end

function openai_mapper.reasoning_replay(mode: any): (string?, string?)
    if mode == nil or mode == false then return "none", nil end
    if type(mode) ~= "string" or not REASONING_REPLAYS[mode] then
        return nil, "reasoning_replay must be none, reasoning_content, reasoning, or reasoning_details"
    end
    return mode, nil
end

-- The text of a content part array whose every part is text; nil when a part is not.
local function text_only(parts)
    local texts = {}
    for i, part in ipairs(parts) do
        if part.type ~= "text" then return nil end
        texts[i] = part.text
    end
    return table.concat(texts)
end

local function map_text_message(msg, text_content)
    local content = msg.content
    if msg.role == "developer" then
        content = ""
        if type(msg.content) == "string" then
            content = msg.content
        elseif type(msg.content) == "table" then
            for _, part in ipairs(msg.content) do
                if part.type == "text" then content = content .. part.text end
            end
        end
    end
    local parts = normalize_content(content)
    return {
        role = msg.role == "developer" and "system" or msg.role,
        content = text_content == "string" and text_only(parts) or parts
    }
end

local function map_user_note(msg, text_content)
    local is_developer = msg.role == "developer"
    local parts = {}
    if type(msg.content) == "string" then
        if msg.content ~= "" then
            local text = is_developer and prompt.developer_instruction(msg.content) or msg.content
            table.insert(parts, { type = "text", text = text })
        end
    elseif type(msg.content) == "table" then
        for _, part in ipairs(normalize_content(msg.content)) do
            if part.type == "text" then
                if part.text and part.text ~= "" then
                    local text = is_developer and prompt.developer_instruction(part.text) or part.text
                    table.insert(parts, { type = "text", text = text })
                end
            else
                table.insert(parts, part)
            end
        end
    end
    if #parts == 0 then
        return nil
    end
    return {
        role = "user",
        content = text_content == "string" and text_only(parts) or parts
    }
end

local function encode_arguments(arguments)
    if type(arguments) ~= "table" then return tostring(arguments) end
    if next(arguments) == nil then return "{}" end
    return json.encode(arguments)
end

local function merge_message_content(target, incoming)
    if type(target.content) == "string" and type(incoming.content) == "string" then
        target.content = target.content .. "\n\n" .. incoming.content
        return
    end
    if type(target.content) == "string" then
        target.content = { { type = "text", text = target.content } }
    end
    if type(incoming.content) == "string" then
        table.insert(target.content, { type = "text", text = incoming.content })
    elseif type(incoming.content) == "table" then
        for _, part in ipairs(incoming.content) do
            table.insert(target.content, part)
        end
    end
end

local function is_stale_thinking(msg): boolean
    return type(msg) == "table" and type(msg.metadata) == "table" and msg.metadata.stale_thinking == true
end

local function extract_reasoning_details(rows)
    for _, row in ipairs(rows) do
        if type(row) == "table" and not is_stale_thinking(row) then
            if type(row.reasoning_details) == "table" and #row.reasoning_details > 0 then
                return row.reasoning_details
            end
            if type(row.metadata) == "table"
                and type(row.metadata.reasoning_details) == "table"
                and #row.metadata.reasoning_details > 0
            then
                return row.metadata.reasoning_details
            end
        end
    end
    return nil
end

local function extract_plain_reasoning(rows): string?
    for _, row in ipairs(rows) do
        if type(row) == "table" and not is_stale_thinking(row) then
            local meta = type(row.metadata) == "table" and row.metadata or {}
            -- Never reinterpret provider summaries, display-only progress or signed blocks.
            if (meta.thinking_kind == nil or meta.thinking_kind == "text")
                and not meta.thinking_blocks and not meta.reasoning_details and not row.reasoning_details then
                local text = openai_mapper.reasoning_text(row)
                if text then return text end
                if meta.thinking_kind == "text" and type(meta.thinking) == "string" and meta.thinking ~= "" then
                    return meta.thinking
                end
            end
        end
    end
    return nil
end

local function attach_reasoning(assistant, rows, active, mode, is_claude)
    if mode == "none" then return end
    if mode == "reasoning_details" then
        local details = extract_reasoning_details(rows)
        if details then
            assistant.reasoning_details = details
            return
        end
        if is_claude then return end
        mode = "reasoning"
    end
    if active and assistant.tool_calls and (mode == "reasoning" or mode == "reasoning_content") then
        assistant[mode] = extract_plain_reasoning(rows)
    end
end

-- options.text_content is the wire form of text-only system and user content:
-- "parts" (default) sends a content part array, "string" sends its joined text.
-- options.system_placement controls system/developer placement ("preserve" or "leading").
-- options.reasoning_replay controls outgoing assistant reasoning ("none", "reasoning_content",
-- "reasoning", or "reasoning_details").
function openai_mapper.map_messages(contract_messages, options): {any}
    options = options or {}
    contract_messages = prompt.without_blank_text(contract_messages)
    local processed_messages: {any} = {}
    local i = 1
    local is_claude = is_claude_model(options.model)
    local leading_system_mode = options.system_placement == "leading"
    local replay_mode = options.reasoning_replay or "none"
    local active_turn_start = replay_mode ~= "none"
        and prompt.active_user_turn_start(contract_messages) or 0
    local cache_positions = {}
    local leading_system = nil
    local in_system_phase = true

    local function hoist_system(msg)
        local mapped = map_text_message(msg, options.text_content)
        if leading_system then
            merge_message_content(leading_system, mapped)
        else
            leading_system = mapped
        end
    end

    local function emit_user_note(msg)
        local note = map_user_note(msg, options.text_content)
        if not note then return end
        local last = processed_messages[#processed_messages]
        if last and last.role == "user" then
            merge_message_content(last, note)
        else
            table.insert(processed_messages, note)
        end
    end

    while i <= #contract_messages do
        local msg = contract_messages[i]
        if msg.role == "cache_marker" then
            -- A marker after a string tool result cannot be represented as a
            -- content-part breakpoint without changing the provider payload.
            if is_claude then
                local target_message = nil
                if leading_system_mode and in_system_phase and leading_system then
                    target_message = leading_system
                elseif #processed_messages > 0 then
                    target_message = processed_messages[#processed_messages]
                end
                if target_message then
                    local part = last_cacheable_text_part(target_message)
                    if part then
                        cache_positions[#cache_positions + 1] = { message = target_message, part = part }
                    end
                end
            end
            -- Skip cache marker message (don't add to processed_messages)
            i = i + 1
        elseif msg.role == "user" or msg.role == "system" or msg.role == "developer" then
            if leading_system_mode then
                if msg.role == "system" and not prompt.is_positional_note(msg) then
                    hoist_system(msg)
                elseif msg.role == "developer" and in_system_phase and not prompt.is_positional_note(msg) then
                    hoist_system(msg)
                elseif msg.role == "system" or msg.role == "developer" then
                    in_system_phase = false
                    emit_user_note(msg)
                else
                    in_system_phase = false
                    table.insert(processed_messages, map_text_message(msg, options.text_content))
                end
            else
                table.insert(processed_messages, map_text_message(msg, options.text_content))
            end
            i = i + 1
        elseif msg.role == "assistant" or (msg.role == "function_call" and msg.function_call and msg.function_call.id) then
            local standalone = msg.role == "function_call"
            in_system_phase = false
            local turn_start_idx = i
            -- Assistant messages - ALWAYS use simple string content for OpenRouter compatibility
            local assistant_msg = {
                role = "assistant",
                content = standalone and "" or openai_mapper.standardize_content(msg.content),
                tool_calls = {}
            }

            if not standalone then i = i + 1 end

            -- Collect ALL function_calls and function_results that belong to this assistant message
            -- The prompt builder interleaves them: call_A, result_A, call_B, result_B
            local function_calls_found = {}
            local function_results_found = {}
            local deferred_messages = {}
            local open_calls = 0
            local answered = {}
            local scan_end = i - 1
            local j = i
            while j <= #contract_messages do
                local current_msg = contract_messages[j]

                if current_msg.role == "function_call" and current_msg.function_call and current_msg.function_call.id then
                    -- A standalone call after completed results starts another assistant turn.
                    if standalone and open_calls == 0 and #function_results_found > 0 then break end
                    table.insert(function_calls_found, current_msg)
                    if not answered[current_msg.function_call.id] then
                        open_calls = open_calls + 1
                    end
                    scan_end = j
                elseif current_msg.role == "function_result" then
                    table.insert(function_results_found, current_msg)
                    if current_msg.function_call_id and not answered[current_msg.function_call_id] then
                        answered[current_msg.function_call_id] = true
                        for _, found in ipairs(function_calls_found) do
                            if found.function_call.id == current_msg.function_call_id then
                                open_calls = open_calls - 1
                                break
                            end
                        end
                    end
                    scan_end = j
                elseif current_msg.role == "assistant" or current_msg.role == "user" then
                    break
                elseif current_msg.role ~= "function_call" and current_msg.role ~= "cache_marker" and open_calls == 0 then
                    -- With every call answered the round is complete: a later call is
                    -- the next round, and this message stays in place between them.
                    break
                elseif current_msg.role == "system" or current_msg.role == "developer" then
                    if leading_system_mode and current_msg.role == "system" and not prompt.is_positional_note(current_msg) then
                        hoist_system(current_msg)
                    else
                        table.insert(deferred_messages, current_msg)
                    end
                    scan_end = j
                end
                if open_calls == 0 and #deferred_messages > 0 then break end
                j = j + 1
            end

            -- Attach function calls as tool_calls on the assistant message
            for _, func_msg in ipairs(function_calls_found) do
                local arguments = func_msg.function_call.arguments

                table.insert(assistant_msg.tool_calls, {
                    id = func_msg.function_call.id,
                    type = "function",
                    ["function"] = {
                        name = func_msg.function_call.name,
                        arguments = encode_arguments(arguments)
                    }
                })
            end

            -- Remove tool_calls field if empty
            if #assistant_msg.tool_calls == 0 then
                assistant_msg.tool_calls = nil
            end

            if not standalone then table.insert(function_calls_found, 1, msg) end
            attach_reasoning(assistant_msg, function_calls_found, turn_start_idx > active_turn_start, replay_mode, is_claude)

            -- A turn with no visible text and no call renders as nothing; a turn with
            -- calls and no visible text sends the empty content its calls need.
            if prompt.is_blank(assistant_msg.content) then
                assistant_msg.content = ""
            end
            if assistant_msg.tool_calls or assistant_msg.content ~= "" then
                table.insert(processed_messages, assistant_msg)
            end

            -- Emit function results as tool messages in order
            for _, result_msg in ipairs(function_results_found) do
                local tool_content = ""
                if type(result_msg.content) == "string" then
                    tool_content = result_msg.content
                elseif type(result_msg.content) == "table" then
                    if #result_msg.content > 0 and result_msg.content[1] and result_msg.content[1].text then
                        tool_content = result_msg.content[1].text
                    else
                        tool_content = json.encode(result_msg.content)
                    end
                else
                    tool_content = tostring(result_msg.content or "")
                end

                local tool_msg = {
                    role = "tool",
                    content = result_msg.is_error == true and json.encode({ error = tool_content }) or tool_content
                }
                if result_msg.function_call_id then
                    tool_msg.tool_call_id = result_msg.function_call_id
                end
                if result_msg.name then
                    tool_msg.name = result_msg.name
                end
                table.insert(processed_messages, tool_msg)
            end
            for _, deferred in ipairs(deferred_messages) do
                if leading_system_mode then
                    emit_user_note(deferred)
                else
                    table.insert(processed_messages, map_text_message(deferred, options.text_content))
                end
            end

            -- Advance past all scanned messages
            i = scan_end + 1
        elseif msg.role == "function_result" then
            in_system_phase = false
            -- Convert function results to tool messages - use simple string content
            local tool_content = ""

            -- Extract text content properly
            if type(msg.content) == "string" then
                tool_content = msg.content
            elseif type(msg.content) == "table" then
                if #msg.content > 0 and msg.content[1] and msg.content[1].text then
                    -- Extract text from structured content
                    tool_content = msg.content[1].text
                else
                    -- Fallback: encode the table as JSON string
                    tool_content = json.encode(msg.content)
                end
            else
                tool_content = tostring(msg.content or "")
            end

            local tool_msg = {
                role = "tool",
                content = msg.is_error == true and json.encode({ error = tool_content }) or tool_content
            }

            if msg.function_call_id then
                tool_msg.tool_call_id = msg.function_call_id
            end

            if msg.name then
                tool_msg.name = msg.name
            end

            table.insert(processed_messages, tool_msg)
            i = i + 1
        else
            -- Skip unknown message types
            i = i + 1
        end
    end

    if leading_system then
        table.insert(processed_messages, 1, leading_system)
    end
    if #cache_positions > 0 then
        local unique = {}
        local seen = {}
        for _, position in ipairs(cache_positions) do
            if not seen[position.part] then
                unique[#unique + 1] = position
                seen[position.part] = true
            end
        end

        -- Retain a stable system prefix, then the most recent message boundaries.
        local first_system = nil
        for _, position in ipairs(unique) do
            if position.message.role == "system" then
                first_system = position
                break
            end
        end
        local slots = MAX_CACHE_BREAKPOINTS - (first_system and 1 or 0)
        if first_system then
            first_system.part.cache_control = { type = "ephemeral" }
        end
        for j = #unique, 1, -1 do
            if slots == 0 then break end
            if unique[j] ~= first_system then
                unique[j].part.cache_control = { type = "ephemeral" }
                slots = slots - 1
            end
        end
    end

    return processed_messages
end

-- INPUT MAPPING FUNCTIONS

function openai_mapper.map_tools(contract_tools)
    if not contract_tools or #contract_tools == 0 then
        return nil, {}
    end

    local openai_tools = {}
    local tool_name_map = {}

    for _, tool in ipairs(contract_tools) do
        if tool.name and tool.schema then
            table.insert(openai_tools, {
                type = "function",
                ["function"] = {
                    name = tool.name,
                    description = tool.description,
                    parameters = tool.schema
                }
            })
            tool_name_map[tool.name] = tool
        end
    end

    return openai_tools, tool_name_map
end

function openai_mapper.map_tool_choice(contract_choice, available_tools)
    if not contract_choice or contract_choice == "auto" then
        return "auto", nil
    elseif contract_choice == "none" then
        return "none", nil
    elseif contract_choice == "any" then
        return "required", nil
    elseif type(contract_choice) == "string" then
        -- Specific tool name - verify it exists
        for _, tool in ipairs(available_tools or {}) do
            if tool.name == contract_choice then
                return {
                    type = "function",
                    ["function"] = { name = contract_choice }
                }, nil
            end
        end
        return nil, "Tool '" .. contract_choice .. "' not found in available tools"
    end

    return "auto", nil
end

function openai_mapper.map_options(contract_options, accepts): (table, string?)
    local unsupported = route.unsupported_fact_error(accepts, openai_mapper.CAPABILITY)
    if unsupported then
        return {}, unsupported
    end
    if not contract_options then return {} end

    local openai_options = {}
    local is_reasoning_request = route.fact(accepts, "thinking", openai_mapper.CAPABILITY) == "adaptive"
    thinking_display.resolve(contract_options.thinking_display, "openai_compat")

    if contract_options.max_tokens then
        if is_reasoning_request then
            openai_options.max_completion_tokens = contract_options.max_tokens
        else
            openai_options.max_tokens = contract_options.max_tokens
        end
    end

    -- A zero or absent effort sends no reasoning_effort, so the server's default applies.
    local effort = contract_options.thinking_effort
    if is_reasoning_request and type(effort) == "number" and effort > 0 then
        if effort < 25 then
            openai_options.reasoning_effort = "low"
        elseif effort < 75 then
            openai_options.reasoning_effort = "medium"
        else
            openai_options.reasoning_effort = "high"
        end
    end
    if contract_options.temperature ~= nil then
        openai_options.temperature = contract_options.temperature
    end

    openai_options.top_p = contract_options.top_p
    openai_options.frequency_penalty = contract_options.frequency_penalty
    openai_options.presence_penalty = contract_options.presence_penalty
    openai_options.seed = contract_options.seed
    openai_options.user = contract_options.user

    if contract_options.stop_sequences then
        openai_options.stop = contract_options.stop_sequences
    end

    return openai_options
end

-- OUTPUT MAPPING FUNCTIONS

function openai_mapper.map_tool_calls(openai_tool_calls, tool_name_map)
    if not openai_tool_calls then return {} end

    local contract_tool_calls = {}
    for i, tool_call in ipairs(openai_tool_calls) do
        if tool_call["function"] then
            local arguments, raw_arguments, arguments_error = {}, nil, nil
            if tool_call["function"].arguments then
                arguments, raw_arguments, arguments_error =
                    tool_arguments.decode(tostring(tool_call["function"].arguments))
            end

            contract_tool_calls[i] = {
                id = tool_call.id,
                name = tool_call["function"].name,
                arguments = arguments,
                raw_arguments = raw_arguments,
                arguments_error = arguments_error
            }
        end
    end

    return contract_tool_calls
end

function openai_mapper.map_finish_reason(openai_finish_reason)
    local FINISH_REASON_MAP: {[string]: string} = {}
    FINISH_REASON_MAP["stop"] = output.FINISH_REASON.STOP
    FINISH_REASON_MAP["length"] = output.FINISH_REASON.LENGTH
    FINISH_REASON_MAP["content_filter"] = output.FINISH_REASON.CONTENT_FILTER
    FINISH_REASON_MAP["tool_calls"] = output.FINISH_REASON.TOOL_CALL

    return FINISH_REASON_MAP[openai_finish_reason] or output.FINISH_REASON.ERROR
end

function openai_mapper.map_tokens(openai_usage)
    if not openai_usage then return nil end

    local tokens = {
        prompt_tokens = openai_usage.prompt_tokens or 0,
        completion_tokens = openai_usage.completion_tokens or 0,
        total_tokens = openai_usage.total_tokens or 0,
        cache_write_tokens = 0,
        cache_read_tokens = 0,
        thinking_tokens = 0
    }

    if openai_usage.completion_tokens_details and openai_usage.completion_tokens_details.reasoning_tokens then
        tokens.thinking_tokens = openai_usage.completion_tokens_details.reasoning_tokens
    end

    if openai_usage.prompt_tokens_details and openai_usage.prompt_tokens_details.cached_tokens then
        local cached = tonumber(openai_usage.prompt_tokens_details.cached_tokens) or 0
        tokens.cache_read_tokens = cached
        tokens.prompt_tokens = tokens.prompt_tokens - cached
    end

    -- Cross-provider aliases
    tokens.cache_creation_input_tokens = tokens.cache_write_tokens
    tokens.cache_read_input_tokens = tokens.cache_read_tokens

    return tokens
end

function openai_mapper.map_success_response(openai_response, context)
    if not openai_response or not openai_response.choices or #openai_response.choices == 0 then
        error("Invalid OpenAI response structure")
    end

    local choice = openai_response.choices[1]
    if not choice.message then
        error("No message in OpenAI choice")
    end

    if choice.message.refusal then
        local err_builder = context and context.err
        if err_builder then
            return nil, err_builder
                :kind(output.ERROR_TYPE.CONTENT_FILTER)
                :message("Request was refused: " .. choice.message.refusal)
                :details({ refusal = choice.message.refusal })
                :build()
        end
        error("Request was refused: " .. choice.message.refusal)
    end

    local response = {
        success = true,
        metadata = openai_response.metadata or {}
    }

    local reasoning_details = choice.message.reasoning_details or openai_response.reasoning_details
    local reasoning_text = openai_mapper.reasoning_text(choice.message)
    local has_plain_text = reasoning_text ~= nil
    if reasoning_details then
        local detail_text = openai_mapper.extract_reasoning_text(reasoning_details)
        if detail_text ~= "" or reasoning_text == nil then
            reasoning_text = detail_text
            has_plain_text = false
        end
    end
    openai_mapper.map_thinking(response.metadata, reasoning_details, reasoning_text, has_plain_text)

    local mapped_tool_calls = {}
    if choice.message.tool_calls and #choice.message.tool_calls > 0 then
        mapped_tool_calls = openai_mapper.map_tool_calls(choice.message.tool_calls, context.tool_name_map)
    end

    response.result = {
        content = choice.message.content or "",
        tool_calls = mapped_tool_calls
    }
    response.finish_reason = openai_mapper.map_finish_reason(choice.finish_reason)

    response.tokens = openai_mapper.map_tokens(openai_response.usage)
    return response
end

-- Pure classifier: turn an HTTP / transport error into (kind, message, details).
function openai_mapper.classify_error(openai_error: any?): (string, string, table?)
    if not openai_error then
        return output.ERROR_TYPE.SERVER_ERROR, "Unknown OpenAI-compatible error", nil
    end

    local message = openai_error.message or "OpenAI-compatible API error"
    local kind    = map_error_type(openai_error.status_code, message, openai_error.code, openai_error.type)

    local details = {
        status_code = openai_error.status_code,
        code        = openai_error.code,
        type        = openai_error.type,
        param       = openai_error.param,
    }
    if openai_error.metadata then
        if openai_error.metadata.request_id then details.request_id = openai_error.metadata.request_id end
        if openai_error.metadata.organization then details.organization = openai_error.metadata.organization end
    end
    if openai_error.nested_error then details.nested_error = openai_error.nested_error end
    if openai_error.provider_name then details.upstream_provider = openai_error.provider_name end

    return kind, tostring(message), details
end

-- Standardize content to a simple string (for assistant and tool messages)
function openai_mapper.standardize_content(content)
    if type(content) == "string" then
        return content
    elseif type(content) == "table" then
        local result = ""
        for _, part in ipairs(content) do
            if part.type == "text" then
                result = result .. part.text
            end
        end
        return result
    end
    return ""
end

return openai_mapper
