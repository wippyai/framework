local channel = require("channel")
local events = require("events")
local system = require("system")
local time = require("time")

local TIMEOUT = "10s"

local function listening(service_id: string): (string?, any?)
    local state, err = system.supervisor.state(service_id)
    if err then return nil, err end
    local port = state.details and state.details:match(":(%d+)$")
    if port then return "http://127.0.0.1:" .. port, nil end
    if state.status == "failed" then return nil, state.details end
    return nil, nil
end

local function url(service_id: string): (string?, any?)
    local updates, sub_err = events.subscribe("supervisor", "service.update")
    if sub_err then return nil, sub_err end
    local inbox = updates:channel()
    local deadline = time.after(TIMEOUT)
    while true do
        local address, err = listening(service_id)
        if address or err then
            updates:close()
            return address, err
        end
        local received = channel.select({inbox:case_receive(), deadline:case_receive()})
        if not received.ok or received.channel ~= inbox then
            updates:close()
            return nil, "service " .. service_id .. " does not report a listening address"
        end
    end
end

return {url = url}
