local test = require("test")
local tool_caller = require("tool_caller")

-- The real caller and real registry tools under the approval guard: the
-- context key a host sets on work that an agent started and where nobody can
-- be asked.

local KEY = "tool_approval_guard"
local MARKED, PLAIN, ACTIONS = "app:approval_marked_tool", "app:delay_tool", "app:approval_actions_tool"
local REFUSED = "Send letter needs your approval, and nobody can be asked inside delegated work or a workflow. "
    .. "Ask the main assistant to do it."

local function define_tests()
    describe("Tool caller under the approval guard", function()
        local function call(registry_id: string, args: any, context: any, setup: any?): any
            local caller = tool_caller.new()
            if setup then setup(caller) end
            local validated, validate_err = caller:validate({
                { id = "call-1", name = "call", registry_id = registry_id, arguments = args },
            })
            test.is_nil(validate_err)
            local results, err = caller:execute(context, validated)
            test.is_nil(err)
            return results["call-1"]
        end

        local function refused(result: any, code: string, label: string?)
            test.is_nil(result.result, label)
            test.not_nil(result.error, label)
            test.eq(errors.is(result.error, errors.PERMISSION_DENIED), true, label)
            test.eq(result.error:details().code, code, label)
        end

        it("refuses a marked tool with a typed error the agent can explain", function()
            local result = call(MARKED, { message = "hi" }, { [KEY] = {} })
            refused(result, "tool_approval_required")
            test.eq(result.error:message(), REFUSED)
            test.eq(result.error:retryable(), false)
        end)

        it("refuses it in both strategies", function()
            for _, strategy in ipairs({ tool_caller.STRATEGY.PARALLEL, tool_caller.STRATEGY.SEQUENTIAL }) do
                refused(call(MARKED, { message = "hi" }, { [KEY] = {} }, function(caller)
                    caller:set_strategy(strategy)
                end), "tool_approval_required", strategy)
            end
        end)

        it("counts the key as set whatever its value", function()
            for label, value in pairs({ ["false"] = false, table = {}, text = "" }) do
                refused(call(MARKED, { message = "hi" }, { [KEY] = value }), "tool_approval_required", label)
            end
        end)

        it("runs a marked tool without the guard, and an unmarked one with it", function()
            test.eq(call(MARKED, { message = "hi" }, {}).result.message, "hi")
            local plain = call(PLAIN, { message = "hi" }, { [KEY] = {} })
            test.is_nil(plain.error)
            test.eq(plain.result.message, "hi")
            test.not_nil(plain.result.context_received[KEY], "the tool's own children inherit the guard")
        end)

        it("follows the listed actions of a tool that asks only for some", function()
            refused(call(ACTIONS, { message = "x", action = "delete" }, { [KEY] = {} }), "tool_approval_required")
            test.eq(call(ACTIONS, { message = "x", action = "list" }, { [KEY] = {} }).result.message, "x")
        end)

        it("runs a marked tool when the host has asked already, and still hands the guard on", function()
            local result = call(MARKED, { message = "hi" }, { [KEY] = {} }, function(caller)
                caller:set_approval_decided(true)
            end)
            test.is_nil(result.error)
            test.not_nil(result.result.context_received[KEY])
            test.eq(tool_caller.FEATURES.approval_guard, 1)
        end)
    end)
end

return test.run_cases(define_tests)
