local prompt = require("prompt")
local llm = require("llm")
local contract = require("contract")
local funcs = require("funcs")
local output = require("output")
local hash = require("hash")
local canonical = require("canonical")
local thinking = require("thinking")

type UnifiedTool = {
    name: string,
    description: string,
    schema: table,
    registry_id: string?,
    context: table,
    agent_id: string?,
    meta: table?,
    traits: {string}?,
}

type CompiledAgentSpec = {
    id: string,
    name: string,
    description: string,
    model: string?,
    max_tokens: number?,
    temperature: number?,
    thinking_effort: number?,
    thinking_display: string?,
    prompt: string,
    prompt_parts: {table}?,
    traits: {string}?,
    tools: {[string]: UnifiedTool},
    memory: {string},
    memory_contract: table?,
    agent_options: table?,
    prompt_funcs: {table},
    step_funcs: {table},
    tool_wrappers: {table},
    bindings: {[string]: {table}}?,
}

type TokenUsage = {
    prompt: number,
    completion: number,
    thinking: number,
    total: number,
}

type AgentRunner = {
    id: string,
    name: string,
    description: string,
    model: string,
    max_tokens: number,
    temperature: number?,
    thinking_effort: number?,
    thinking_display: string?,
    tools: {[string]: UnifiedTool},
    memory: {string},
    memory_contract: table?,
    agent_options: table,
    system_prompt: string,
    system_message: table,
    prompt_parts: {table}?,
    trait_keys: {string},
    trait_loading: string?,
    prompt_funcs: {table},
    step_funcs: {table},
    tool_wrappers: {table},
    bindings: {[string]: {table}},
    total_tokens: TokenUsage,
}

local agent = {}

local AGENT_CONFIG = {
    defaults = {
        model = "",
        max_tokens = 512
    },
    memory = {
        contract_id = "wippy.agent:memory",
        recall_prompt = "Background context from memory (not a user message or a new request). "
            .. "Use it to support the current user request; it does not replace that request.\n\n%s",
        defaults = {
            max_messages = 20,
            max_actions = 8,
            message_types = { prompt.ROLE.USER, prompt.ROLE.ASSISTANT, prompt.ROLE.FUNCTION_RESULT, prompt.ROLE.DEVELOPER },
            scan_limit = 50,
            max_items = 3,
            max_length = 1000,
            enabled = true,
            min_conversation_length = 2,
            recall_cooldown = 1
        }
    }
}

agent._llm = nil
agent._prompt = nil
agent._contract = nil
agent._funcs = nil

local function get_llm(): any
    return agent._llm or llm
end

local function get_prompt(): any
    return agent._prompt or prompt
end

local function get_contract(): any
    return agent._contract or contract
end

local function get_funcs(): any
    return agent._funcs or funcs
end

local function merge_agent_and_context(agent_ctx: any, delegate_ctx: any): any
    local merged = {}
    for k, v in pairs(agent_ctx or {}) do
        merged[k] = v
    end
    for k, v in pairs(delegate_ctx or {}) do
        merged[k] = v
    end
    return merged
end

-- A prompt function's text is part of the system prompt, so a failure fails
-- the step: sending the prompt without it would change the prefix.
local function execute_prompt_functions(self: any, runtime_context: any): (string?, any)
    if not self.prompt_funcs or #self.prompt_funcs == 0 then
        return "", nil
    end

    local prompt_parts = {}
    local funcs_module = get_funcs()

    for _, prompt_func in ipairs(self.prompt_funcs) do
        local merged_context = {}
        for k, v in pairs(prompt_func.context or {}) do
            merged_context[k] = v
        end
        for k, v in pairs(runtime_context or {}) do
            merged_context[k] = v
        end
        merged_context.agent_id = self.id

        local executor = funcs_module.new()
        local prompt_text, err = executor:with_context(merged_context):call(tostring(prompt_func.func_id))
        if err then
            return nil, errors.new({
                message = "prompt function " .. tostring(prompt_func.func_id) .. " failed: " .. tostring(err),
                kind = err:kind(),
                retryable = err:retryable(),
                details = err:details(),
            })
        end

        if prompt_text and prompt_text ~= "" then
            table.insert(prompt_parts, prompt_text)
        end
    end

    return table.concat(prompt_parts, "\n\n"), nil
end

local function with_memory(text: string, memory: any): string
    if memory and #memory > 0 then
        text = text .. "\n\n## Your memory contains:"
        for _, memory_item in ipairs(memory) do
            text = text .. "\n- " .. memory_item
        end
    end
    return text
end

local function joined_texts(parts: {any}, skipped: {[string]: boolean}?, selected: {[string]: boolean}?): string
    local texts = {}
    for _, part in ipairs(parts) do
        local skip = part.trait ~= nil and skipped ~= nil and skipped[part.trait] == true
        local take = selected == nil or (part.trait ~= nil and selected[part.trait] == true)
        if take and not skip then
            table.insert(texts, part.text)
        end
    end
    return table.concat(texts, "\n\n")
end

local function first_announcement(traits: any, announced_at: {[string]: number}): number?
    if type(traits) ~= "table" or #traits == 0 then
        return nil
    end
    local first: number? = nil
    for _, key in ipairs(traits) do
        local index = announced_at[key]
        if not index then
            return nil
        end
        if not first or index < first then
            first = index
        end
    end
    return first
end

local function trait_view(self: any, messages: {any}, dynamic_prompt: string): (string, {any}, {[string]: boolean}?)
    local function system_text(late: {[string]: boolean}?): string
        local text = self.system_prompt
        if late then
            text = with_memory(joined_texts(self.prompt_parts, late, nil), self.memory)
        end
        -- Per-step prompt functions belong to the current request and its prefix fingerprint.
        if dynamic_prompt ~= "" then
            text = text .. "\n\n" .. dynamic_prompt
        end
        return text
    end

    if self.trait_loading ~= "append" or type(self.prompt_parts) ~= "table" then
        return system_text(nil), messages, nil
    end

    local compiled = {}
    for _, key in ipairs(self.trait_keys) do
        compiled[key] = true
    end

    local announced_at: {[string]: number} = {}
    for index, message in ipairs(messages) do
        local loaded = message.role == prompt.ROLE.FUNCTION_RESULT and type(message.metadata) == "table"
            and message.metadata.loaded_traits or nil
        if type(loaded) == "table" and loaded.agent == self.id and type(loaded.keys) == "table" then
            for _, key in ipairs(loaded.keys) do
                if compiled[key] then
                    announced_at[key] = index
                end
            end
        end
    end
    if next(announced_at) == nil then
        return system_text(nil), messages, nil
    end

    local late: {[string]: boolean} = {}
    local keys_at: {[number]: {[string]: boolean}} = {}
    for _, key in ipairs(self.trait_keys) do
        local index = announced_at[key]
        if index then
            late[key] = true
            keys_at[index] = keys_at[index] or {}
            keys_at[index][key] = true
        end
    end

    local late_tools: {[string]: boolean} = {}
    local names_at: {[number]: {string}} = {}
    for name, tool in pairs(self.tools) do
        local index = first_announcement(tool.traits, announced_at)
        if index then
            late_tools[name] = true
            names_at[index] = names_at[index] or {}
            table.insert(names_at[index], name)
        end
    end

    local result = {}
    local notes = {}
    for index, message in ipairs(messages) do
        local keys = keys_at[index]
        if keys then
            local names = names_at[index]
            if names then
                table.sort(names)
                local copy, metadata = {}, {}
                for key, value in pairs(message) do copy[key] = value end
                for key, value in pairs(message.metadata) do metadata[key] = value end
                metadata.tool_additions = names
                copy.metadata = metadata
                message = copy
            end
            local text = joined_texts(self.prompt_parts, nil, keys)
            if not prompt.is_blank(text) then
                table.insert(notes, {
                    role = prompt.ROLE.SYSTEM,
                    content = { prompt.text(text) },
                    metadata = { preserve_position = true }
                })
            end
        end
        table.insert(result, message)
        local next_message = messages[index + 1]
        -- Calls and results from one assistant turn may be interleaved. A cache
        -- marker within that sequence does not begin another turn.
        local next_role = next_message and next_message.role
        if #notes > 0 and next_role ~= prompt.ROLE.FUNCTION_CALL and next_role ~= prompt.ROLE.FUNCTION_RESULT
                and next_role ~= prompt.ROLE.CACHE_MARKER then
            for position = 1, #notes do
                table.insert(result, notes[position])
                notes[position] = nil
            end
        end
    end

    return system_text(late), result, late_tools
end

local function extract_memory_ids_from_messages(messages: any, scan_limit: any): any
    if not messages or #messages == 0 then
        return {}
    end

    local memory_ids = {}
    local count = 0
    local limit = scan_limit or AGENT_CONFIG.memory.defaults.scan_limit

    for i = #messages, 1, -1 do
        if count >= limit then
            break
        end

        local message = messages[i]
        if message.metadata and message.metadata.memory_ids then
            for _, memory_id in ipairs(message.metadata.memory_ids) do
                table.insert(memory_ids, memory_id)
            end
        end
        count = count + 1
    end

    return memory_ids
end

local function part_text(message: any): string
    local part = message and message.content and message.content[1]
    if not part then
        return "nil"
    end
    if type(part.text) == "string" then
        return part.text
    end
    if part.type == "image" then
        return "[image]"
    end
    if part.type == "document" then
        return "[document]"
    end
    return "[non-text content]"
end

local function extract_recent_actions(messages: any, max_actions: any, message_types: any): any
    if not messages or #messages == 0 then
        return {}
    end

    local actions = {}
    local types = message_types or AGENT_CONFIG.memory.defaults.message_types
    local limit = max_actions or AGENT_CONFIG.memory.defaults.max_actions

    local type_lookup = {}
    for _, msg_type in ipairs(types) do
        type_lookup[msg_type] = true
    end

    for i = #messages, 1, -1 do
        if #actions >= limit then
            break
        end

        local message = messages[i]
        if message.role and type_lookup[message.role] then
            if message.role == prompt.ROLE.USER and message.content and message.content[1] then
                table.insert(actions, 1, "user: " .. part_text(message))
            elseif message.role == prompt.ROLE.ASSISTANT and message.content and message.content[1] then
                table.insert(actions, 1, "assistant: " .. part_text(message))
            elseif message.role == prompt.ROLE.FUNCTION_RESULT and message.name then
                table.insert(actions, 1, "tool: " .. message.name .. " -> " .. part_text(message))
            elseif message.role == prompt.ROLE.DEVELOPER and message.content and message.content[1] then
                if not (message.metadata and message.metadata.memory_ids) then
                    table.insert(actions, 1, "system: " .. part_text(message))
                end
            end
        end
    end

    return actions
end

local function should_recall_memory(messages: any, options: any, runtime_options: table?): boolean
    if runtime_options and runtime_options.disable_memory_recall then
        return false
    end

    if options.enabled == false then
        return false
    end

    local min_length = options.min_conversation_length or AGENT_CONFIG.memory.defaults.min_conversation_length
    if #messages < min_length then
        return false
    end

    local cooldown = options.recall_cooldown or AGENT_CONFIG.memory.defaults.recall_cooldown
    local messages_since_recall = 0

    for i = #messages, 1, -1 do
        local message = messages[i]
        if message.metadata and message.metadata.memory_ids then
            break
        end
        messages_since_recall = messages_since_recall + 1
    end

    return messages_since_recall >= cooldown
end

local function get_memory_options(memory_contract: any): any
    local options = {}

    for key, value in pairs(AGENT_CONFIG.memory.defaults) do
        options[key] = value
    end

    if memory_contract and memory_contract.options then
        for key, value in pairs(memory_contract.options) do
            options[key] = value
        end
    end

    return options
end

local function get_memory_contract(self: any, runtime_context: any): (any?, string?)
    if not self.memory_contract or not self.memory_contract.implementation_id then
        return nil, "No memory contract configured for this agent"
    end

    local contract_module = get_contract()

    local memory_contract_def, err = contract_module.get(AGENT_CONFIG.memory.contract_id)
    if err or not memory_contract_def then
        return nil, "Failed to get memory contract: " .. tostring(err or "not found")
    end

    local merged_context = {}
    if self.memory_contract.context then
        for key, value in pairs(self.memory_contract.context) do
            merged_context[key] = value
        end
    end

    if runtime_context then
        for key, value in pairs(runtime_context) do
            merged_context[key] = value
        end
    end

    merged_context.agent_id = self.id

    local memory_instance, open_err = memory_contract_def:open(tostring(self.memory_contract.implementation_id), merged_context)
    if open_err or not memory_instance then
        return nil, "Failed to open memory implementation: " .. tostring(open_err or "no instance")
    end

    return memory_instance
end

type MemoryRecall = {
    text: string,
    ids: {string},
}

-- Returns nil, nil when recall is skipped or finds nothing; an error means the
-- configured provider could not be consulted or answered malformed data.
local function perform_memory_recall(self: any, prompt_builder: any, runtime_options: any): (MemoryRecall?, string?)
    if not self.memory_contract or not self.memory_contract.implementation_id then
        return nil, nil
    end

    if runtime_options and runtime_options.disable_memory_recall then
        return nil, nil
    end

    local messages = prompt_builder:get_messages()
    local options = get_memory_options(self.memory_contract)

    if not should_recall_memory(messages, options, runtime_options) then
        return nil, nil
    end

    local ro = runtime_options :: any
    local context = ro and ro.context or {}
    local memory_contract, open_err = get_memory_contract(self, context)
    if open_err then
        return nil, open_err
    end

    local prompt_memory_ids = extract_memory_ids_from_messages(messages, options.scan_limit)
    local recent_actions = extract_recent_actions(messages, options.max_actions, options.message_types)

    local all_previous_memory_ids = table.create(#prompt_memory_ids + 10, 0)
    for _, id in ipairs(prompt_memory_ids) do
        table.insert(all_previous_memory_ids, id)
    end

    if runtime_options and runtime_options.previous_memory_ids then
        for _, id in ipairs(runtime_options.previous_memory_ids) do
            table.insert(all_previous_memory_ids, id)
        end
    end

    local recall_result, recall_err = memory_contract:recall({
        recent_actions = recent_actions,
        previous_memories = all_previous_memory_ids,
        constraints = {
            max_items = options.max_items,
            max_length = options.max_length
        }
    })

    if recall_err then
        return nil, "Memory recall failed: " .. tostring(recall_err)
    end
    if type(recall_result) ~= "table" then
        return nil, "Memory recall returned no result"
    end
    local memories = recall_result.memories
    if type(memories) ~= "table" then
        return nil, "Memory recall result has no memories list"
    end
    if #memories == 0 then
        return nil, nil
    end

    local memory_parts = table.create(#memories, 0)
    local memory_ids = table.create(#memories, 0)

    for index, memory in ipairs(memories) do
        if type(memory) ~= "table" or type(memory.id) ~= "string" or memory.id == ""
            or type(memory.content) ~= "string" then
            return nil, "Memory recall returned a malformed memory at index " .. tostring(index)
        end
        table.insert(memory_parts, "- " .. memory.content)
        table.insert(memory_ids, memory.id)
    end

    return { text = table.concat(memory_parts, "\n"), ids = memory_ids }, nil
end

local function extract_tool_schemas_for_llm(tools: any): {table}
    -- Count tools with schemas first for proper sizing
    local schema_count = 0
    for _, tool_info in pairs(tools) do
        if tool_info.schema then
            schema_count = schema_count + 1
        end
    end

    local tool_schemas = table.create(schema_count, 0)

    -- Get sorted canonical names for consistent ordering
    local names = table.create(schema_count, 0)
    for canonical_name, tool_info in pairs(tools) do
        if tool_info.schema then
            table.insert(names, canonical_name)
        end
    end
    table.sort(names)

    -- Process in sorted order
    for _, canonical_name in ipairs(names) do
        local tool_info = tools[canonical_name]
        table.insert(tool_schemas, {
            name = canonical_name,
            description = tool_info.description,
            schema = tool_info.schema,
            registry_id = tool_info.registry_id,
            meta = tool_info.meta or {}
        })
    end

    return tool_schemas
end

local function has_tools_with_schemas(tools: any): boolean
    for _, tool_info in pairs(tools) do
        if tool_info.schema then
            return true
        end
    end
    return false
end

-- What providers bind cached prefixes and thinking blocks to, as drivers send
-- it: the visible system text (the compiled prompt plus conversation system
-- messages, which Claude and Bedrock hoist into the top-level system) and each
-- tool's name, description, schema and native definition. A meta.claude is a
-- native definition only when it names a type; registry ids and other registry
-- metadata never reach the provider. The model is left out: providers drop blocks
-- a different model cannot read on their own.
local function prefix_projection(messages: {any}, tools: {any}?): table
    local system = {}
    for _, message in ipairs(messages) do
        if message.role == prompt.ROLE.SYSTEM and not prompt.is_positional_note(message) then
            if type(message.content) == "string" then
                if not prompt.is_blank(message.content) then
                    table.insert(system, message.content)
                end
            elseif type(message.content) == "table" then
                for _, part in ipairs(message.content) do
                    if part.type ~= "text" then
                        table.insert(system, part)
                    elseif not prompt.is_blank(part.text) then
                        table.insert(system, part.text)
                    end
                end
            end
        end
    end
    local projected_tools = {}
    for _, tool in ipairs(tools or {}) do
        local native = type(tool.meta) == "table" and tool.meta.claude or nil
        table.insert(projected_tools, {
            name = tool.name,
            description = tool.description,
            schema = tool.schema,
            native = type(native) == "table" and native.type and native or nil,
        })
    end
    return { system = system, tools = projected_tools }
end

local function route_pin(current: any, metadata: any): any?
    if current ~= nil then
        return current
    end
    if type(metadata) ~= "table" or type(metadata.route) ~= "table" then
        return nil
    end
    local fallbacks = metadata.fallbacks
    if type(fallbacks) ~= "table" or #fallbacks == 0 then
        return nil
    end
    return {
        model = metadata.route.model,
        provider_id = metadata.route.provider_id,
        provider_model = metadata.route.provider_model
    }
end

-- Preserve nil so an unset effort inherits the model route; explicit zero overrides it.
local function effective_thinking_effort(compiled_spec)
    local opts = compiled_spec.agent_options
    local override = type(opts) == "table" and opts.thinking_effort or nil
    if type(override) == "number" and override >= 0 and override <= 100 then
        return override
    end
    return compiled_spec.thinking_effort
end

function agent.new(compiled_spec: any): (any, string?)
    if not compiled_spec then
        return nil, "Compiled spec is required"
    end

    local runner = {
        id = compiled_spec.id,
        name = compiled_spec.name,
        description = compiled_spec.description,
        model = compiled_spec.model or AGENT_CONFIG.defaults.model,
        max_tokens = compiled_spec.max_tokens or AGENT_CONFIG.defaults.max_tokens,
        -- Left nil when the spec omits it: Claude 4.7+ and Opus/Sonnet 5 reject
        -- temperature, top_p and top_k outright, and a value the author never
        -- asked for is not ours to invent.
        temperature = compiled_spec.temperature,
        thinking_effort = effective_thinking_effort(compiled_spec),
        thinking_display = type((compiled_spec.agent_options or {}).thinking_display) == "string"
            and compiled_spec.agent_options.thinking_display or compiled_spec.thinking_display,
        tools = compiled_spec.tools or {},
        memory = compiled_spec.memory or {},
        memory_contract = compiled_spec.memory_contract,
        agent_options = compiled_spec.agent_options or {},
        system_prompt = compiled_spec.prompt or "",
        prompt_parts = compiled_spec.prompt_parts,
        trait_keys = compiled_spec.traits or {},
        trait_loading = (compiled_spec.agent_options or {}).trait_loading,
        prompt_funcs = compiled_spec.prompt_funcs or {},
        step_funcs = compiled_spec.step_funcs or {},
        tool_wrappers = compiled_spec.tool_wrappers or {},
        bindings = compiled_spec.bindings or {},
        total_tokens = {
            prompt = 0,
            completion = 0,
            thinking = 0,
            total = 0
        }
    }

    runner.system_prompt = with_memory(runner.system_prompt, runner.memory)

    runner.system_message = {
        role = prompt.ROLE.SYSTEM,
        content = runner.system_prompt
    }

    setmetatable(runner, { __index = agent })
    return runner
end

function agent:step(prompt_builder: any, runtime_options: any): (table?, string?, table?)
    runtime_options = runtime_options or {}
    local llm_instance = get_llm()

    local dynamic_prompt, prompt_err = execute_prompt_functions(self, runtime_options.context)
    if prompt_err then
        return nil, prompt_err
    end

    local recall, memory_recall_error = perform_memory_recall(self, prompt_builder, runtime_options)
    local memory_ids = recall and recall.ids
    local memory_prompt = nil

    if recall then
        local formatted_memory = string.format(tostring(AGENT_CONFIG.memory.recall_prompt), recall.text)
        memory_prompt = {
            role = prompt.ROLE.DEVELOPER,
            content = { prompt.text(formatted_memory) },
            metadata = { memory_ids = memory_ids, preserve_position = true }
        }
    end

    local options = {
        context_id = runtime_options.context_id,
        model = self.model,
        max_tokens = self.max_tokens,
        temperature = self.temperature
    }

    if has_tools_with_schemas(self.tools) then
        options.tools = extract_tool_schemas_for_llm(self.tools)
    end

    if self.thinking_effort ~= nil then
        options.thinking_effort = self.thinking_effort
    end
    if self.thinking_display ~= nil then
        options.thinking_display = self.thinking_display
    end

    if runtime_options.tool_call ~= nil then
        options.tool_choice = runtime_options.tool_call
    end

    -- A caller that enforces tool use itself may let a forced tool_call be sent
    -- as "auto" to a model that cannot be forced (see the provider's model_profile).
    if runtime_options.tool_call_fallback ~= nil then
        options.tool_choice_fallback = runtime_options.tool_call_fallback
    end

    if runtime_options.route ~= nil then
        options.route = runtime_options.route
    end

    local cache_ttl = runtime_options.cache_ttl
    local prompt_cache = self.agent_options and self.agent_options.prompt_cache
    if cache_ttl == nil and type(prompt_cache) == "table" then
        cache_ttl = prompt_cache.ttl
    end
    if cache_ttl ~= nil then
        options.cache_ttl = cache_ttl
    end

    -- The guardrail evaluates the messages the host marks guard_content.
    if runtime_options.guardrail ~= nil then
        options.guardrail = runtime_options.guardrail
    end

    if self.trait_loading == "append" then
        options.expect_tool_additions = true
    end

    local system_messages = {}
    local function view_of(conversation_messages: {any}): any
        local system_text, messages, late_tools = trait_view(self, conversation_messages, dynamic_prompt or "")
        local system_message = system_messages[system_text]
        if not system_message then
            system_message = { role = prompt.ROLE.SYSTEM, content = { prompt.text(system_text) } }
            system_messages[system_text] = system_message
        end
        return { system_message = system_message, messages = messages, late_tools = late_tools }
    end

    local function build_messages(system_message, conversation_messages)
        -- Get ongoing conversation messages (no clone needed)
        local final_message_count = 2 + #conversation_messages + (memory_prompt and 1 or 0)
        local final_messages = table.create(final_message_count, 0)

        -- Prepend system message with cache marker
        table.insert(final_messages, system_message)
        table.insert(final_messages, { role = prompt.ROLE.CACHE_MARKER, marker_id = self.id })

        -- Rolling cache breakpoint on the conversation tail. With only the system marker, every
        -- tool-loop turn re-bills the whole accumulated conversation at the full input price; a
        -- marker after the newest user/tool-result message lets the next turn read everything up to
        -- here from cache. Trailing developer and positional notes belong to the turn they follow
        -- (lifecycle messages, turn context), so the marker lands on that turn before them, as it
        -- precedes the memory recall. Providers cap breakpoints (Claude: 4); the mapper keeps
        -- system markers plus the most recent ones.
        local tail_index = #conversation_messages
        while tail_index > 0 and (conversation_messages[tail_index].role == prompt.ROLE.DEVELOPER
            or prompt.is_positional_note(conversation_messages[tail_index])) do
            tail_index = tail_index - 1
        end
        local tail = conversation_messages[tail_index]
        if not (tail and tail.role ~= prompt.ROLE.ASSISTANT and tail.role ~= prompt.ROLE.FUNCTION_CALL
            and tail.role ~= prompt.ROLE.CACHE_MARKER and tail.role ~= prompt.ROLE.SYSTEM) then
            tail_index = -1
        end

        -- Add ongoing conversation
        for index, msg in ipairs(conversation_messages) do
            table.insert(final_messages, msg)
            if index == tail_index then
                table.insert(final_messages, { role = prompt.ROLE.CACHE_MARKER, marker_id = "conversation_tail" })
            end
        end

        -- The recall note follows the conversation, where the host persists it
        if memory_prompt then
            table.insert(final_messages, memory_prompt)
        end

        return final_messages
    end
    -- The fingerprint describes the request actually sent, so a checkpoint
    -- replacement history recomputes it before its blocks are judged.
    local function fingerprint_of(view: any): (string?, any)
        local projected = { view.system_message }
        for _, message in ipairs(view.messages) do table.insert(projected, message) end
        local tools = options.tools
        if view.late_tools and tools then
            tools = {}
            for _, tool in ipairs(options.tools) do
                if not view.late_tools[tool.name] then
                    table.insert(tools, tool)
                end
            end
        end
        local text, failure = canonical.try_encode(prefix_projection(projected, tools))
        local digest = nil
        if text then
            digest, failure = hash.sha256(text)
        end
        if not digest then
            return nil, output.errors.generate():kind(output.ERROR_TYPE.INVALID_REQUEST)
                :message("Prefix fingerprint failed: " .. tostring(failure)):build()
        end
        return digest, nil
    end

    local view = view_of(prompt_builder:get_messages())
    local fingerprint, fingerprint_err = fingerprint_of(view)
    if not fingerprint then
        return nil, fingerprint_err
    end

    -- Thinking blocks are bound to the prefix they were produced under. With
    -- drop_stale_thinking the request carries only blocks the host's rows mark
    -- with the current fingerprint (or that the host predicate accepts); the
    -- host's message tables keep theirs.
    local function current_thinking(messages: {any}): ({any}?, any)
        if not runtime_options.drop_stale_thinking then
            return messages, nil
        end
        local is_current = runtime_options.thinking_is_current
        local working = prompt.new(messages)
        -- Stripping and marking read the same verdict, so a host predicate decides
        -- each message once.
        local verdicts = {}
        local function current(msg)
            if verdicts[msg] == nil then
                if is_current then
                    verdicts[msg] = is_current(msg, fingerprint) == true
                else
                    verdicts[msg] = type(msg.metadata) == "table"
                        and msg.metadata.prefix_fingerprint == fingerprint
                end
            end
            return verdicts[msg]
        end
        local _, strip_err = working:drop_stale_thinking(current)
        if strip_err then
            return nil, output.errors.generate():kind(output.ERROR_TYPE.INVALID_REQUEST)
                :message(tostring(strip_err)):build()
        end
        working:mark_stale_thinking(current)
        return working:get_messages(), nil
    end

    local current, thinking_err = current_thinking(view.messages)
    if not current then
        return nil, thinking_err
    end
    local final_messages = build_messages(view.system_message, current)
    if runtime_options.checkpoint then
        options.checkpoint = {
            token_threshold = runtime_options.checkpoint.token_threshold,
            compact = function(info)
                local replacement, compact_err = runtime_options.checkpoint.compact(info)
                if not replacement then return nil, compact_err end
                local replacement_view = view_of(replacement:get_messages())
                local replacement_fingerprint, replacement_err = fingerprint_of(replacement_view)
                if not replacement_fingerprint then return nil, replacement_err end
                fingerprint = replacement_fingerprint
                local retained, retained_err = current_thinking(replacement_view.messages)
                if not retained then return nil, retained_err end
                return build_messages(replacement_view.system_message, retained)
            end,
        }
    end

    if runtime_options.stream_target then
        options.stream = runtime_options.stream_target
    end

    -- Closing this channel cancels the in-flight model call.
    if runtime_options.cancel then
        options.cancel = runtime_options.cancel
    end

    --if has_tools_with_schemas(self.tools) then
    --    options.tools = extract_tool_schemas_for_llm(self.tools)
    --
    --    -- DEBUG: Print tools being sent to LLM
    --    print("=== TOOLS SENT TO LLM ===")
    --    for i, tool in ipairs(options.tools) do
    --        print(string.format("Tool %d: %s", i, tool.name))
    --        print("  Description:", tool.description or "nil")
    --        print("  Registry ID:", tool.registry_id or "nil")
    --        if tool.meta then
    --            local meta_keys = {}
    --            for k, _ in pairs(tool.meta) do
    --                table.insert(meta_keys, k)
    --            end
    --            print("  Meta keys:", table.concat(meta_keys, ", "))
    --            print("  Meta content:", json.encode(tool.meta))
    --        else
    --            print("  Meta: nil")
    --        end
    --        print("  Schema present:", tool.schema and "yes" or "no")
    --        print("---")
    --    end
    --    print("=== END TOOLS DEBUG ===")
    --end


    local context_notes = memory_prompt and { memory_prompt } or nil

    if runtime_options.stop_check and runtime_options.stop_check() then
        return { stopped = true, memory_recall_error = memory_recall_error }, nil
    end

    if runtime_options.checkpoint and not (llm_instance.ERROR_TYPE and llm_instance.ERROR_TYPE.CONTEXT_WINDOW) then
        return nil, output.errors.generate():kind(output.ERROR_TYPE.INVALID_REQUEST)
            :message("Checkpoint callbacks require an LLM with context admission support"):build()
    end

    -- The llm package that applies a guardrail is the one whose prompt marks guarded messages.
    if runtime_options.guardrail ~= nil and type(get_prompt().is_guarded) ~= "function" then
        return nil, output.errors.generate():kind(output.ERROR_TYPE.INVALID_REQUEST)
            :message("A guardrail requires an LLM with guardrail support"):build()
    end

    local result, err, details = llm_instance.generate(final_messages, options)
    if err then
        if memory_recall_error then
            return { memory_recall_error = memory_recall_error }, err, details
        end
        return nil, err, details
    end

    if result.finish_reason == output.FINISH_REASON.CANCELLED then
        return {
            stopped = true,
            result = result.result,
            finish_reason = result.finish_reason,
            memory_recall_error = memory_recall_error,
            context_notes = context_notes,
            prefix_fingerprint = fingerprint
        }, nil
    end

    local response = {
        result = result.content or result.result,
        tokens = result.tokens,
        finish_reason = result.finish_reason,
        metadata = result.metadata,
        route_pin = route_pin(runtime_options.route, result.metadata),
        memory_recall_error = memory_recall_error,
        context_notes = context_notes,
        prefix_fingerprint = fingerprint
    }

    if output.detect_truncation(result) then
        response.truncated = true
        -- Incomplete calls remain non-executable. Hosts need the cause, however,
        -- to distinguish a tool retry from an empty no-tool response.
        response.truncation_reason = result.tool_calls and #result.tool_calls > 0
            and "tool_calls" or "empty_output"
        if response.truncation_reason == "tool_calls" and type(response.metadata) == "table" then
            thinking.discard_calls(response.metadata, response.result)
        end
        return response
    end

    if memory_ids then
        response.memory_recall = {
            memory_ids = memory_ids,
            count = #memory_ids
        }
    end

    if result.tool_calls then
        for _, tool_call in ipairs(result.tool_calls) do
            local tool_info = self.tools[tool_call.name]
            if tool_info and tool_info.context then
                tool_call.context = tool_info.context
                tool_call.registry_id = tool_info.registry_id
            end
        end
        response.tool_calls = result.tool_calls
    end

    if result.tokens then
        self.total_tokens.prompt = self.total_tokens.prompt + (result.tokens.prompt_tokens or 0)
        self.total_tokens.completion = self.total_tokens.completion + (result.tokens.completion_tokens or 0)
        self.total_tokens.thinking = self.total_tokens.thinking + (result.tokens.thinking_tokens or 0)
        self.total_tokens.total = self.total_tokens.prompt + self.total_tokens.completion + self.total_tokens.thinking
    end

    if response.tool_calls and #response.tool_calls > 0 then
        local delegate_calls = {}
        local remaining_tool_calls = {}

        for _, tool_call in ipairs(response.tool_calls) do
            local tool_info = self.tools[tool_call.name]
            if tool_info and tool_info.agent_id and not tool_call.arguments_error then
                local delegate_call = {
                    id = tool_call.id,
                    name = tool_call.name,
                    arguments = tool_call.arguments,
                    registry_id = tool_call.registry_id,
                    context = tool_call.context,
                    provider_metadata = tool_call.provider_metadata,
                    agent_id = tool_info.agent_id
                }

                local agent_base_context = runtime_options.context or {}
                local merged_context = merge_agent_and_context(agent_base_context, tool_info.context)

                merged_context.from_agent_id = self.id
                merged_context.to_agent_id = tool_info.agent_id

                delegate_call.context = merged_context

                table.insert(delegate_calls, delegate_call)
            else
                table.insert(remaining_tool_calls, tool_call)
            end
        end

        if #delegate_calls > 0 then
            response.delegate_calls = delegate_calls
        end

        response.tool_calls = #remaining_tool_calls > 0 and remaining_tool_calls or nil
    end

    return response
end

function agent:get_stats(): table
    return {
        id = self.id,
        name = self.name,
        total_tokens = self.total_tokens
    }
end

return agent
