local test = require("test")
local await = require("await")

local CANCEL = "cancel"

local function make(scripted: any): any
    local state = { cancelled = false, calls = {}, selected = 0, warnings = {} }
    local response = { kind = "response", case_receive = function(self: any): any return { channel = self } end }
    local events = { kind = "events", case_receive = function(self: any): any return { channel = self } end }
    local timer = { kind = "timer", case_receive = function(self: any): any return { channel = self } end }
    local future = {
        response = function(): any return response end,
        cancel = function(): (boolean, nil)
            state.cancelled = true
            return true, nil
        end,
    }
    state.deps = {
        funcs = { async = function(id: string, args: any): (any, nil)
            state.calls[#state.calls + 1] = { id = id, args = args }
            return future, nil
        end },
        channel = { select = function(cases: any): any
            state.selected = state.selected + 1
            local step = scripted[state.selected]
            for _, case in ipairs(cases) do
                if case.channel.kind == step.kind then
                    return { channel = case.channel, ok = true, value = step.value }
                end
            end
            error("scripted channel " .. step.kind .. " is not selectable")
        end },
        time = { after = function(duration: string): any
            state.deadline = duration
            return timer
        end },
        process = { events = function(): any return events end,
            event = { CANCEL = CANCEL } },
        logger = { warn = function(_: any, message: string, fields: any): ()
            state.warnings[#state.warnings + 1] = { message = message, fields = fields }
        end },
    }
    return state
end

local function define_tests()
    test.describe("migration await helper", function()
        test.it("returns true when the owner entry answers success", function()
            local state = make({ { kind = "response", value = { data = function(): (any, nil) return true, nil end } } })
            local ok, err = await.wait({ namespace = "mod.a" }, state.deps)
            test.is_nil(err)
            test.eq(ok, true)
            test.eq(state.calls[1].id, "wippy.migration:await_ready")
            test.eq(state.calls[1].args.namespace, "mod.a")
            test.eq(state.cancelled, false)
        end)

        test.it("returns a cancelled answer at once on the process cancel and cancels the wait", function()
            local state = make({ { kind = "events", value = { kind = CANCEL } } })
            local ok, err = await.wait({ namespace = "mod.a" }, state.deps)
            test.is_nil(ok)
            test.eq(err:kind(), errors.CANCELED)
            test.eq(state.cancelled, true)
            test.eq(state.selected, 1)
        end)

        test.it("answers a timeout error at the deadline and cancels the wait", function()
            local state = make({ { kind = "timer", value = true } })
            local ok, err = await.wait({ namespace = "mod.a", timeout_ms = 50 }, state.deps)
            test.is_nil(ok)
            test.eq(err:kind(), errors.TIMEOUT)
            test.eq(state.cancelled, true)
        end)

        test.it("waits 120 s for the migrations by default", function()
            local state = make({ { kind = "response", value = { data = function(): (any, nil) return true, nil end } } })
            local ok, err = await.wait({ namespace = "mod.a" }, state.deps)
            test.is_nil(err)
            test.eq(ok, true)
            test.eq(state.calls[1].args.timeout_ms, 120000)
            test.eq(state.deadline, "125000ms")
        end)

        local function timed_out(): any
            return { kind = "response", value = { data = function(): (any, any)
                return nil, errors.new({ kind = errors.TIMEOUT, retryable = true, message = "migrations still pending" })
            end } }
        end
        local function applied(): any
            return { kind = "response", value = { data = function(): (any, nil) return true, nil end } }
        end

        test.it("keeps waiting when the owner entry answers its slice deadline", function()
            local state = make({ timed_out(), timed_out(), applied() })
            local ok, err = await.wait({ namespace = "mod.a" }, state.deps)
            test.is_nil(err)
            test.eq(ok, true)
            test.eq(#state.calls, 3)
            test.eq(state.warnings[2].fields.waited_ms, 240000)
            test.eq(state.warnings[1].fields.namespace, "mod.a")
        end)

        test.it("keeps waiting when the owner entry does not answer within its slice", function()
            local state = make({ { kind = "timer", value = true }, applied() })
            local ok, err = await.wait({ namespace = "mod.a" }, state.deps)
            test.is_nil(err)
            test.eq(ok, true)
            test.eq(#state.calls, 2)
            test.eq(state.cancelled, true)
        end)

        test.it("ends a continued wait at the process cancel", function()
            local state = make({ timed_out(), { kind = "events", value = { kind = CANCEL } } })
            local ok, err = await.wait({ namespace = "mod.a" }, state.deps)
            test.is_nil(ok)
            test.eq(err:kind(), errors.CANCELED)
            test.eq(#state.calls, 2)
        end)

        test.it("answers the owner's timeout when the caller set a deadline", function()
            local state = make({ timed_out() })
            local ok, err = await.wait({ namespace = "mod.a", timeout_ms = 50 }, state.deps)
            test.is_nil(ok)
            test.eq(err:kind(), errors.TIMEOUT)
            test.eq(#state.calls, 1)
            test.eq(#state.warnings, 0)
        end)

        test.it("answers a non-timeout owner error without continuing", function()
            local failure = errors.new({ kind = errors.INTERNAL, message = "unreadable" })
            local state = make({ { kind = "response", value = { data = function(): (any, any) return nil, failure end } } })
            local ok, err = await.wait({ namespace = "mod.a" }, state.deps)
            test.is_nil(ok)
            test.eq(err:kind(), errors.INTERNAL)
            test.eq(#state.calls, 1)
        end)

        test.it("returns the error the owner entry answered", function()
            local failure = errors.new({ kind = errors.INTERNAL, message = "unreadable" })
            local state = make({ { kind = "response", value = { data = function(): (any, any) return nil, failure end } } })
            local ok, err = await.wait({ namespace = "mod.a" }, state.deps)
            test.is_nil(ok)
            test.eq(err:kind(), errors.INTERNAL)
        end)
    end)
end

local run_cases = test.run_cases(define_tests)

return { run = run_cases }
