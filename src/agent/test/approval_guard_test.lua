local test = require("test")
local approval_guard = require("approval_guard")

local GUARDED = { [approval_guard.CONTEXT_KEY] = {} }

local function define_tests()
    test.describe("Approval guard", function()
        local entry: any, reads: number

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

        test.it("refuses what asks, naming the tool by title, name or id", function()
            for expected, meta in pairs({ ["Send letter"] = { title = "Send letter", name = "send" }, send = { name = "send" },
                ["app:tool"] = {} }) do
                meta.approval = { required = true }
                entry.meta = meta
                local err = approval_guard.check(GUARDED, "app:tool", {})
                test.eq(err:message(), expected .. " needs your approval and cannot run inside a delegated agent. "
                    .. "Ask the main assistant to do it.")
                test.eq(err:kind(), errors.PERMISSION_DENIED)
                test.eq(err:retryable(), false)
                test.eq(err:details().code, "tool_approval_required")
                test.eq(err:details().tool, "app:tool")
            end
        end)

        test.it("refuses a call it can't check", function()
            local failures = {
                gone = function() return nil end,
                failed = function() return nil, errors.new({ kind = errors.UNAVAILABLE, message = "registry is down" }) end,
                raised = function() error("registry is down") end,
            }
            for label, get in pairs(failures) do
                approval_guard._registry_get = get
                local err = approval_guard.check(GUARDED, "app:tool", {})
                test.eq(err:details().code, "tool_approval_unchecked", label)
                test.eq(err:kind(), errors.PERMISSION_DENIED, label)
                test.eq(err:message(),
                    "app:tool was not run, because it could not be checked whether it needs your approval.", label)
            end
        end)
    end)
end

return test.run_cases(define_tests)
