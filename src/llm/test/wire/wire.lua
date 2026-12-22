local http_client = require("http_client")
local json = require("json")
local store = require("store")
local time = require("time")
local uuid = require("uuid")

local wire = {}

local ADDRESS = "http://127.0.0.1:19180/wire/"

local function scripts()
    local instance, err = store.get("app:wire_store")
    if err then error(tostring(err)) end
    return instance
end

-- The test run does not wait for services to listen.
local listening = false
local function await_listener()
    if listening then return end
    local failure = nil
    for _ = 1, 100 do
        local response, err = http_client.get(ADDRESS .. "ready/probe")
        if response then
            listening = true
            return
        end
        failure = err
        time.sleep("50ms")
    end
    error("wire server does not listen: " .. tostring(failure))
end

-- Scripts the replies of a new scenario, one per arriving request with the last one
-- repeating, and returns the scenario whose url stands in for a vendor host.
function wire.serve(...)
    await_listener()
    local id = uuid.v4()
    local instance = scripts()
    instance:set("script:" .. id, { ... })
    instance:release()
    return {
        url = ADDRESS .. id,
        requests = function()
            local reader = scripts()
            local seen = reader:get("seen:" .. id) or {}
            reader:release()
            return seen
        end,
    }
end

function wire.json_reply(body: any, status: integer?, headers: {[string]: string}?)
    local all = { ["Content-Type"] = "application/json" }
    for name, value in pairs(headers or {}) do all[name] = value end
    return { status = status or 200, headers = all, body = json.encode(body) }
end

-- Server-sent events in wire order; an event without a name is a bare data line.
function wire.sse(events, newline: string?)
    local eol = newline or "\n"
    local parts = {}
    for _, event in ipairs(events) do
        local data = type(event.data) == "string" and event.data or json.encode(event.data)
        local name = event.event and ("event: " .. event.event .. eol) or ""
        parts[#parts + 1] = name .. "data: " .. data .. eol .. eol
    end
    return table.concat(parts)
end

-- Consecutive pieces of `size` bytes, so reads end inside events, lines and characters.
function wire.cut(body: string, size: integer): {string}
    local pieces = {}
    for first = 1, #body, size do
        pieces[#pieces + 1] = body:sub(first, first + size - 1)
    end
    return pieces
end

function wire.stream_reply(pieces: {string}, extra: {[string]: any}?)
    local reply: {[string]: any} = {
        headers = { ["Content-Type"] = "text/event-stream" },
        pieces = pieces,
        gap = "3ms",
    }
    for key, value in pairs(extra or {}) do reply[key] = value end
    return reply
end

-- Collects what a handler streams to this process under `topic`.
function wire.inbox(topic: string)
    local messages = process.listen(topic)
    return function()
        local chunks = {}
        while true do
            local quiet = time.after("100ms")
            local result = channel.select({ messages:case_receive(), quiet:case_receive() })
            if result.channel == quiet then break end
            chunks[#chunks + 1] = result.value
        end
        process.unlisten(messages)
        return chunks
    end
end

return wire
