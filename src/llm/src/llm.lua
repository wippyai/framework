local models = require("models")
local providers = require("providers")
local contract = require("contract")
local security = require("security")
local evaluation = require("evaluation")
local route = require("route")
local fallback = require("fallback")
local output = require("output")
local uuid = require("uuid")
local time = require("time")
local logger = require("logger")
local json = require("json")
local prompt = require("prompt")

type Message = {
    role: string,
    content: any,
    name: string?,
    function_call: table?,
    function_call_id: string?,
    metadata: table?
}

type ToolCall = {
    id: string?,
    name: string,
    arguments: any,
    raw_arguments: string?,
    arguments_error: string?
}

type TokenUsage = {
    prompt_tokens: number?,
    completion_tokens: number?,
    thinking_tokens: number?,
    total_tokens: number?,
    cache_read_input_tokens: number?,
    cache_read_tokens: number?,
    cache_creation_input_tokens: number?,
    cache_write_tokens: number?,
    cache_write_by_ttl: {[string]: number}?,
    context_tokens: number?
}

type UsageRecord = {
    usage_id: string
}

type GenerateResponse = {
    result: any,
    tokens: TokenUsage,
    finish_reason: string?,
    metadata: table?,
    tool_calls: {ToolCall}?,
    usage_record: UsageRecord?
}

type EmbedResponse = {
    result: {number} | {{number}},
    model: string?,
    tokens: TokenUsage,
    finish_reason: string?,
    metadata: table?,
    usage_record: UsageRecord?
}

type EvaluationSlot = {
    type: "choice" | "predicate" | "score",
    instructions: string | table,
    domain: any?
}

type EvaluationQuestions = { [string]: EvaluationSlot }

type ChoiceReading = {
    type: "choice",
    choice: string,
    probabilities: { [string]: number },
    confidence: number?
}

type PredicateReading = {
    type: "predicate",
    probability: number
}

type ScoreReading = {
    type: "score",
    score: number,
    level: number,
    probabilities: {number},
    confidence: number?
}

type EvaluationReading = ChoiceReading | PredicateReading | ScoreReading

type EvaluationResponse = {
    result: { [string]: EvaluationReading },
    tokens: table?,
    metadata: table?,
    usage_record: table?
}

type StatusResponse = {
    available: boolean?,
    latency: number?,
    model: string?
}

type ProviderRef = {
    id: string,
    provider_model: string?,
    context: table?,
    thinking: "adaptive" | "budget" | "none" | "always" | nil,
    sampling: boolean?,
    forced_tool_choice: boolean?,
    structured_output: "native" | "tool" | nil,
    deferred_tools: boolean?,
    options: table?,
    priority: number?
}

type ModelCard = {
    id: string,
    name: string,
    title: string,
    description: string,
    capabilities: {string},
    class: {string},
    priority: number,
    max_tokens: number,
    output_tokens: number,
    pricing: table,
    metadata: table,
    providers: {ProviderRef},
    dimensions: number?,
    fallback: {string}?,
    fallback_on: {string}?,
    candidates: {ModelCard}?
}

type ModelClass = {
    id: string,
    name: string?,
    title: string?,
    description: string?
}


type GenerateOptions = {
    model: string,
    provider_id: string?,
    user: string?,
    tools: table?,
    tool_choice: any?,
    stream: boolean?,
    temperature: number?,
    max_tokens: number?,
    fallback: any?,
    route: table?,
    deadline_ms: number?,
    cache_ttl: string?,
    prepare_request: ((table) -> (table?, error?))?
}

type EmbedOptions = {
    model: string,
    provider_id: string?,
    user: string?,
    dimensions: number?
}

type EvaluationOptions = {
    model: string,
    provider_id: string?,
    user: string?,
    timeout: number | string?,
    retry: table?
}

type StatusOptions = {
    model: string,
    provider_id: string?,
    user: string?
}

type TrackingOptions = {
    timestamp: number?,
    metadata: table?
}

type FailureEntry = {
    model: string,
    provider_id?: string,
    provider_model?: string,
    error_type?: string,
    message?: string,
    skipped?: boolean
}

type PromptInput = string | {Message} | table


local llm = {}

-- Contract constants
local USAGE_TRACKER_CONTRACT = "wippy.llm:usage_tracker"
local MODEL_RESOLVER_CONTRACT = "wippy.llm:model_resolver"
local CALL_OPTIONS = fallback.set_of({ "fallback", "route", "deadline_ms", "checkpoint", "prepare_request" })

-- Dependency injection fields
llm._models = nil
llm._providers = nil
llm._usage_tracker = nil
llm._model_resolver = nil
llm._clock = nil

---------------------------
-- Internal Helper Functions
---------------------------

-- Optional model/provider resolver contract. When a binding exists it is tried
-- before the built-in registry-backed discovery; with no contract or no default
-- binding this returns nil and resolution is unchanged. Any other failure to get
-- the contract or open its binding, such as a permission refusal, is returned.
local function get_model_resolver(): (any?, error?)
    if llm._model_resolver then
        return llm._model_resolver
    end

    local resolver_contract, err = contract.get(MODEL_RESOLVER_CONTRACT)
    if err then
        if errors.is(err, errors.NOT_FOUND) then
            return nil
        end
        return nil, err
    end
    if not resolver_contract then
        return nil
    end

    local instance, open_err = resolver_contract:open()
    if open_err then
        if errors.is(open_err, errors.NOT_FOUND) then
            return nil
        end
        return nil, open_err
    end
    if instance then
        llm._model_resolver = instance
    end
    return instance
end

local function native_error(err: any, kind: string, retryable: boolean?): error?
    if type(err) == "string" then
        return errors.new({ kind = kind, retryable = retryable, message = err })
    end
    return err
end

-- Cached input under the contract names, falling back to provider-specific names.
local function cached_input_tokens(tokens: TokenUsage): (number, number)
    local read = tokens.cache_read_input_tokens or tokens.cache_read_tokens or 0
    local write = tokens.cache_creation_input_tokens or tokens.cache_write_tokens or 0
    return read, write
end

local function current_ms(): number
    local clock: any = llm._clock
    if clock then
        return clock()
    end

    return math.floor(time.now():unix_nano() / 1000000)
end

-- Smart model resolution: name → class → error, plus "class:abc" syntax.
-- An optional resolver contract takes precedence when bound; if it returns no
-- card, resolution falls back to the built-in discovery below; when discovery
-- finds nothing, a NotFound or Unavailable error of the resolver supplies the
-- message, and details.resolver_kind is the kind of any error it ended in.
local function resolve_model_cards(model_identifier: string): ({ModelCard}?, error?, boolean?)
    local resolver, resolver_err = get_model_resolver()
    if resolver_err then
        return nil, resolver_err
    end
    local refusal: string? = nil
    local resolver_kind: string? = nil
    if resolver then
        local card, resolve_err = resolver:resolve({ model = model_identifier })
        if card and not resolve_err then
            -- A bound resolver owns its selection; do not append registry models.
            if type(card.candidates) == "table" and #card.candidates > 0 then
                return card.candidates, nil, true
            end
            return { card :: ModelCard }
        end
        -- The text of every other kind is a diagnostic: a text answer and a raised
        -- error cross the contract as Internal.
        if resolve_err and type(resolve_err) ~= "string" then
            resolver_kind = resolve_err:kind()
            if resolver_kind == errors.NOT_FOUND or resolver_kind == errors.UNAVAILABLE then
                refusal = resolve_err:message()
            end
        end
    end

    local models_module = llm._models or models

    -- Check for explicit class syntax "class:abc"
    local class_name = model_identifier:match("^class:(.+)")
    if class_name then
        local class_models, err = models_module.get_by_class(class_name)
        if err then
            return nil, native_error(err, errors.INTERNAL, false)
        end
        if class_models and #class_models > 0 then
            return class_models, nil, true
        end
        return nil, errors.new({ kind = errors.NOT_FOUND, retryable = false,
            message = refusal or ("No models found for class: " .. class_name),
            details = { error_type = output.ERROR_TYPE.MODEL_ERROR, model = model_identifier,
                resolver_kind = resolver_kind } })
    end

    -- Try as model name first
    local model_card, err = models_module.get_by_name(model_identifier)
    if model_card then
        return { model_card :: ModelCard }
    end
    if err and type(err) ~= "string" then
        return nil, err
    end

    -- Try as class name
    local class_models, class_err = models_module.get_by_class(model_identifier)
    if not class_err and class_models and #class_models > 0 then
        return class_models, nil, true
    end
    if class_err and type(class_err) ~= "string" then
        return nil, class_err
    end

    return nil, errors.new({ kind = errors.NOT_FOUND, retryable = false,
        message = refusal or ("Model or class not found: " .. model_identifier),
        details = { error_type = output.ERROR_TYPE.MODEL_ERROR, model = model_identifier,
            resolver_kind = resolver_kind } })
end

function llm.resolve_model(model_identifier: string): (ModelCard?, error?)
    local cards, err = resolve_model_cards(model_identifier)
    if not cards then
        return nil, err
    end
    return cards[1]
end

-- Convert prompt input to messages array in contract format
local function prepare_messages(prompt_input)
    if type(prompt_input) == "table" and prompt_input.build and type(prompt_input.build) == "function" then
        local prompt_result = prompt_input:build()
        return prompt_result.messages
    elseif type(prompt_input) == "table" and prompt_input.messages then
        return prompt_input.messages
    elseif type(prompt_input) == "table" and prompt_input.get_messages and type(prompt_input.get_messages) == "function" then
        return prompt_input:get_messages()
    elseif type(prompt_input) == "table" and #prompt_input > 0 then
        return prompt_input
    elseif type(prompt_input) == "string" then
        return {
            {
                role = "user",
                content = { { type = "text", text = prompt_input } }
            }
        }
    else
        return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "Invalid prompt input format" })
    end
end

-- Normalize contract response to LLM format
local function normalize_response(raw_result)
    if not raw_result then
        return nil
    end

    local tokens = (raw_result.tokens or {}) :: TokenUsage
    local cache_read, cache_write = cached_input_tokens(tokens)
    tokens.context_tokens = (tokens.prompt_tokens or 0) + cache_read + cache_write

    local normalized = {
        tokens = tokens,
        finish_reason = raw_result.finish_reason,
        metadata = raw_result.metadata or {}
    }

    if raw_result.result then
        if type(raw_result.result) == "table" then
            if raw_result.result.content ~= nil then
                -- Generation response with content + tool_calls
                normalized.result = raw_result.result.content  -- Use 'result' not 'content'
                normalized.tool_calls = raw_result.result.tool_calls or {}
            elseif raw_result.result.data then
                -- Structured output response
                normalized.result = raw_result.result.data  -- Use 'result' not 'content'
            elseif raw_result.result.embeddings then
                -- Embeddings response
                normalized.result = raw_result.result.embeddings
            elseif raw_result.result.readings then
                -- Evaluation response: one reading per declared slot
                normalized.result = raw_result.result.readings
            else
                normalized.result = raw_result.result
            end
        else
            normalized.result = raw_result.result
        end
    elseif raw_result.content then
        -- Direct content field (fallback)
        normalized.result = raw_result.content
        normalized.tool_calls = raw_result.tool_calls or {}
    elseif raw_result.data then
        -- Direct data field (fallback)
        normalized.result = raw_result.data
    elseif raw_result.embeddings then
        -- Direct embeddings field (fallback)
        normalized.result = raw_result.embeddings
    end

    return normalized
end

-- Optional usage tracker contract, cached once opened. With no contract or no default binding
-- this returns nil and usage is not tracked. Any other failure to get the contract or open its
-- binding, such as a permission refusal, is returned.
local function get_usage_tracker(): (any?, error?)
    if llm._usage_tracker then
        return llm._usage_tracker
    end

    local tracker_contract, err = contract.get(USAGE_TRACKER_CONTRACT)
    if err then
        if errors.is(err, errors.NOT_FOUND) then
            return nil
        end
        return nil, err
    end
    if not tracker_contract then
        return nil
    end

    local instance, open_err = tracker_contract:open()
    if open_err then
        if errors.is(open_err, errors.NOT_FOUND) then
            return nil
        end
        return nil, open_err
    end
    if instance then
        llm._usage_tracker = instance
    end
    return instance
end

-- Returns a shallow copy of the caller's options with the actor id set as
-- `user`. The caller's table is never written to.
local function options_for_actor(options)
    local copy = {}
    for k, v in pairs(options) do
        copy[k] = v
    end

    local actor = security.actor()
    if actor then
        copy.user = actor:id()
    end

    return copy
end

-- Merge provider options into contract arguments
local function merge_provider_options(contract_args, provider_info)
    if provider_info and provider_info.options then
        for k, v in pairs(provider_info.options) do
            if k == "tools" or k == "tool_choice" or k == "stream" then
                contract_args[k] = v
            elseif k ~= "timeout" or v ~= "" then
                contract_args.options[k] = v
            end
        end
    end
    if provider_info and provider_info.id then
        contract_args._provider_id = provider_info.id
    end
end

local function provider_open_context(provider_info)
    local merged = {}
    if provider_info and type(provider_info.context) == "table" then
        for k, v in pairs(provider_info.context) do
            if k ~= "timeout" or v ~= "" then merged[k] = v end
        end
    end
    if provider_info and type(provider_info.options) == "table" then
        for k, v in pairs(provider_info.options) do
            if k ~= "timeout" or v ~= "" then merged[k] = v end
        end
    end
    return merged
end

local function open_provider(providers_module, provider_info, context)
    local instance, err = providers_module.open(provider_info.id, context or provider_open_context(provider_info))
    if instance then
        return instance
    end

    local message = "Failed to open provider: " .. tostring(err or "unknown error")
    if type(err) == "string" or err == nil then
        return nil, errors.new({ kind = errors.INTERNAL, retryable = false, message = message })
    end
    return nil, errors.new({
        message = message,
        kind = err:kind(),
        retryable = err:retryable(),
        details = err:details()
    })
end

-- Merge user options into contract arguments. On resolved-model calls the
-- model_profile (what the configured model accepts on the wire) comes only from
-- the model's provider options, so callers exclude it here.
local function merge_user_options(contract_args, user_options, exclude_keys)
    exclude_keys = exclude_keys or {}

    for k, v in pairs(user_options) do
        local should_exclude = CALL_OPTIONS[k] == true
        for _, exclude_key in ipairs(exclude_keys) do
            if k == exclude_key then
                should_exclude = true
                break
            end
        end

        if not should_exclude and (k ~= "timeout" or v ~= "") then
            if k == "tools" or k == "tool_choice" or k == "stream" then
                contract_args[k] = v
            else
                contract_args.options[k] = v
            end
        end
    end
end

local function hoist_transport_options(contract_args)
    local opts = contract_args.options
    if type(opts) ~= "table" then return end
    if opts.timeout ~= nil then
        contract_args.timeout = opts.timeout
        opts.timeout = nil
    end
    if opts.retry ~= nil then
        contract_args.retry = opts.retry
        opts.retry = nil
    end
end

---------------------------
-- Constants (Backward Compatibility)
---------------------------

llm.CAPABILITY = {
    GENERATE = "generate",
    TOOL_USE = "tool_use",
    STRUCTURED_OUTPUT = "structured_output",
    EMBED = "embed",
    EVALUATE = "evaluate",
    THINKING = "thinking",
    VISION = "vision",
    CACHING = "caching"
}

llm.ERROR_TYPE = output.ERROR_TYPE

llm.FINISH_REASON = {
    STOP = "stop",
    LENGTH = "length",
    CONTENT_FILTER = "filtered",
    TOOL_CALL = "tool_call",
    ERROR = "error"
}

---------------------------
-- Public API Methods
---------------------------

local function output_limit(card: any): number?
    if type(card) ~= "table" then
        return nil
    end
    local limit = tonumber(card.output_tokens)
    if limit ~= nil and limit > 0 then
        return limit
    end
    return nil
end

local function cache_ttl_error(cache_ttl: any): error?
    if cache_ttl == nil or (type(cache_ttl) == "string" and cache_ttl ~= "") then
        return nil
    end
    return errors.new({ kind = errors.INVALID, retryable = false,
        message = "cache_ttl must be a non-empty string such as \"1h\", got " .. tostring(cache_ttl) })
end

local function prepare_route(contract_args, provider_info: any, options, providers_module, card: any?)
    local legacy_reasoning_flag, flag_err = providers_module.driver_declares_legacy_reasoning_flag(provider_info.id)
    if flag_err then
        return nil, native_error(flag_err, errors.INTERNAL, false)
    end
    local accepts, err = route.accepts(provider_info :: table, options,
        options.provider_id and "direct" or "resolved", legacy_reasoning_flag :: boolean?)
    if not accepts then return nil, errors.new({ kind = errors.INVALID, retryable = false, message = err }) end
    contract_args.accepts = accepts
    contract_args.options = route.clean_options(contract_args.options)
    local ttl_err = cache_ttl_error(contract_args.options.cache_ttl)
    if ttl_err then
        return nil, ttl_err
    end
    -- A call's guardrail needs a route whose driver applies it.
    if contract_args.options.guardrail ~= nil then
        local applies, applies_err = providers_module.driver_applies_guardrail(provider_info.id)
        if applies_err then
            return nil, native_error(applies_err, errors.INTERNAL, false)
        end
        if not applies then
            return nil, errors.new({ kind = errors.INVALID, retryable = false,
                message = "route " .. tostring(provider_info.id)
                    .. " cannot apply options.guardrail: its driver declares no guardrail support" })
        end
    end
    local strict = contract_args.options.strict == true
    contract_args.options.strict = nil
    contract_args._strict = strict
    local adjusted: { [string]: any } = {}
    local function remove(key)
        local value = contract_args.options[key]
        if value ~= nil then
            adjusted[key] = { requested = value }
            contract_args.options[key] = nil
        end
    end
    if accepts.sampling == false then
        remove("temperature")
        remove("top_p")
        remove("top_k")
    end
    if accepts.thinking == "none" and (contract_args.options.thinking_effort or 0) > 0 then
        remove("thinking_effort")
    end

    local policy, policy_err = providers_module.driver_output_policy(provider_info.id)
    if policy_err then
        return nil, native_error(policy_err, errors.INTERNAL, false)
    end
    local requested = tonumber(contract_args.options.max_tokens)
    local plan = route.plan_output(requested, contract_args.options.thinking_effort,
        policy and (accepts.thinking or policy.thinking), policy and policy.default_max_tokens, output_limit(card))
    if plan.max_tokens ~= requested then
        contract_args.options.max_tokens = plan.max_tokens
        if requested ~= nil then
            adjusted.max_tokens = { requested = requested, sent = plan.max_tokens }
        end
    end
    if plan.dropped_thinking then
        remove("thinking_effort")
    end
    contract_args.options.thinking_budget_tokens = plan.budget
    if plan.budget ~= plan.wanted_budget then
        adjusted.thinking_budget = { requested = plan.wanted_budget, sent = plan.budget }
    end

    local strict_err = route.strict_error(tostring(provider_info.id), strict, adjusted)
    if strict_err then return nil, errors.new({ kind = errors.INVALID, retryable = false, message = strict_err }) end

    return adjusted, nil
end

-- The forced tool choice rule is provider-agnostic: a route declaring
-- forced_tool_choice = false rejects a caller tool_choice of "any" or a tool
-- name, unless the caller permits sending it as "auto" instead. Only
-- llm.generate takes a caller tool_choice; structured output always forces
-- its own extraction tool internally.
local function apply_forced_tool_choice(contract_args): (table?, error?)
    local accepts = contract_args.accepts
    if not accepts or accepts.forced_tool_choice ~= false then return nil, nil end
    if not contract_args.tools or #contract_args.tools == 0 then return nil, nil end
    local choice = contract_args.tool_choice
    if choice == nil or choice == "auto" or choice == "none" then return nil, nil end

    if contract_args.options.tool_choice_fallback == "auto" then
        contract_args.tool_choice = "auto"
        return { requested = choice, sent = "auto" }, nil
    end

    return nil, errors.new({ kind = errors.INVALID, retryable = false,
        message = "Model does not accept a forced tool choice (forced_tool_choice = false): tool_choice '"
            .. tostring(choice) .. "' needs tool_choice_fallback = \"auto\" from a caller that enforces tool use itself" })
end

local function merge_adjustments(raw_result, adjusted)
    if not raw_result or next(adjusted) == nil then return end
    raw_result.metadata = raw_result.metadata or {}
    local merged = raw_result.metadata.adjusted or {}
    for key, value in pairs(adjusted) do
        if merged[key] then
            merged[key].requested = value.requested
        else
            merged[key] = value
        end
    end
    raw_result.metadata.adjusted = merged
end

-- Reports the "any" / named tool_choice a route could not honor, sent as
-- "auto" instead, the same shape merge_adjustments gives metadata.adjusted.
local function merge_tool_choice(raw_result, tool_choice)
    if not raw_result or not tool_choice then return end
    raw_result.metadata = raw_result.metadata or {}
    raw_result.metadata.tool_choice = tool_choice
end

-- Forwards every relayed stream chunk to the caller's target and keeps the text.
local function forward_chunk(target, chunk, partial)
    process.send(target.reply_to, target.topic, chunk)
    if type(chunk) == "table" and chunk.type == output.TYPE.CONTENT and type(chunk.content) == "string" then
        table.insert(partial, chunk.content)
    end
end

-- Calls the provider with an interruptible in-flight request: closing (or sending on)
-- `cancel` cancels the provider call, which aborts its HTTP request. A streamed call
-- is relayed through this process so the text produced before cancellation is known.
-- Returns raw_result, err, or nil, nil, partial_text when cancelled.
local function generate_cancellable(provider_instance, contract_args, cancel)
    if not channel.select({ cancel:case_receive(), default = true }).default then
        return nil, nil, ""
    end
    local target = contract_args.stream
    local relay = nil
    if type(target) == "table" and target.reply_to then
        local topic, id_err = uuid.v7()
        if not topic then
            return nil, errors.new({ message = "Failed to create stream relay topic: " .. tostring(id_err),
                kind = errors.INTERNAL })
        end
        relay = process.listen("llm.stream." .. topic)
        local relayed = {}
        for key, value in pairs(target) do relayed[key] = value end
        relayed.reply_to = process.pid()
        relayed.topic = "llm.stream." .. topic
        contract_args.stream = relayed
    end

    local future, start_err = provider_instance:generate_async(contract_args)
    if not future then
        if relay then process.unlisten(relay); contract_args.stream = target end
        return nil, start_err
    end

    local partial = {}
    local response = future:response()
    local cases = { response:case_receive(), cancel:case_receive() }
    if relay then table.insert(cases, relay:case_receive()) end
    while true do
        local selected = channel.select(cases)
        if relay and selected.channel == relay then
            forward_chunk(target, selected.value, partial)
        elseif selected.channel == cancel then
            future:cancel()
            if relay then process.unlisten(relay); contract_args.stream = target end
            return nil, nil, table.concat(partial)
        else
            break
        end
    end

    if relay then
        -- The provider sends its chunks before it returns; take the ones queued behind the result.
        while true do
            local queued = channel.select({ relay:case_receive(), default = true })
            if queued.default then break end
            forward_chunk(target, queued.value, partial)
        end
        process.unlisten(relay)
        contract_args.stream = target
    end

    local payload, err = future:result()
    if err then return nil, err end
    return payload and payload:data() or nil
end

local function invoke_generate(provider_instance, contract_args, cancel)
    if cancel then
        return generate_cancellable(provider_instance, contract_args, cancel)
    end
    return (provider_instance as any):generate(contract_args)
end

local function cancelled_response(partial: string): GenerateResponse
    return {
        result = partial,
        tool_calls = {},
        finish_reason = output.FINISH_REASON.CANCELLED,
        metadata = {}
    } :: GenerateResponse
end

local function call_deadline(options): number?
    local budget: number = tonumber(options.deadline_ms) or 0
    if budget <= 0 then
        return nil
    end

    return current_ms() + budget
end

local function stream_target(contract_args): any?
    local stream = contract_args.stream
    if type(stream) == "table" and stream.reply_to ~= nil then
        return stream
    end

    return nil
end

local function emit_deferred_error(stream: any?, details: any?)
    if stream == nil or details == nil or details.deferred_error_type == nil then
        return
    end

    local streamer = output.streamer(tostring(stream.reply_to), tostring(stream.topic), stream.buffer_size or 10)
    if streamer then
        streamer:send_error(tostring(details.deferred_error_type), tostring(details.deferred_error_message or ""), nil)
    end
end

local function log_failure(options, message: string)
    logger:named("llm"):error("llm call failed", {
        model = options.model,
        provider = options.provider_id,
        error = message
    })
end

local function card_name(card: any): string
    return tostring(card.name or card.id)
end

local function declares_capability(card: any, capability: string): boolean
    if type(card.capabilities) ~= "table" then
        return false
    end

    for _, declared in ipairs(card.capabilities) do
        if declared == capability then
            return true
        end
    end

    return false
end

-- Project supported media parts without their transport payload. Preserve text
-- sources, captions and other fields; only binary data and resource references
-- are excluded. The outgoing content is never modified.
local function admission_content(content)
    if type(content) ~= "table" or #content == 0 then return content, 0 end
    local projected, unestimated = nil, 0
    for index, part in pairs(content) do
        local source = type(part) == "table" and part.source
        local source_field = nil
        if type(part) == "table" and (part.type == prompt.CONTENT_TYPE.IMAGE or part.type == prompt.CONTENT_TYPE.DOCUMENT)
            and type(source) == "table" then
            if source.type == "base64" then source_field = "data"
            elseif source.type == "url" then source_field = "url" end
        end
        local replacement = nil
        if source_field then
            local copy, source_copy = {}, {}
            for key, value in pairs(part) do copy[key] = value end
            for key, value in pairs(source) do
                if key ~= source_field then source_copy[key] = value end
            end
            copy.source = source_copy
            replacement = copy
        elseif type(part) == "table" and (part.type == "input_image" or part.type == "input_file") then
            -- These native content parts are also accepted by the provider
            -- mapper. Their references/data are not ordinary text either.
            local copy = {}
            for key, value in pairs(part) do
                if key ~= "image_url" and key ~= "file_data" and key ~= "file_id" and key ~= "file_url" then
                    copy[key] = value
                end
            end
            replacement = copy
        end
        if replacement then
            if not projected then
                projected = {}
                for key, value in pairs(content) do projected[key] = value end
            end
            projected[index] = replacement
            unestimated = unestimated + 1
        end
    end
    return projected or content, unestimated
end

-- Text and request structure use the existing four-bytes-per-token heuristic.
-- Media costs are provider/model dependent and remain explicitly unestimated;
-- providers retain their own validation and context limits.
local function estimate_prompt(contract_args)
    local messages = nil
    local unestimated_media_parts = 0
    if contract_args.messages then
        messages = {}
        for _, message in ipairs(contract_args.messages) do
            if message.role ~= prompt.ROLE.CACHE_MARKER then
                local content, media_parts = message.content, 0
                -- Tool results are serialized data, even when that data looks
                -- like an image part. Only message content is multimodal.
                if message.role ~= prompt.ROLE.FUNCTION_RESULT and message.role ~= prompt.ROLE.FUNCTION_CALL then
                    content, media_parts = admission_content(message.content)
                end
                local input = message
                if message.metadata ~= nil or content ~= message.content then
                    input = {}
                    for key, value in pairs(message) do
                        if key ~= "metadata" then input[key] = value end
                    end
                    input.content = content
                    if type(message.metadata) == "table" and message.metadata.thinking_blocks then
                        input.metadata = { thinking_blocks = message.metadata.thinking_blocks }
                    end
                end
                unestimated_media_parts = unestimated_media_parts + media_parts
                table.insert(messages, input)
            end
        end
    end
    local encoded, err = json.encode({
        messages = messages,
        tools = contract_args.tools,
        schema = contract_args.schema,
        input = contract_args.input,
        state = contract_args.state,
        questions = contract_args.questions,
    })
    if not encoded then return nil, err end
    return math.ceil(#encoded / 4), nil, unestimated_media_parts
end

local function rejected_usage(raw_result, contract_args, candidate, options, details)
    local estimated, estimate_err, media_parts = estimate_prompt(contract_args)
    if not estimated then return nil, estimate_err end
    local metadata = {}
    for key, value in pairs(options.metadata or {}) do metadata[key] = value end
    metadata.outcome = "rejected"
    metadata.estimated_prompt_tokens = estimated
    metadata.unestimated_media_parts = media_parts > 0 and media_parts or nil
    metadata.requested_output_tokens = tonumber(contract_args.options.max_tokens)
    metadata.error_type = details and details.error_type
    if metadata.finish_reason == nil then
        metadata.finish_reason = details and details.finish_reason
    end
    local _, err = llm.track_usage(raw_result, candidate.card and card_name(candidate.card) or options.model, {
        context_id = options.context_id, timestamp = options.timestamp, metadata = metadata,
    })
    return true, err
end

local function admit_prompt(contract_args, card, checkpoint)
    if not contract_args.messages then return true end
    local window = card and tonumber(card.max_tokens)
    local threshold = checkpoint and tonumber(checkpoint.token_threshold)
    if not window and not threshold then return true end
    local estimated, err, media_parts = estimate_prompt(contract_args)
    if not estimated then return nil, err end
    local reserved = tonumber(contract_args.options.max_tokens) or 0
    local info = {
        estimated_prompt_tokens = estimated, requested_output_tokens = reserved,
        context_window = window, model = card and card_name(card),
        unestimated_media_parts = media_parts > 0 and media_parts or nil,
    }
    if checkpoint and type(checkpoint.compact) == "function" and (
        (threshold and threshold > 0 and estimated > threshold)
        or (window and window > 0 and estimated + reserved > window)) then
        local replacement, compact_err = checkpoint.compact(info)
        if not replacement then return nil, compact_err or "Checkpoint returned no prompt" end
        local prepared, prepare_err = prepare_messages(replacement)
        if not prepared then return nil, prepare_err end
        contract_args.messages = prepared
        estimated, err, media_parts = estimate_prompt(contract_args)
        if not estimated then return nil, err end
        info.estimated_prompt_tokens = estimated
        info.unestimated_media_parts = media_parts > 0 and media_parts or nil
    end
    if window and window > 0 and estimated + reserved > window then
        info.error_type = output.ERROR_TYPE.CONTEXT_WINDOW
        return nil, "Estimated prompt and output reservation exceed the model context window", info
    end
    return true
end

local function execute(spec, candidate: any, options, deadline_at: number?, providers_module)
    if spec.method == "generate" and options.cancel
        and not channel.select({ options.cancel:case_receive(), default = true }).default then
        return cancelled_response("")
    end
    local route_info = candidate.route
    local open_context = {}

    if not candidate.direct then
        open_context = provider_open_context(route_info)
    end

    if deadline_at ~= nil then
        open_context.deadline_at = deadline_at
    end

    local provider_instance, open_err = open_provider(providers_module, route_info, open_context)
    if not provider_instance then
        return nil, { preflight = true, error = open_err, message = open_err:message() }
    end

    local wire_model = candidate.direct and options.model or route_info.provider_model
    local contract_args = spec.build(wire_model, candidate.card)

    if not candidate.direct then
        -- Provider options first (from the model card), caller options on top.
        merge_provider_options(contract_args, route_info)
    end

    merge_user_options(contract_args, options, candidate.direct and spec.direct_exclude or spec.exclude)
    hoist_transport_options(contract_args)

    if candidate.direct then
        contract_args._provider_id = route_info.id
    end

    local state = nil
    if spec.prepare then
        local prepared, prepare_err = spec.prepare(contract_args, route_info, options, providers_module, candidate.card)
        if prepare_err ~= nil then
            return nil, { preflight = true, error = prepare_err, message = tostring(prepare_err) }
        end
        state = prepared
    end

    local admitted, admission_err, admission_details = admit_prompt(contract_args, candidate.card,
        spec.method == "generate" and options.checkpoint or nil)
    if spec.prompt then spec.prompt.messages = contract_args.messages end
    if not admitted then
        if admission_details then
            local _, usage_err = rejected_usage(nil, contract_args, candidate, options, admission_details)
            if usage_err then admission_err = tostring(admission_err) .. "; usage tracking failed: " .. tostring(usage_err) end
            admission_err = errors.new({ kind = errors.INVALID, retryable = false,
                message = tostring(admission_err), details = admission_details })
        else
            admission_err = native_error(admission_err, errors.INVALID, false)
        end
        return nil, { preflight = admission_details == nil, error = admission_err, message = tostring(admission_err),
            details = admission_details or { error_type = output.ERROR_TYPE.INVALID_REQUEST } }
    end

    -- Each candidate gets fresh contract arguments; the messages table is
    -- shared, which is safe because a contract call hands the driver a copy.
    local raw_result, err, partial
    if spec.method == "generate" then
        raw_result, err, partial = invoke_generate(provider_instance, contract_args, options.cancel)
        if partial ~= nil then return cancelled_response(partial) end
    else
        raw_result, err = (provider_instance as any)[spec.method](provider_instance, contract_args)
    end
    if spec.finish then
        spec.finish(raw_result, state)
    end
    if err then
        err = native_error(err, errors.UNKNOWN)
        local details = fallback.error_details(err)
        local reported = raw_result or (details and details.tokens and { tokens = details.tokens }) or nil
        local _, usage_err = rejected_usage(reported, contract_args, candidate, options, details)
        if usage_err then
            err = errors.new({ kind = err:kind(), retryable = err:retryable(), details = err:details(),
                message = err:message() .. "; usage tracking failed: " .. tostring(usage_err) })
        end
        return nil, { error = err, message = err:message(), details = details, stream = stream_target(contract_args) }
    end

    local normalized = normalize_response(raw_result)
    if not normalized then
        local err = errors.new({ kind = errors.INTERNAL, retryable = false, message = "Failed to normalize provider response" })
        return nil, { error = err, message = err:message() }
    end

    if spec.complete then
        spec.complete(normalized, raw_result, wire_model)
    end

    return normalized
end

-- Calls the caller's provider_id directly: no model resolution, no fallback.
local function call_direct(spec, options)
    if spec.before then
        local before_err = spec.before()
        if before_err then
            return nil, before_err
        end
    end

    local candidate = { route = { id = options.provider_id }, primary = true, direct = true }
    local result, failure = execute(spec, candidate, options, call_deadline(options), llm._providers or providers)
    if result then
        if result.finish_reason == output.FINISH_REASON.CANCELLED then return result end
        local usage_id = llm.track_usage(result, options.model, options)
        if usage_id then
            result.usage_record = { usage_id = usage_id }
        end
        return result
    end

    emit_deferred_error(failure.stream, failure.details)
    log_failure(options, failure.message)
    return nil, failure.error, failure.details
end

local function fallback_references(spec, options, model_card): {string}
    if not spec.model_fallback or options.fallback == false or options.route ~= nil then
        return {}
    end

    if type(options.fallback) == "table" then
        return fallback.string_list(options.fallback) or {}
    end

    return fallback.string_list(model_card.fallback) or {}
end

local function plan(spec, model_card, first_routes: {any}, references: {string}, failures: {FailureEntry}, class_cards)
    local seen: { [string]: boolean } = {}
    seen[card_name(model_card)] = true
    local card = model_card
    local routes = first_routes
    local route_index = 0
    local reference_index = 0
    local class_index = 1
    local produced = 0

    return function(): any?
        while produced < fallback.MAX_CANDIDATES do
            route_index = route_index + 1
            local next_route = routes[route_index]
            if next_route ~= nil then
                produced = produced + 1
                return { card = card, route = next_route, primary = produced == 1 }
            end

            local reference, resolved, resolve_err
            if class_cards and class_index < #class_cards then
                class_index = class_index + 1
                resolved = class_cards[class_index]
                reference = card_name(resolved)
            else
                reference_index = reference_index + 1
                reference = references[reference_index]
                if reference == nil then
                    return nil
                end
                resolved, resolve_err = llm.resolve_model(reference)
            end

            if not resolved then
                local skipped: FailureEntry = { model = reference, skipped = true, message = tostring(resolve_err or "model not found") }
                table.insert(failures, skipped)
            elseif not seen[card_name(resolved)] then
                seen[card_name(resolved)] = true
                local eligible, reason = spec.eligible(resolved)
                if not eligible then
                    local skipped: FailureEntry = { model = card_name(resolved), skipped = true, message = tostring(reason) }
                    table.insert(failures, skipped)
                else
                    card = resolved
                    routes = fallback.ordered_routes(resolved)
                    route_index = 0
                    if #routes == 0 then
                        local skipped: FailureEntry = { model = card_name(resolved), skipped = true, message = "no configured providers" }
                        table.insert(failures, skipped)
                    end
                end
            end
        end
        return nil
    end
end

local function fail_chain(options, failures: {FailureEntry}, last: any?)
    local message = "No usable route for model: " .. tostring(options.model)

    if last ~= nil then
        message = tostring(last.message)
        emit_deferred_error(last.stream, last.details)
    end

    if #failures > 1 then
        message = message .. " (fallback: " .. fallback.summary(failures) .. ")"
    end

    log_failure(options, message)
    if last == nil then
        return nil, errors.new({ kind = errors.INVALID, retryable = false, message = message })
    end
    if #failures <= 1 then
        return nil, last.error, last.details
    end
    return nil, errors.new({
        message = message,
        kind = last.error:kind(),
        retryable = last.error:retryable(),
        details = last.error:details()
    }), last.details
end

local function run_chain(spec, options, model_card, first_routes: {any}, class_cards, initial_skip: string?)
    local providers_module = llm._providers or providers
    local deadline_at = call_deadline(options)
    local fallback_on = fallback.switch_set(model_card.fallback_on)
    local failures: {FailureEntry} = {}
    if initial_skip then
        table.insert(failures, { model = card_name(model_card), skipped = true, message = initial_skip })
    end
    local next_candidate = plan(spec, model_card, first_routes, fallback_references(spec, options, model_card), failures, class_cards)
    local last: any = nil

    while true do
        local candidate = next_candidate()
        if candidate == nil then
            break
        end

        local entry: FailureEntry = {
            model = card_name(candidate.card),
            provider_id = tostring(candidate.route.id)
        }

        if candidate.route.provider_model ~= nil then
            entry.provider_model = tostring(candidate.route.provider_model)
        end

        if not candidate.primary and deadline_at ~= nil
            and deadline_at - current_ms() < fallback.MIN_FALLBACK_BUDGET_MS then
            entry.skipped = true
            entry.message = "call budget exhausted"
            table.insert(failures, entry)
            break
        end

        local result, failure = execute(spec, candidate, options, deadline_at, providers_module)
        if result then
            if result.finish_reason == output.FINISH_REASON.CANCELLED then return result end
            result.metadata.route = {
                model = entry.model,
                provider_id = entry.provider_id,
                provider_model = entry.provider_model
            }
            if #failures > 0 then
                result.metadata.fallbacks = failures
            end

            local usage_id = llm.track_usage(result, entry.model, options)
            if usage_id then
                result.usage_record = { usage_id = usage_id }
            end

            return result
        end

        if failure.preflight then
            if failure.details then
                return nil, failure.error, failure.details
            end
            if candidate.primary and not class_cards then
                -- A primary route the call cannot use fails the call, as before fallback.
                log_failure(options, failure.message)
                return nil, failure.error, failure.details
            end
            entry.skipped = true
            entry.message = failure.message
            table.insert(failures, entry)
        else
            local details = failure.details
            entry.error_type = details and details.error_type or nil
            entry.message = failure.message
            table.insert(failures, entry)
            last = failure
            if not fallback.should_switch(details, candidate.primary, failure.stream ~= nil, fallback_on, class_cards ~= nil) then
                break
            end
        end
    end

    return fail_chain(options, failures, last)
end

local function call_resolved(spec, options)
    local model_card, first_routes
    local class_cards, initial_skip
    if options.route ~= nil then
        local pin = options.route
        if type(pin) ~= "table" or type(pin.model) ~= "string" or pin.model == ""
            or type(pin.provider_id) ~= "string" or pin.provider_id == "" then
            return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "options.route requires model and provider_id" })
        end

        local resolve_err
        model_card, resolve_err = llm.resolve_model(pin.model)
        if not model_card then
            return nil, resolve_err
        end

        local provider_model: string? = nil
        if type(pin.provider_model) == "string" then
            provider_model = tostring(pin.provider_model)
        end

        local pinned = fallback.find_route(model_card, tostring(pin.provider_id), provider_model)
        if not pinned then
            return nil, errors.new({ kind = errors.NOT_FOUND, retryable = false, message = "Route not found: " .. pin.model .. " via " .. pin.provider_id })
        end
        first_routes = { pinned }
    else
        local cards, resolve_err, by_class = resolve_model_cards(options.model :: string)
        if not cards then
            return nil, resolve_err
        end
        model_card = cards[1]
        if by_class and spec.model_fallback and options.fallback ~= false and type(options.fallback) ~= "table" then
            class_cards = cards
        end
    end

    if spec.check then
        local check_err = spec.check(model_card)
        if check_err then
            if not class_cards then
                return nil, errors.new({ kind = errors.INVALID, retryable = false, message = check_err })
            end
            initial_skip = check_err
        end
    end

    if not model_card.providers or #model_card.providers == 0 then
        if not class_cards then
            return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "Model has no configured providers: " .. options.model })
        end
        initial_skip = initial_skip or "no configured providers"
    end
    if initial_skip then
        first_routes = {}
    elseif first_routes == nil then
        first_routes = fallback.ordered_routes(model_card)
        if options.fallback == false then
            first_routes = { first_routes[1] }
        end
    end
    if #first_routes == 0 then
        if not class_cards then
            return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "Model has no configured providers: " .. options.model })
        end
        initial_skip = initial_skip or "no configured providers"
    end

    if spec.before then
        local before_err = spec.before()
        if before_err then
            return nil, before_err
        end
    end

    return run_chain(spec, options, model_card, first_routes, class_cards, initial_skip)
end

local function always_eligible(_card): (boolean, string?)
    return true, nil
end

local function prepare_route_facts(contract_args, provider_info, options, providers_module, card)
    local adjusted, route_err = prepare_route(contract_args, provider_info, options, providers_module, card)
    if not adjusted then
        return nil, route_err
    end

    return { adjusted = adjusted }, nil
end

local function call(spec, options)
    if options.provider_id then
        -- A direct call bypasses the catalog, so a pin on a catalog route is a caller bug.
        if options.route ~= nil then
            return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "options.route cannot be combined with provider_id" })
        end
        return call_direct(spec, options)
    end

    return call_resolved(spec, options)
end

function llm.generate(prompt_input, options)
    if options and options.prepare_request ~= nil and type(options.prepare_request) ~= "function" then
        return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "prepare_request must be a function" })
    end
    if not options or type(options.model) ~= "string" or options.model == "" then
        return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "Model is required in options" })
    end

    local ttl_err = cache_ttl_error(options.cache_ttl)
    if ttl_err then
        return nil, ttl_err
    end

    options = options_for_actor(options)

    local request = { messages = {} }
    local result, err, details = call({
        prompt = request,
        method = "generate",
        exclude = { "model", "model_profile", "cancel" },
        direct_exclude = { "model", "provider_id", "cancel" },
        model_fallback = true,
        eligible = always_eligible,
        before = function(): error?
            local prepared, prepare_err = prepare_messages(prompt_input)
            if not prepared then
                return prepare_err
            end
            request.messages = prepared
            return nil
        end,
        build = function(wire_model, _card)
            return { messages = request.messages, model = wire_model, options = {} }
        end,
        prepare = function(contract_args, provider_info, call_options, providers_module, card)
            if call_options.prepare_request then
                local prepared, err = call_options.prepare_request({
                    model = card, provider_id = provider_info.id, provider_model = contract_args.model,
                })
                if err then return nil, native_error(err, errors.INVALID, false) end
                if type(prepared) ~= "table" then
                    return nil, errors.new({ kind = errors.INVALID, retryable = false,
                        message = "prepare_request must return a request object" })
                end
                local messages, message_err = prepare_messages(prepared.messages)
                if not messages then return nil, message_err end
                contract_args.messages = messages
                if prepared.max_tokens ~= nil then
                    if type(prepared.max_tokens) ~= "number" or prepared.max_tokens < 1
                        or prepared.max_tokens == math.huge or prepared.max_tokens ~= math.floor(prepared.max_tokens) then
                        return nil, errors.new({ kind = errors.INVALID, retryable = false,
                            message = "prepare_request max_tokens must be a positive integer" })
                    end
                    contract_args.options.max_tokens = prepared.max_tokens
                end
            end
            local adjusted, route_err = prepare_route(contract_args, provider_info, call_options, providers_module, card)
            if not adjusted then
                return nil, route_err
            end
            local tool_choice, tool_choice_err = apply_forced_tool_choice(contract_args)
            if tool_choice_err then
                return nil, tool_choice_err
            end
            return { adjusted = adjusted, tool_choice = tool_choice }, nil
        end,
        finish = function(raw_result, state)
            merge_adjustments(raw_result, state.adjusted)
            merge_tool_choice(raw_result, state.tool_choice)
        end
    }, options)

    return result :: GenerateResponse?, err, details
end

function llm.structured_output(schema, prompt_input, options): (GenerateResponse?, error?, table?)
    if not options or type(options.model) ~= "string" or options.model == "" then
        return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "Model is required in options" })
    end

    if not schema then
        return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "Schema is required" })
    end

    local ttl_err = cache_ttl_error(options.cache_ttl)
    if ttl_err then
        return nil, ttl_err
    end

    options = options_for_actor(options)

    local request = { messages = {} }
    local result, err, details = call({
        prompt = request,
        method = "structured_output",
        exclude = { "model", "schema", "model_profile" },
        direct_exclude = { "model", "provider_id", "schema" },
        model_fallback = true,
        eligible = always_eligible,
        before = function(): error?
            local prepared, prepare_err = prepare_messages(prompt_input)
            if not prepared then
                return prepare_err
            end
            request.messages = prepared
            return nil
        end,
        build = function(wire_model, _card)
            return { messages = request.messages, model = wire_model, schema = schema, options = {} }
        end,
        prepare = prepare_route_facts,
        finish = function(raw_result, state)
            merge_adjustments(raw_result, state.adjusted)
        end
    }, options)

    return result :: GenerateResponse?, err, details
end

function llm.embed(text, options)
    if not options or type(options.model) ~= "string" or options.model == "" then
        return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "Model is required in options" })
    end

    options = options_for_actor(options)

    local result, err = call({
        method = "embed",
        exclude = { "model", "dimensions", "model_profile" },
        direct_exclude = { "model", "provider_id" },
        model_fallback = false,
        eligible = always_eligible,
        build = function(wire_model, card)
            local contract_args = { input = text, model = wire_model, options = {} }
            if options.dimensions then
                contract_args.options.dimensions = options.dimensions
            elseif card and card.dimensions then
                contract_args.options.dimensions = card.dimensions
            end
            return contract_args
        end,
        complete = function(normalized, raw_result, wire_model)
            normalized.model = raw_result.model or wire_model
        end
    }, options)

    return result :: EmbedResponse?, err
end

function llm.evaluate(state, questions, options): (EvaluationResponse?, error?)
    if not options or type(options.model) ~= "string" or options.model == "" then
        return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "Model is required in options" })
    end

    local questions_err = evaluation.validate(state, questions, options.model)
    if questions_err then
        return nil, errors.new({ kind = errors.INVALID, retryable = false, message = questions_err })
    end

    options = options_for_actor(options)

    local result, err = call({
        method = "evaluate",
        exclude = { "model", "model_profile" },
        direct_exclude = { "model", "provider_id" },
        model_fallback = true,
        check = function(card): string?
            if not declares_capability(card, llm.CAPABILITY.EVALUATE) then
                return "Model does not declare the evaluate capability: " .. card_name(card)
            end
            return nil
        end,
        eligible = function(card): (boolean, string?)
            if declares_capability(card, llm.CAPABILITY.EVALUATE) then
                return true, nil
            end
            return false, "does not declare the evaluate capability"
        end,
        build = function(wire_model, _card)
            return { state = state, questions = questions, model = wire_model, options = {} }
        end
    }, options)

    return result :: EvaluationResponse?, err
end

function llm.status(options)
    if not options or type(options.model) ~= "string" or options.model == "" then
        return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "Model is required in options" })
    end

    options = options_for_actor(options)

    local contract_args = { model = options.model, options = {} }
    local provider_info = nil

    if options.provider_id then
        provider_info = { id = options.provider_id, options = {} }
    else
        local model_card, err = llm.resolve_model(options.model :: string)
        if not model_card then
            return nil, err
        end

        -- Get first provider (highest priority)
        if not model_card.providers or #model_card.providers == 0 then
            return nil, errors.new({ kind = errors.INVALID, retryable = false, message = "Model has no configured providers: " .. options.model })
        end
        provider_info = model_card.providers[1] as any
        merge_provider_options(contract_args, provider_info)
    end

    local providers_module = llm._providers or providers
    local provider_instance, err = open_provider(providers_module, provider_info)
    if not provider_instance then
        return nil, err
    end

    merge_user_options(contract_args, options, {"model", "provider_id"})
    hoist_transport_options(contract_args)

    local result, err = (provider_instance as any):status(contract_args)
    return result :: StatusResponse, native_error(err, errors.UNKNOWN)
end

function llm.available_models(capability: string?): ({ModelCard}?, error?)
    local models_module = llm._models or models
    local all_models, err = models_module.get_all()
    if not all_models then
        return nil, native_error(err, errors.INTERNAL, false)
    end

    if not capability then
        return all_models :: {ModelCard}
    end

    -- Filter by capability
    local filtered = {}
    for _, model in ipairs(all_models) do
        if model.capabilities then
            for _, cap in ipairs(model.capabilities) do
                if cap == capability then
                    table.insert(filtered, model)
                    break
                end
            end
        end
    end

    return filtered :: {ModelCard}
end

function llm.get_classes(): ({ModelClass}?, error?)
    local models_module = llm._models or models
    local result, err = models_module.get_all_classes()
    if err then
        return nil, native_error(err, errors.INTERNAL, false)
    end
    return result :: {ModelClass}
end

function llm.track_usage(response, model_id, options): (string?, error?)
    local tracker, tracker_err = get_usage_tracker()
    if tracker_err then
        return nil, tracker_err
    end
    if not tracker then
        -- No usage tracking available
        return nil, nil
    end

    options = options or {}

    -- Extract token information from response
    local prompt_tokens = 0
    local completion_tokens = 0
    local thinking_tokens = 0
    local cache_read_tokens = 0
    local cache_write_tokens = 0
    local cache_write_by_ttl = nil

    if response and response.tokens then
        prompt_tokens = response.tokens.prompt_tokens or 0
        completion_tokens = response.tokens.completion_tokens or 0
        thinking_tokens = response.tokens.thinking_tokens or 0
        cache_read_tokens, cache_write_tokens = cached_input_tokens(response.tokens)
        cache_write_by_ttl = response.tokens.cache_write_by_ttl
    end

    -- Prepare tracking options
    local tracking_options = { context_id = options.context_id }

    if options.timestamp then
        tracking_options.timestamp = options.timestamp
    end

    if options.metadata then
        tracking_options.metadata = options.metadata
    end

    if type(cache_write_by_ttl) == "table" then
        tracking_options.cache_write_by_ttl = cache_write_by_ttl
    end

    -- Call usage tracker contract
    local usage_id, err = tracker:track_usage(
        model_id,
        prompt_tokens,
        completion_tokens,
        thinking_tokens,
        cache_read_tokens,
        cache_write_tokens,
        tracking_options
    )

    return usage_id :: string, err
end

return llm
