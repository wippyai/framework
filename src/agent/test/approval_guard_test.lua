local test = require("test")
local approval_guard = require("approval_guard")
local funcs = require("funcs")
local security = require("security")

local GUARDED = { [approval_guard.CONTEXT_KEY] = {} }

-- Answers the caller's question as data: nil, or what the refusal says.
local function ask(request: { guard: any, id: string }): any
    local refused = approval_guard.ask({ [approval_guard.CONTEXT_KEY] = request.guard }, request.id, {})
    return refused and { message = refused:message(), details = refused:details() } or nil
end

local function define_tests()
    test.describe("Approval guard", function()
        local entry: any, reads: number = nil, 0

        test.before_each(function()
            entry, reads = { id = "app:tool", meta = { title = "Send letter", approval = "required" } }, 0
            approval_guard._registry_get = function()
                reads = reads + 1
                return entry
            end
        end)
        test.after_each(function() approval_guard._registry_get = nil end)

        test.it("reads nothing without the guard", function()
            for _, context in ipairs({ {}, { other = true }, false }) do
                test.is_nil(approval_guard.check(context, "app:tool", {}))
            end
            test.is_nil(approval_guard.check(nil, "app:tool", {}))
            test.eq(reads, 0)
        end)

        test.it("reads the entry once for each check", function()
            approval_guard.check(GUARDED, "app:tool", {})
            approval_guard.check(GUARDED, "app:tool", {})
            test.eq(reads, 2)
        end)

        test.it("lets a function without an approval mark run", function()
            for _, meta in ipairs({ { type = "tool" }, { approval = false }, { approval = "tool_asks_user" } }) do
                entry.meta = meta
                test.is_nil(approval_guard.check(GUARDED, "app:tool", {}))
            end
            entry.meta = nil
            test.is_nil(approval_guard.check(GUARDED, "app:tool", {}))
        end)

        test.it("names the action when the declaration gives it a title", function()
            entry.meta = { title = "Issues", input_schema = { type = "object", properties = {
                action = { type = "string", enum = { "delete", "close" } } } },
                approval = { required = true, when = { action = { "delete", "close" } }, title = { delete = "Delete issue" } } }
            test.contains(approval_guard.check(GUARDED, "app:tool", { action = "delete" }):message(),
                "Delete issue needs your approval")
            test.contains(approval_guard.check(GUARDED, "app:tool", { action = "close" }):message(),
                "Issues needs your approval")
        end)

        test.it("refuses what asks, naming the tool by title, name or id", function()
            for expected, meta in pairs({ ["Send letter"] = { title = "Send letter", name = "send" }, send = { name = "send" },
                ["app:tool"] = {} }) do
                meta.approval = { required = true }
                entry.meta = meta
                local err = approval_guard.check(GUARDED, "app:tool", {})
                test.eq(err:message(), expected .. " needs your approval, and nobody can be asked "
                    .. "inside delegated work or a workflow. Ask the main assistant to do it.")
                test.eq(err:kind(), errors.PERMISSION_DENIED)
                test.eq(err:retryable(), false)
                test.eq(err:details().code, "tool_approval_required")
                test.eq(err:details().tool, "app:tool")
            end
        end)

        test.it("refuses a call it can't check and says why the entry can't be read", function()
            for _, cause in ipairs({ errors.NOT_FOUND, errors.PERMISSION_DENIED }) do
                approval_guard._registry_get = function()
                    return nil, errors.new({ kind = cause, message = "no entry" })
                end
                local err = approval_guard.check(GUARDED, "app:tool", {})
                test.eq(err:details().code, "tool_approval_unchecked")
                test.eq(err:details().cause, cause)
                test.eq(err:kind(), errors.PERMISSION_DENIED)
                test.eq(err:message(),
                    "app:tool was not run, because it could not be checked whether it needs your approval.")
            end
        end)

        test.describe("for a person who may call a function but not read its entry", function()
            local function ask_as(policy: string, guard: any, id: string): any
                local scope = assert(security.new_scope({ assert(security.policy(policy)) }))
                local answer, err = funcs.new():with_actor(assert(security.new_actor("member", {}))):with_scope(scope)
                    :call("app:approval_guard_ask", { guard = guard, id = id })
                test.is_nil(err)
                return answer
            end

            test.it("lets an unmarked function run and refuses a marked one", function()
                test.is_nil(ask_as("app:approval_guard_member_policy", {}, "app:delay_tool"))
                local refused = test.not_nil(ask_as("app:approval_guard_member_policy", {}, "app:approval_marked_tool")) :: any
                test.eq(refused.details.code, "tool_approval_required")
                test.eq(refused.message, "Send letter needs your approval, and nobody can be asked "
                    .. "inside delegated work or a workflow. Ask the main assistant to do it.")
            end)

            test.it("says why an entry can't be read", function()
                local refused = test.not_nil(ask_as("app:approval_guard_member_policy", {}, "app:no_such_tool")) :: any
                test.eq(refused.details.code, "tool_approval_unchecked")
                test.eq(refused.details.cause, errors.NOT_FOUND)
            end)

            test.it("refuses as unchecked without the right to call the check, and only under the guard", function()
                local refused = test.not_nil(ask_as("app:approval_guard_no_check_policy", {}, "app:delay_tool")) :: any
                test.eq(refused.details.code, "tool_approval_unchecked")
                test.eq(refused.details.cause, errors.PERMISSION_DENIED)
                test.is_nil(ask_as("app:approval_guard_no_check_policy", nil, "app:approval_marked_tool"))
            end)
        end)
    end)
end

return { run_tests = test.run_cases(define_tests), ask = ask }
