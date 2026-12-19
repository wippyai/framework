local funcs = require("funcs")
local channel = require("channel")
local time = require("time")
local process = require("process")

local DEFAULT_TIMEOUT_MS = 120000

local await = {}

-- Waits until the migrations of options.namespace are applied.
-- The wait runs in wippy.migration:await_ready with the migration module's own
-- access, so the caller needs no registry or database access. The wait ends on
-- success, on the deadline, or on the caller's process cancel. Answers
-- (true, nil) or (nil, err) with errors.TIMEOUT, errors.CANCELED or the
-- error the owner entry answered.
function await.wait(options: any?, deps: any?): (boolean?, any?)
    options = options or {}
    deps = deps or {}
    local calls = deps.funcs or funcs
    local select_channel = deps.channel or channel
    local clock = deps.time or time
    local proc = deps.process or process
    local timeout_ms = options.timeout_ms or DEFAULT_TIMEOUT_MS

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
        if data_err then return nil, data_err end
        return value == true or nil, nil
    end

    future:cancel()
    if selected.channel == events then
        return nil, errors.new({ kind = errors.CANCELED, message = "migration wait cancelled" })
    end
    return nil, errors.new({ kind = errors.TIMEOUT, retryable = true,
        message = "migration wait deadline of " .. tostring(timeout_ms) .. "ms passed" })
end

return await
