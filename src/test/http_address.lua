local system = require("system")

local function url(service_id: string): (string?, any?)
    local state, err = system.supervisor.state(service_id)
    if err then return nil, err end
    local port = state.details and state.details:match(":(%d+)$")
    if not port then return nil, "service " .. service_id .. " does not report a listening address" end
    return "http://127.0.0.1:" .. port, nil
end

return {url = url}
