-- The approval guard: work that an agent started from a chat runs where
-- nobody can be asked, so a tool that asks for approval is refused there.
--
-- A host that asks for approvals sets the context key CONTEXT_KEY (a table) on
-- the calls it releases; whatever those calls start inherits it. The key counts
-- as set whatever its value, so writing false or null to it changes nothing.
--
-- Everything that calls a tool under such a context asks before the call:
-- wippy.agent.tools:caller uses check(), and a module that calls registry
-- functions itself must use ask(). Without the key neither reads anything.
local funcs = require("funcs")
local registry = require("registry")
local approval_meta = require("approval_meta")

local approval_guard = {}

approval_guard.CONTEXT_KEY = "tool_approval_guard"
approval_guard.CODE = { REQUIRED = "tool_approval_required", UNCHECKED = "tool_approval_unchecked" }

-- Test seam: replaces registry.get.
approval_guard._registry_get = nil :: any

local function refusal(code: string, registry_id: string, message: string, cause: string?): any
    return errors.new({
        kind = errors.PERMISSION_DENIED,
        message = message,
        retryable = false,
        details = { code = code, tool = registry_id, cause = cause },
    })
end

local function unchecked(registry_id: string, cause: string?): any
    return refusal(approval_guard.CODE.UNCHECKED, registry_id,
        registry_id .. " was not run, because it could not be checked whether it needs your approval.", cause)
end

local function title_of(meta: any, registry_id: string, args: any): string
    local title = approval_meta.title_for(approval_meta.read(meta), args)
    if title then return title end
    for _, key in ipairs({ "title", "name" }) do
        if type(meta[key]) == "string" and meta[key] ~= "" then return meta[key] end
    end
    return registry_id
end

-- Whether the guard is set in a call context.
function approval_guard.active(context: any): boolean
    return type(context) == "table" and context[approval_guard.CONTEXT_KEY] ~= nil
end

-- Whether a call of `registry_id` with the decoded arguments `args` may run
-- in `context`. Returns nil, or the typed error to answer instead of calling:
-- code REQUIRED when the call asks for approval, UNCHECKED when the tool's
-- entry can't be read, with the kind of the read error in details.cause.
-- It reads the entry on every check, with the rights of the calling code.
function approval_guard.check(context: any, registry_id: string, args: any): any
    if not approval_guard.active(context) then return nil end

    local entry, err = (approval_guard._registry_get or registry.get)(registry_id)
    if err then
        return unchecked(registry_id, err:kind())
    end
    local meta = type(entry.meta) == "table" and entry.meta or {}
    if not approval_meta.asks(meta, args, meta.input_schema) then return nil end
    return refusal(approval_guard.CODE.REQUIRED, registry_id, title_of(meta, registry_id, args)
        .. " needs your approval, and nobody can be asked inside delegated work or a workflow. "
        .. "Ask the main assistant to do it.")
end

-- check() for code that runs with the rights of a person, who may be allowed
-- to call a function and not to read its entry: the entry is read by
-- wippy.agent:approval_check, which the person must be allowed to call.
function approval_guard.ask(context: any, registry_id: string, args: any): any
    if not approval_guard.active(context) then return nil end

    local _, err = funcs.call("wippy.agent:approval_check", { registry_id = registry_id, args = args })
    if not err then return nil end
    local details = err:details() :: any
    if type(details) == "table" and details.code then return err end
    return unchecked(registry_id, err:kind())
end

return approval_guard
