local funcs = require("funcs")
local channel = require("channel")
local time = require("time")
local process = require("process")
local logger = require("logger")

-- Longest single call to the owner entry. A wait without an explicit deadline
-- repeats such calls until the migrations are applied.
local SLICE_MS = 120000

local await = {}

-- Waits until the migrations of options.namespace are applied.
-- The wait runs in wippy.migration:await_ready with the migration module's own
-- access, so the caller needs no registry or database access.
-- Without options.timeout_ms the wait continues for as long as the migrations
-- are pending, so a service never gives up on a slow migration; it ends on
-- success, on the caller's process cancel, or on an error the owner entry
-- answered. With options.timeout_ms the wait also ends at that deadline.
-- Answers (true, nil) or (nil, err) with errors.TIMEOUT, errors.CANCELED or the
-- error the owner entry answered.
function await.wait(options: any?, deps: any?): (boolean?, any?)
    options = options or {}
    deps = deps or {}
    local calls = deps.funcs or funcs
    local select_channel = deps.channel or channel
    local clock = deps.time or time
    local proc = deps.process or process
    local log = deps.logger or logger
    local bounded = options.timeout_ms ~= nil
    local timeout_ms = options.timeout_ms or SLICE_MS
    local waited_ms = 0

    while true do
        local future, start_err = calls.async("wippy.migration:await_ready", {
            namespace = options.namespace,
            timeout_ms = timeout_ms,
        })
        if start_err or not future then
            return nil, errors.new({ kind = errors.UNAVAILABLE, retryable = true,
                message = "migration wait could not start: " .. tostring(start_err) })
        end

        local response = future:response()
        local events = proc.events()
        local deadline = clock.after(tostring(timeout_ms + 5000) .. "ms")
        local selected: any = nil
        while true do
            selected = select_channel.select({
                response:case_receive(),
                events:case_receive(),
                deadline:case_receive(),
            })
            if selected.channel ~= events then break end
            local event = selected.value
            if event and event.kind == proc.event.CANCEL then break end
        end

        if selected.channel == response then
            if selected.ok == false or selected.value == nil then
                return nil, errors.new({ kind = errors.UNAVAILABLE, retryable = true,
                    message = "migration wait response channel closed" })
            end
            local value, data_err = selected.value:data()
            if not data_err then return value == true or nil, nil end
            if bounded or not errors.is(data_err, errors.TIMEOUT) then return nil, data_err end
        else
            future:cancel()
            if selected.channel == events then
                return nil, errors.new({ kind = errors.CANCELED, message = "migration wait cancelled" })
            end
            if bounded then
                return nil, errors.new({ kind = errors.TIMEOUT, retryable = true,
                    message = "migration wait deadline of " .. tostring(timeout_ms) .. "ms passed" })
            end
        end

        waited_ms = waited_ms + timeout_ms
        log:warn("migrations are still pending; the wait continues", {
            namespace = options.namespace, waited_ms = waited_ms })
    end
end

return await
