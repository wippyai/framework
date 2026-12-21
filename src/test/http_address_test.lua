local channel = require("channel")
local events = require("events")
local system = require("system")
local test = require("test")
local http_address = require("http_address")

local SERVICE = "wippy.test:gateway"

local function restart()
    local updates = assert(events.subscribe("supervisor", "service.update"))
    local inbox = updates:channel()
    local ok, err = pcall(function()
        assert(events.send("supervisor", "service.stop", SERVICE))
        while true do
            local state = assert(system.supervisor.state(SERVICE))
            if state.status ~= "running" and state.desired == "stopped" then break end
            assert(inbox:receive())
        end
        assert(events.send("supervisor", "service.start", SERVICE))
    end)
    updates:close()
    if not ok then error(err, 0) end
end

local function define_tests()
    test.describe("http address", function()
        test.it("reports the listening address of a service that was just started", function()
            restart()
            local url, err = http_address.url(SERVICE)
            test.is_nil(err)
            test.not_nil(url and url:match("^http://127%.0%.0%.1:%d+$"))
        end)

        test.it("answers an unknown service with an error", function()
            local url, err = http_address.url("wippy.test:missing")
            test.is_nil(url)
            test.not_nil(err)
        end)
    end)
end

return {run = test.run_cases(define_tests)}
