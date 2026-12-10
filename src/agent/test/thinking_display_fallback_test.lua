local test = require("test")
local agent = require("agent")

local function define_tests()
    describe("Agent thinking display fallback", function()
        it("uses the registry display when the agent option is not a string", function()
            for _, value in ipairs({ true, false, 42, {} }) do
                local instance, err = agent.new({
                    id = "display-fallback", model = "fixture", tools = {},
                    thinking_display = "summarized", agent_options = { thinking_display = value }
                })
                test.is_nil(err)
                test.eq(instance.thinking_display, "summarized")
            end
        end)
    end)
end

return test.run_cases(define_tests)
