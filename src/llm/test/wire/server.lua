local http = require("http")
local store = require("store")
local time = require("time")

-- Plays the replies a test scripts for one scenario and records what arrives on the wire.
local function handler()
    local req, req_err = http.request()
    local res, res_err = http.response()
    if not req or not res then error(tostring(req_err or res_err)) end

    local scenario = req:param("scenario")
    local scripts, store_err = store.get("app:wire_store")
    if store_err then error(tostring(store_err)) end

    local script = scripts:get("script:" .. scenario)
    if not script then
        scripts:release()
        res:set_status(599)
        res:write("no script for scenario " .. tostring(scenario))
        return
    end

    local headers = {}
    for name, value in pairs(req:headers()) do headers[string.lower(name)] = value end
    local seen = scripts:get("seen:" .. scenario) or {}
    -- A model route matches only when the model id arrives as one path segment.
    local model = req:param("model")
    seen[#seen + 1] = {
        method = req:method(),
        model = model,
        path = model and ("/model/{model}/" .. req:param("operation")) or ("/" .. req:param("path")),
        host = req:host(),
        query = req:query_params(),
        headers = headers,
        body = req:has_body() and req:body() or "",
    }
    scripts:set("seen:" .. scenario, seen)
    scripts:release()

    local reply = script[math.min(#seen, #script)]
    if reply.delay then time.sleep(reply.delay) end

    res:set_status(reply.status or 200)
    for name, value in pairs(reply.headers or {}) do res:set_header(name, value) end
    res:set_transfer("chunked")
    for i, piece in ipairs(reply.pieces or { reply.body or "" }) do
        if i > 1 and reply.gap then time.sleep(reply.gap) end
        if res:write(piece) then return end
        res:flush()
    end
    if reply.stall then time.sleep(reply.stall) end
end

return { handler = handler }
