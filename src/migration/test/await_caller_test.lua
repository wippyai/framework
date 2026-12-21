local test = require("test")
local registry = require("registry")

local function define_tests()
    test.describe("migration await caller policy", function()
        test.it("allows funcs.call on the wait entry only", function()
            local entry, err = registry.get("wippy.migration:await_caller")
            test.is_nil(err)
            test.eq(entry.kind, "security.policy")
            local policy = entry.data.policy
            test.eq(policy.resources, "wippy.migration:await_ready")
            test.eq(#policy.actions, 1)
            test.eq(policy.actions[1], "funcs.call")
            test.eq(policy.effect, "allow")
        end)
    end)
end

return { run = test.run_cases(define_tests) }
