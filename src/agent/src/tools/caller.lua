local json = require("json")
local tools = require("tools")
local funcs = require("funcs")
local contract = require("contract")
local approval_guard = require("approval_guard")
local execution_authority = require("execution_authority")
local behavior_controls = require("behavior_controls")

type ToolCall = {
    id: string,
    name: string,
    arguments: string | table,
    raw_arguments: string?,
    arguments_error: string?,
    registry_id: string,
    context: table?,
    provider_metadata: table?,
}

type ValidatedTool = {
    call_id: string,
    name: string,
    args: string | table,
    registry_id: string,
    meta: table,
    context: table?,
    error: string?,
    valid: boolean,
}

type ToolExecResult = {
    result: any?,
    error: string?,
    cancelled: boolean?,
    tool_call: ValidatedTool,
}

type ToolWrapperPhase = string

type ToolWrapperSpec = {
    id: string?,
    trait_id: string?,
    phases: {ToolWrapperPhase},
    binding: string,
    context: table?,
    options: table?,
    priority: number?,
    strict: boolean?,
    order: number?,
    source: string?,
}

type ToolWrapperHostRef = {
    kind: string,
    session_id: string?,
    dataflow_id: string?,
    node_id: string?,
    run_id: string?,
    iteration: number?,
}

type ToolWrapperAgentRef = {
    id: string?,
    model: string?,
}

type ToolWrapperOutcome = {
    state: string,
    reason: string,
}

type ToolWrapperExecutionContext = {
    host: ToolWrapperHostRef?,
    agent: ToolWrapperAgentRef?,
    outcome: ToolWrapperOutcome?,
    run_context: any?,
}

type ToolWrapperApplyRequest = {
    phase: ToolWrapperPhase,
    host: ToolWrapperHostRef?,
    agent: ToolWrapperAgentRef?,
    tool_calls: {ToolCall},
    tool_results: {[string]: ToolExecResult}?,
    outcome: ToolWrapperOutcome?,
    options: table,
    run_context: any?,
}

type ToolWrapperObservation = {
    level: string,
    code: string,
    content: any,
    metadata: table?,
}

type ToolWrapperApplyResponse = {
    skipped: boolean?,
    tool_calls: {ToolCall}?,
    observations: {ToolWrapperObservation}?,
    metadata: table?,
    _control: table?,
}

type ToolWrapperError = {
    wrapper_id: string?,
    trait_id: string?,
    phase: ToolWrapperPhase,
    error: string,
    strict: boolean,
}

type ToolWrapperMetadata = {
    wrapper_id: string?,
    trait_id: string?,
    phase: ToolWrapperPhase,
    metadata: table,
}

local FUNC_STATUS = {
    PENDING = "pending",
    SUCCESS = "success",
    ERROR = "error"
}

local STRATEGY = {
    SEQUENTIAL = "sequential",
    PARALLEL = "parallel"
}

local BEFORE_EXECUTE: ToolWrapperPhase = "before_execute"
local AFTER_EXECUTE: ToolWrapperPhase = "after_execute"

local PHASE = {
    BEFORE_EXECUTE = BEFORE_EXECUTE,
    AFTER_EXECUTE = AFTER_EXECUTE
}

local OUTCOME_STATE = {
    CONTINUES = "continues",
    COMPLETED = "completed",
    FAILED = "failed",
    DELEGATED = "delegated"
}

local OUTCOME_REASON = {
    TOOL_RESULTS_RECORDED = "tool_results_recorded",
    TOOL_EXECUTION_FAILED = "tool_execution_failed",
    EXIT_TOOL_COMPLETED = "exit_tool_completed",
    DELEGATION_REQUESTED = "delegation_requested",
    NO_TOOLS_REQUIRED = "no_tools_required",
    MAX_ITERATIONS_REACHED = "max_iterations_reached",
    CONTEXT_LIMIT_REACHED = "context_limit_reached",
    HOST_FAILED = "host_failed"
}

local RUNTIME_CONTEXT_TOOL_IDS = {
    ["wippy.agent.tools:attention_find_semantic"] = true,
    ["wippy.agent.tools:attention_find_css"] = true,
    ["wippy.agent.tools:attention_get_node"] = true,
    ["wippy.agent.tools:attention_get_tree"] = true,
    ["wippy.agent.tools:attention_get_geometry"] = true,
    ["wippy.agent.tools:attention_get_cursor"] = true,
    ["wippy.agent.tools:attention_get_focus"] = true,
    ["wippy.agent.tools:attention_get_selection"] = true,
    ["wippy.agent.tools:attention_hit_test"] = true,
    ["wippy.agent.tools:attention_context_set"] = true,
    ["wippy.agent.tools:ui_action_highlight"] = true,
    ["wippy.agent.tools:ui_action_confirm"] = true,
    ["wippy.agent.tools:ui_action_capture_visual"] = true,
    ["wippy.agent.tools:ui_action_select"] = true,
}

local RUNTIME_CONTEXT_FIELDS = {
    attention_inspection_runtime = true,
    attention_context_runtime = true,
    ui_action_runtime = true,
}

local function merge_execution_context(tool_context: table?, session_context: table?, call_id: string): table
    local merged = {}
    for k, v in pairs(tool_context or {}) do
        if not RUNTIME_CONTEXT_FIELDS[k] then merged[k] = v end
    end
    for k, v in pairs(session_context or {}) do
        if not RUNTIME_CONTEXT_FIELDS[k] then merged[k] = v end
    end
    -- Private authority is supplied only by the current call's resolver.
    merged.call_id = call_id
    return merged
end

local tool_caller = {}
tool_caller.__index = tool_caller

tool_caller._json = nil
tool_caller._tools = nil
tool_caller._funcs = nil
tool_caller._contract = nil
tool_caller._identity_resolver = nil

local function get_json(): any
    return tool_caller._json or json
end

local function get_tools(): any
    return tool_caller._tools or tools
end

local function get_funcs(): any
    return tool_caller._funcs or funcs
end

local function get_contract(): any
    return tool_caller._contract or contract
end

function tool_caller.new(): any
    local self = setmetatable({}, tool_caller)
    self.executor = get_funcs().new()
    self.authority, self.authority_error = execution_authority.capture(tool_caller._identity_resolver)
    self.strategy = STRATEGY.SEQUENTIAL -- Default strategy
    self.tool_wrappers = {}
    self.wrapper_context = {}
    self.wrapper_observations = {}
    self.wrapper_metadata = {}
    self.wrapper_errors = {}
    self.wrapper_controls = {}
    self.last_tool_calls = {}
    self.runtime_context_resolver = nil
    self.result_listener = nil
    self.approval_decided = false
    return self
end

function tool_caller:set_strategy(strategy: string): any
    if strategy == STRATEGY.PARALLEL or strategy == STRATEGY.SEQUENTIAL then
        self.strategy = strategy
    end
    return self
end

local function normalize_tool_wrappers(wrappers: {ToolWrapperSpec}?): {ToolWrapperSpec}
    local normalized: {ToolWrapperSpec} = {}
    for _, wrapper in ipairs(wrappers or {}) do
        if type(wrapper) == "table" then
            normalized[#normalized + 1] = wrapper
        end
    end
    table.sort(normalized, function(a, b)
        local ap = a.priority or 100
        local bp = b.priority or 100
        if ap == bp then
            return (a.order or 0) < (b.order or 0)
        end
        return ap < bp
    end)
    return normalized :: {ToolWrapperSpec}
end

function tool_caller:set_tool_wrappers(wrappers: {ToolWrapperSpec}?): any
    self.tool_wrappers = normalize_tool_wrappers(wrappers)
    return self
end

function tool_caller:set_wrapper_context(context: ToolWrapperExecutionContext?): any
    self.wrapper_context = context or {}
    return self
end

function tool_caller:set_runtime_context_resolver(resolver: any?): any
    if resolver ~= nil and type(resolver) ~= "function" then
        error("runtime context resolver must be a function or nil")
    end
    self.runtime_context_resolver = resolver
    return self
end

-- A host that asks for approvals itself has decided every call it executes, so
-- the approval guard in the context is for the work those calls start.
function tool_caller:set_approval_decided(decided: boolean): any
    self.approval_decided = decided == true
    return self
end

-- The listener receives (call_id, result) once per call as soon as that call's
-- final result is known. It fails by raising or by returning a non-nil second
-- value; execute then stops the batch and returns nil and the error.
function tool_caller:set_result_listener(listener: any?): any
    if listener ~= nil and type(listener) ~= "function" then
        error("result listener must be a function or nil")
    end
    self.result_listener = listener
    return self
end

function tool_caller:get_wrapper_observations(): {ToolWrapperObservation}
    return self.wrapper_observations or {}
end

function tool_caller:get_wrapper_errors(): {ToolWrapperError}
    return self.wrapper_errors or {}
end

function tool_caller:get_wrapper_metadata(): {ToolWrapperMetadata}
    return self.wrapper_metadata or {}
end

function tool_caller:get_last_tool_calls(): {ToolCall}
    return self.last_tool_calls or {}
end

local function reset_wrapper_diagnostics(self: any)
    self.wrapper_observations = {}
    self.wrapper_metadata = {}
    self.wrapper_errors = {}
    self.wrapper_controls = {}
end

local function discard_stale_round(self: any)
    if next(self.wrapper_observations) ~= nil then self.wrapper_observations = {} end
    if next(self.wrapper_metadata) ~= nil then self.wrapper_metadata = {} end
    if next(self.wrapper_errors) ~= nil then self.wrapper_errors = {} end
    if next(self.wrapper_controls) ~= nil then self.wrapper_controls = {} end
    if next(self.last_tool_calls) ~= nil then self.last_tool_calls = {} end
end

function tool_caller:get_wrapper_controls(): {table}
    return behavior_controls.prepare(self.wrapper_controls or {}) or {}
end

local function wrapper_supports_phase(wrapper: ToolWrapperSpec, phase: ToolWrapperPhase): boolean
    for _, wrapper_phase in ipairs(wrapper.phases or {}) do
        if wrapper_phase == phase then
            return true
        end
    end
    return false
end

local function infer_outcome(results: {[string]: ToolExecResult}?): ToolWrapperOutcome
    for _, result in pairs(results or {}) do
        if result and result.error then
            return {
                state = OUTCOME_STATE.CONTINUES,
                reason = OUTCOME_REASON.TOOL_EXECUTION_FAILED
            }
        end
    end

    return {
        state = OUTCOME_STATE.CONTINUES,
        reason = OUTCOME_REASON.TOOL_RESULTS_RECORDED
    }
end

local function copy_payload(payload: ToolWrapperApplyRequest?): ToolWrapperApplyRequest
    local out = {}
    for k, v in pairs(payload or {}) do
        out[k] = v
    end
    return out :: ToolWrapperApplyRequest
end

local function call_contract_wrapper(wrapper: ToolWrapperSpec, payload: ToolWrapperApplyRequest): (ToolWrapperApplyResponse?, string?)
    local binding = wrapper.binding
    if type(binding) ~= "string" or binding == "" then
        return nil, "tool wrapper binding is required"
    end

    local contract_def, contract_err = get_contract().get("wippy.agent:tool_wrapper")
    if contract_err or not contract_def then
        return nil, "failed to load tool_wrapper contract: " .. tostring(contract_err or "not found")
    end

    local opener = contract_def
    if opener.with_context then
        opener = opener:with_context(wrapper.context or {})
    end

    local instance, open_err = opener:open(tostring(binding))
    if open_err or not instance then
        return nil, "failed to open tool_wrapper binding: " .. tostring(open_err or "no instance")
    end

    local result, apply_err = instance:apply(payload)
    if apply_err then
        return nil, tostring(apply_err)
    end
    if wrapper.source == "behavior" and payload.phase == PHASE.AFTER_EXECUTE and
        type(result) == "table" and result._control ~= nil then
        local controls, err = behavior_controls.prepare({ result._control })
        if not controls then return nil, err end
        result._control = controls[1]
    end
    return (type(result) == "table" and result or {}) :: ToolWrapperApplyResponse, nil
end

local function call_wrapper(self: any, wrapper: ToolWrapperSpec, payload: ToolWrapperApplyRequest): (ToolWrapperApplyResponse?, string?)
    return call_contract_wrapper(wrapper, payload)
end

local function record_wrapper_result(self: any, wrapper: ToolWrapperSpec, phase: ToolWrapperPhase, result: ToolWrapperApplyResponse?)
    if type(result) ~= "table" then
        return
    end

    if wrapper.source == "behavior" and phase == PHASE.AFTER_EXECUTE and type(result._control) == "table" then
        self.wrapper_controls[#self.wrapper_controls + 1] = result._control
    end

    for _, observation in ipairs(result.observations or {}) do
        self.wrapper_observations[#self.wrapper_observations + 1] = observation
    end

    if result.metadata ~= nil then
        self.wrapper_metadata[#self.wrapper_metadata + 1] = {
            wrapper_id = wrapper.id,
            trait_id = wrapper.trait_id,
            phase = phase,
            metadata = result.metadata,
        }
    end
end

local function record_wrapper_error(self: any, wrapper: ToolWrapperSpec, phase: ToolWrapperPhase, err: string)
    self.wrapper_errors[#self.wrapper_errors + 1] = {
        wrapper_id = wrapper.id,
        trait_id = wrapper.trait_id,
        phase = phase,
        error = tostring(err),
        strict = wrapper.strict == true,
    }
end

function tool_caller:apply_tool_wrappers(phase: ToolWrapperPhase, payload: ToolWrapperApplyRequest?): (ToolWrapperApplyRequest, string?)
    local current_payload: ToolWrapperApplyRequest = copy_payload(payload)
    current_payload.phase = phase
    current_payload.host = current_payload.host or self.wrapper_context.host
    current_payload.agent = current_payload.agent or self.wrapper_context.agent or {}
    current_payload.run_context = current_payload.run_context or self.wrapper_context.run_context
    current_payload.tool_calls = current_payload.tool_calls or {}
    current_payload.options = current_payload.options or {}

    local wrappers: {ToolWrapperSpec} = self.tool_wrappers or {}
    if #wrappers == 0 then
        return current_payload, nil
    end

    if type(current_payload.host) ~= "table" or type(current_payload.host.kind) ~= "string" or current_payload.host.kind == "" then
        return current_payload, "tool wrapper host is required"
    end

    if phase == PHASE.AFTER_EXECUTE and current_payload.outcome == nil then
        current_payload.outcome = self.wrapper_context.outcome or infer_outcome(current_payload.tool_results)
    end

    for _, wrapper in ipairs(wrappers) do
        if wrapper_supports_phase(wrapper, phase) then
            current_payload.options = wrapper.options or {}

            local result, err = call_wrapper(self, wrapper, current_payload :: ToolWrapperApplyRequest)
            if err then
                record_wrapper_error(self, wrapper, phase, err)
                if wrapper.strict == true and phase == PHASE.BEFORE_EXECUTE then
                    return current_payload :: ToolWrapperApplyRequest, err
                end
                goto continue
            end

            record_wrapper_result(self, wrapper, phase, result)
            if phase == PHASE.BEFORE_EXECUTE and result and type(result.tool_calls) == "table" then
                current_payload.tool_calls = result.tool_calls
            end
        end

        ::continue::
    end

    return current_payload :: ToolWrapperApplyRequest, nil
end

local function validate_call_ids(tool_calls: {ToolCall}): string?
    local seen = {}
    for _, call in ipairs(tool_calls) do
        if type(call) ~= "table" then return "Tool call must be a table" end
        if type(call.id) ~= "string" or not call.id:match("%S") then return "Tool call ID is required" end
        if seen[call.id] then return "Duplicate tool call ID: " .. call.id end
        seen[call.id] = true
    end
    return nil
end

function tool_caller:validate(tool_calls: {ToolCall}?): (any, string?)
    -- Check if there are any tool calls
    if not tool_calls or #tool_calls == 0 then
        discard_stale_round(self)
        return {}, nil
    end

    reset_wrapper_diagnostics(self)
    local identity_err = validate_call_ids(tool_calls)
    if identity_err then return nil, identity_err end

    -- Providers pair results by the original call IDs, even if a wrapper redirects a tool.
    local original_ids: {[string]: boolean} = {}
    local original_count = #tool_calls
    for _, tool_call in ipairs(tool_calls) do
        original_ids[tool_call.id] = true
    end

    local before_payload: ToolWrapperApplyRequest = {
        phase = BEFORE_EXECUTE :: ToolWrapperPhase,
        host = self.wrapper_context.host,
        agent = self.wrapper_context.agent,
        tool_calls = tool_calls,
        options = {},
    }
    local wrapped_payload, wrapper_err = self:apply_tool_wrappers(BEFORE_EXECUTE, before_payload)
    if wrapper_err then
        return nil, "Tool wrapper failed: " .. tostring(wrapper_err)
    end

    tool_calls = wrapped_payload.tool_calls or tool_calls
    identity_err = validate_call_ids(tool_calls)
    if identity_err then
        return nil, "Tool wrapper must preserve every tool call ID exactly once: " .. identity_err
    end
    local seen_ids: {[string]: boolean} = {}
    local seen_count = 0
    for _, tool_call in ipairs(tool_calls) do
        if type(tool_call) ~= "table" or not original_ids[tool_call.id] or seen_ids[tool_call.id] then
            return nil, "Tool wrapper must preserve every tool call ID exactly once"
        end
        seen_ids[tool_call.id] = true
        seen_count = seen_count + 1
    end
    if seen_count ~= original_count then
        return nil, "Tool wrapper must preserve every tool call ID exactly once"
    end
    self.last_tool_calls = tool_calls

    local validated_tools: {[string]: any} = {}
    local has_exclusive = false
    local exclusive_tool = nil

    -- First pass: check for exclusive tools and get metadata
    for _, tool_call in ipairs(tool_calls) do
        local tool_name = tool_call.name
        local arguments = tool_call.arguments
        local registry_id = tool_call.registry_id
        -- Use the original call ID from LLM instead of generating new UUID
        local function_call_id = tool_call.id

        if tool_call.arguments_error then
            validated_tools[function_call_id] = {
                call_id = function_call_id,
                name = tool_name,
                args = arguments,
                registry_id = registry_id,
                meta = {},
                error = "Failed to parse arguments: " .. tool_call.arguments_error,
                valid = false
            }
            goto continue
        end

        -- Get tool schema with metadata
        local schema, err = get_tools().get_tool_schema(registry_id)
        if err then
            -- Add to validated tools with error
            validated_tools[function_call_id] = {
                call_id = function_call_id,
                name = tool_name,
                args = arguments,
                registry_id = registry_id,
                meta = {},
                error = "Failed to get tool schema: " .. tostring(err),
                valid = false
            }
            goto continue
        end

        local meta = schema and schema.meta or {}

        -- Check if this is an exclusive tool
        if meta.exclusive then
            if has_exclusive then
                -- Multiple exclusive tools found - error
                return {}, "Multiple exclusive tools found, cannot process"
            end

            has_exclusive = true
            exclusive_tool = function_call_id
        end

        -- Add to validated tools
        validated_tools[function_call_id] = {
            call_id = function_call_id,
            name = tool_name,
            args = arguments,
            registry_id = registry_id,
            meta = meta,
            context = tool_call.context, -- Preserve tool context
            provider_metadata = tool_call.provider_metadata,
            valid = true
        }

        ::continue::
    end

    -- Second pass: if we have an exclusive tool, only keep that one
    if has_exclusive and #tool_calls > 1 then
        local exclusive_data = (validated_tools :: any)[exclusive_tool]
        local result = {}
        result[exclusive_tool] = exclusive_data

        -- Return only the exclusive tool and a message about the others being skipped
        return result, "Exclusive tool found, other tools skipped"
    end

    return validated_tools, nil
end

local function resolve_runtime_context(self: any, call_id: string, tool_call: any): (table?, string?)
    if not RUNTIME_CONTEXT_TOOL_IDS[tostring(tool_call.registry_id)] then
        return nil, nil
    end
    if type(self.runtime_context_resolver) ~= "function" then
        return nil, nil
    end

    local runtime_context, err = self.runtime_context_resolver(tostring(call_id), tool_call)
    if err then
        return nil, tostring(err)
    end
    if runtime_context ~= nil and type(runtime_context) ~= "table" then
        return nil, "runtime context resolver must return a table or nil"
    end
    return runtime_context, nil
end

local function execution_executor(self: any, context: table, registry_id: string, batch: any?): any
    if self.authority_error then return nil, self.authority_error end
    if batch and self.authority then
        if not batch.checked then
            batch.authority, batch.error = execution_authority.refresh(self.authority)
            batch.checked = true
        end
        if batch.error then return nil, batch.error end
    end
    return execution_authority.executor(self.authority, self.executor, context, registry_id, batch and batch.authority)
end

local CANCELLED_ERROR = "Tool call was cancelled"

type BatchRun = {
    results: {[any]: ToolExecResult},
    listener: any?,
    error: string?,
}

type PendingCall = {
    command: any,
    response: any,
    tool_call: any,
}

local function cancelled_result(tool_call: any): any
    return { result = nil, error = CANCELLED_ERROR, cancelled = true, tool_call = tool_call }
end

local function cancellation_requested(cancel: any?): boolean
    if not cancel then return false end
    return not channel.select({ cancel:case_receive(), default = true }).default
end

-- Some tools return an explicit failure as data rather than the executor's
-- second return value. Preserve that data, but expose its error through the
-- same canonical channel used by hosts and after-execute wrappers.
local function normalize_result(entry: any): any
    local result = entry.result
    if not entry.error and type(result) == "table" and result.success == false
        and type(result.error) == "string" and result.error ~= "" then
        entry.error = result.error
    end
    return entry
end

-- Stores the call's final result and delivers it to the listener. A listener
-- failure sets run.error, which stops the batch.
local function record_result(run: BatchRun, call_id: any, entry: any)
    normalize_result(entry)
    run.results[call_id] = entry
    if run.listener then
        local ok, raised, listener_err = pcall(run.listener, call_id, entry)
        if not ok then
            run.error = "Tool result listener failed for " .. tostring(call_id) .. ": " .. tostring(raised)
        elseif listener_err ~= nil then
            run.error = "Tool result listener failed for " .. tostring(call_id) .. ": " .. tostring(listener_err)
        end
    end
end

-- Resolves arguments, context and the authorised executor for one call.
-- Returns the executor and decoded arguments, or the call's failure result.
local function prepare_call(self: any, call_id: any, tool_call: any, context: table?, batch: any?): (any, any, any)
    local args = tool_call.args
    if type(args) == "string" then
        local parsed_args, err = get_json().decode(args)
        if err then
            return nil, nil, {
                result = nil,
                error = "Failed to parse arguments: " .. tostring(err),
                tool_call = tool_call
            }
        end
        args = parsed_args
    end

    local merged_context = merge_execution_context(tool_call.context as table?, context, tostring(call_id))

    local runtime_context, runtime_err = resolve_runtime_context(self, tostring(call_id), tool_call)
    if runtime_err then
        return nil, nil, { result = nil, error = runtime_err, tool_call = tool_call }
    end
    for k, v in pairs(runtime_context or {}) do
        merged_context[k] = v
    end

    if not self.approval_decided then
        local refused = approval_guard.check(merged_context, tostring(tool_call.registry_id), args)
        if refused then return nil, nil, { result = nil, error = refused, tool_call = tool_call } end
    end

    local ctx_executor, executor_err = execution_executor(self, merged_context, tostring(tool_call.registry_id), batch)
    if not ctx_executor then
        return nil, nil, { result = nil, error = executor_err, tool_call = tool_call }
    end
    return ctx_executor, args, nil
end

-- Starts an async call. Returns the pending call, or the start failure result.
local function launch_call(ctx_executor: any, tool_call: any, args: any): (PendingCall?, any)
    local command, start_err = ctx_executor:async(tostring(tool_call.registry_id), args)
    if not command then
        return nil, { result = nil, error = start_err, tool_call = tool_call }
    end
    return { command = command, response = command:response(), tool_call = tool_call }, nil
end

local function command_result(pending: PendingCall, ok: boolean?): any
    local command = pending.command
    if ok and not command:is_canceled() then
        local payload, err = command:result()
        if err then
            return { result = nil, error = err, tool_call = pending.tool_call }
        end
        local result = nil
        if payload then
            result = payload:data()
        end
        return { result = result, error = nil, tool_call = pending.tool_call }
    end
    local _, err = command:result()
    return {
        result = nil,
        error = "Tool execution failed or was canceled: " .. tostring(err),
        tool_call = pending.tool_call
    }
end

-- Takes the call's response if it has already arrived.
local function poll_response(call: PendingCall): (boolean, boolean?)
    local completed = channel.select({ call.response:case_receive(), default = true })
    if completed.default then return false, nil end
    return true, completed.ok
end

-- Cancels calls that are still running. Responses that have already arrived
-- are taken and dropped; their commands are finished and are not cancelled.
local function cancel_pending(pending: {[any]: PendingCall})
    for call_id, call in pairs(pending) do
        pending[call_id] = nil
        if not poll_response(call) then
            call.command:cancel()
        end
    end
end

-- Records every pending call: responses that are already complete keep their
-- real outcome, the rest are cancelled before any listener runs.
local function settle_after_stop(run: BatchRun, pending: {[any]: PendingCall})
    local settled = {}
    for call_id, call in pairs(pending) do
        pending[call_id] = nil
        local completed, ok = poll_response(call)
        if not completed then call.command:cancel() end
        settled[call_id] = { call = call, completed = completed, ok = ok }
    end
    for call_id, outcome in pairs(settled) do
        if run.error then break end
        local entry = outcome.completed and command_result(outcome.call, outcome.ok)
            or cancelled_result(outcome.call.tool_call)
        record_result(run, call_id, entry)
    end
end

-- Records pending calls in completion order. Returns true when cancellation was observed.
local function collect_pending(run: BatchRun, pending: {[any]: PendingCall}, cancel: any?, stopped: boolean): boolean
    if stopped then
        settle_after_stop(run, pending)
        return true
    end
    while next(pending) ~= nil and not run.error do
        local cases = {}
        for _, call in pairs(pending) do
            cases[#cases + 1] = call.response:case_receive()
        end
        if cancel then cases[#cases + 1] = cancel:case_receive() end

        local selected = channel.select(cases)
        if cancel and selected.channel == cancel then
            settle_after_stop(run, pending)
            return true
        end
        for call_id, call in pairs(pending) do
            if call.response == selected.channel then
                pending[call_id] = nil
                record_result(run, call_id, command_result(call, selected.ok))
                break
            end
        end
    end
    cancel_pending(pending)
    return false
end

local function execute_sequential(self: any, run: BatchRun, context: table?, validated_tools: any, cancel: any?)
    local cancelled = false

    for call_id, tool_call in pairs(validated_tools) do
        local entry = nil
        if not tool_call.valid then
            entry = { error = tool_call.error, tool_call = tool_call }
        elseif cancelled or cancellation_requested(cancel) then
            cancelled = true
            entry = cancelled_result(tool_call)
        else
            local ctx_executor, args, failure = prepare_call(self, call_id, tool_call, context, nil)
            if failure then
                entry = failure
            elseif not cancel then
                local result, err = ctx_executor:call(tostring(tool_call.registry_id), args)
                entry = { result = result, error = err, tool_call = tool_call }
            elseif cancellation_requested(cancel) then
                cancelled = true
                entry = cancelled_result(tool_call)
            else
                local pending, start_failure = launch_call(ctx_executor, tool_call, args)
                if start_failure then
                    entry = start_failure
                else
                    cancelled = collect_pending(run, { [call_id] = pending :: PendingCall }, cancel, false)
                end
            end
        end

        if entry then record_result(run, call_id, entry) end
        if run.error then return end
    end
end

local function execute_parallel(self: any, run: BatchRun, context: table?, validated_tools: any, cancel: any?)
    local pending: {[any]: PendingCall} = {}
    local cancelled = false
    -- Parallel tools share one authority snapshot for this batch. The next
    -- execute() refreshes again; no provider call serializes each launch.
    local batch = {}

    for call_id, tool_call in pairs(validated_tools) do
        local entry = nil
        if not tool_call.valid then
            entry = { error = tool_call.error, tool_call = tool_call }
        elseif cancelled or cancellation_requested(cancel) then
            cancelled = true
            entry = cancelled_result(tool_call)
        else
            local ctx_executor, args, failure = prepare_call(self, call_id, tool_call, context, batch)
            if failure then
                entry = failure
            elseif cancellation_requested(cancel) then
                cancelled = true
                entry = cancelled_result(tool_call)
            else
                local call, start_failure = launch_call(ctx_executor, tool_call, args)
                if start_failure then
                    entry = start_failure
                else
                    pending[call_id] = call :: PendingCall
                end
            end
        end

        if entry then
            if cancelled or cancellation_requested(cancel) then
                cancelled = true
                settle_after_stop(run, pending)
            end
            if not run.error then record_result(run, call_id, entry) end
        end
        if run.error then
            cancel_pending(pending)
            return
        end
    end

    collect_pending(run, pending, cancel, cancelled)
end

type ExecuteOptions = {
    precomputed_results: {[any]: table}?,
}

-- Returns the precomputed results to record, or nil when the option is absent
-- or empty. Every ID must name a validated call and every value must be a table.
local function read_precomputed(options: any?, validated_tools: any): ({[any]: table}?, string?)
    if options == nil then return nil, nil end
    if type(options) ~= "table" then return nil, "Execute options must be a table" end
    local precomputed = (options :: ExecuteOptions).precomputed_results
    if precomputed == nil then return nil, nil end
    if type(precomputed) ~= "table" then
        return nil, "Execute option precomputed_results must be a table"
    end
    if next(precomputed) == nil then return nil, nil end
    for call_id, entry in pairs(precomputed) do
        if validated_tools[call_id] == nil then
            return nil, "Precomputed result for unknown tool call ID: " .. tostring(call_id)
        end
        if type(entry) ~= "table" then
            return nil, "Precomputed result for tool call ID " .. tostring(call_id) .. " must be a table"
        end
    end
    return precomputed, nil
end

-- Records precomputed results in model order, then any other IDs sorted by ID.
-- Each entry is a copy, so the caller's tables are not changed.
local function record_precomputed(self: any, run: BatchRun, validated_tools: any, precomputed: {[any]: table})
    local order = {}
    local queued = {}
    for _, tool_call in ipairs(self.last_tool_calls or {}) do
        local call_id = type(tool_call) == "table" and tool_call.id or nil
        if call_id ~= nil and precomputed[call_id] ~= nil and not queued[call_id] then
            order[#order + 1] = call_id
            queued[call_id] = true
        end
    end
    local rest = {}
    for call_id in pairs(precomputed) do
        if not queued[call_id] then rest[#rest + 1] = call_id end
    end
    table.sort(rest, function(a, b) return tostring(a) < tostring(b) end)
    for _, call_id in ipairs(rest) do order[#order + 1] = call_id end

    for _, call_id in ipairs(order) do
        local entry = {}
        for k, v in pairs(precomputed[call_id]) do entry[k] = v end
        if entry.tool_call == nil then entry.tool_call = validated_tools[call_id] end
        record_result(run, call_id, entry)
        if run.error then return end
    end
end

-- Returns a new table with the validated calls that still have to run.
local function without_precomputed(validated_tools: any, precomputed: {[any]: table}): any
    local launch = {}
    for call_id, tool_call in pairs(validated_tools) do
        if precomputed[call_id] == nil then launch[call_id] = tool_call end
    end
    return launch
end

-- `cancel`, when given, is a channel whose closing cancels the in-flight calls;
-- each cancelled call reports `cancelled = true`. `options.precomputed_results`
-- maps call IDs to results for calls that must not run; they are recorded
-- before any launch. Returns the results keyed by call ID, or nil and an error
-- when the options are invalid or the result listener fails.
function tool_caller:execute(context: any, validated_tools: any, cancel: any?, options: ExecuteOptions?): (any, string?)
    local precomputed, options_err = read_precomputed(options, validated_tools or {})
    if options_err then
        return nil, options_err
    end
    self.wrapper_controls = {}
    local run: BatchRun = { results = {}, listener = self.result_listener, error = nil }

    local launch_tools = validated_tools or {}
    if precomputed then
        record_precomputed(self :: any, run, launch_tools, precomputed)
        if run.error then
            return nil, run.error
        end
        launch_tools = without_precomputed(launch_tools, precomputed)
    end

    if self.strategy == STRATEGY.PARALLEL then
        execute_parallel(self :: any, run, context as table?, launch_tools, cancel)
    else
        execute_sequential(self :: any, run, context as table?, launch_tools, cancel)
    end
    if run.error then
        return nil, run.error
    end

    local results = run.results
    local after_payload: ToolWrapperApplyRequest = {
        phase = AFTER_EXECUTE :: ToolWrapperPhase,
        host = self.wrapper_context.host,
        agent = self.wrapper_context.agent,
        tool_calls = self.last_tool_calls or {},
        tool_results = results :: {[string]: ToolExecResult},
        outcome = self.wrapper_context.outcome or infer_outcome(results),
        options = {},
    }
    self:apply_tool_wrappers(AFTER_EXECUTE, after_payload)

    return results
end

-- Export constants
tool_caller.FUNC_STATUS = FUNC_STATUS
tool_caller.STRATEGY = STRATEGY
tool_caller.PHASE = PHASE
tool_caller.OUTCOME_STATE = OUTCOME_STATE
tool_caller.OUTCOME_REASON = OUTCOME_REASON
tool_caller.RUNTIME_CONTEXT_TOOL_IDS = RUNTIME_CONTEXT_TOOL_IDS
-- Optional execute features, so callers can detect support before using them.
tool_caller.FEATURES = { precomputed_results = 1, approval_guard = 1 }

return tool_caller
