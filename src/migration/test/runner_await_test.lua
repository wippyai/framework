local test = require("test")
local time = require("time")
local runner = require("runner")

local function define_tests()
    test.describe("await", function()
        test.it("returns at once when the namespace has nothing pending", function()
            local instance = runner.setup("app:db")
            instance.find_migrations = function()
                return {
                    { id = "mod.a:one", applied = true },
                    { id = "other:two", applied = false },
                }
            end
            local ok, err = instance:await({ namespace = "mod.a", timeout_ms = 500 })
            test.is_nil(err)
            test.eq(ok, true)
        end)

        test.it("waits while a migration of the namespace is pending and proceeds once applied", function()
            local instance = runner.setup("app:db")
            local started = time.now()
            local reads = 0
            instance.find_migrations = function()
                reads = reads + 1
                local applied = time.now():sub(started):milliseconds() >= 150
                return { { id = "mod.a:one", applied = applied } }
            end
            local ok, err = instance:await({ namespace = "mod.a", timeout_ms = 5000, interval_ms = 20 })
            test.is_nil(err)
            test.eq(ok, true)
            test.ok(reads > 1)
            test.ok(time.now():sub(started):milliseconds() >= 150)
        end)

        test.it("answers a timeout error when migrations stay pending past the deadline", function()
            local instance = runner.setup("app:db")
            instance.find_migrations = function()
                return { { id = "mod.a:one", applied = false } }
            end
            local ok, err = instance:await({ namespace = "mod.a", timeout_ms = 100, interval_ms = 20 })
            test.is_nil(ok)
            test.ok(err ~= nil)
            test.eq(err:kind(), errors.TIMEOUT)
        end)

        test.it("answers an internal error when discovery fails", function()
            local instance = runner.setup("app:db")
            instance.find_migrations = function()
                return nil, "registry discovery failed"
            end
            local ok, err = instance:await({ namespace = "mod.a", timeout_ms = 100 })
            test.is_nil(ok)
            test.ok(err ~= nil)
            test.eq(err:kind(), errors.INTERNAL)
        end)
    end)
end

local run_cases = test.run_cases(define_tests)

return { run = run_cases }
