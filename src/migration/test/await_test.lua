local test = require("test")
local await = require("await")

local CANCEL = "cancel"

local function make(scripted: any): any
    local state = { cancelled = false, calls = {}, selected = 0 }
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
