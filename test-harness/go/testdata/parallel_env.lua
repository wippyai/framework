local tasks = {}
local timers = {}
local changes = 0
local lines = {}
local spawned = {}
local started = {}
local finished = {}
local running = 0
local max_running = 0
local main_result = nil
local running_at_return = nil
local suite_running = {}
local suite_overlap = false

local function new_channel()
    local ch = { queue = {}, closed = false }
    function ch:send(value)
        table.insert(self.queue, value)
        changes = changes + 1
        return true
    end
    function ch:case_receive()
        return { channel = self }
    end
    function ch:receive()
        local result = channel_select({ self:case_receive() })
        return result.value, result.ok
    end
    function ch:close()
        self.closed = true
        changes = changes + 1
    end
    return ch
end

local function ready(cases)
    for _, case in ipairs(cases) do
        local ch = case.channel
        if #ch.queue > 0 then
            return { channel = ch, value = table.remove(ch.queue, 1), ok = true }
        end
        if ch.closed then
            return { channel = ch, ok = false }
        end
    end
    return nil
end

function channel_select(cases)
    while true do
        local result = ready(cases)
        if result then return result end
        if cases.default then return { default = true } end
        coroutine.yield()
    end
end

local function spawn(fn)
    table.insert(tasks, coroutine.create(fn))
end

local inbox = new_channel()

local function message(topic, data, sender)
    return {
        topic = function() return topic end,
        from = function() return sender end,
        payload = function() return { data = function() return data end } end,
    }
end

local function emit(topic, data, sender)
    inbox:send(message(topic, data, sender))
end

local function wait_until(condition)
    while not condition() do coroutine.yield() end
end

local fixture = {
    sequential = {
        workers = nil,
        suites = { a = { "app:a1", "app:a2" }, b = { "app:b1" } },
        cases = {
            ["app:a1"] = { { "pass", "a1 one" } },
            ["app:a2"] = { { "pass", "a2 one" } },
            ["app:b1"] = { { "pass", "b1 one" } },
        },
        want_code = 0,
        want_max_running = 1,
        want_lines = { "pass a1 one", "pass a2 one", "suite a", "pass b1 one", "suite b" },
    },
    parallel = {
        workers = "2",
        suites = { a = { "app:a1", "app:a2" }, b = { "app:b1" } },
        cases = {
            ["app:a1"] = { { "pass", "a1 one" }, { "fail", "a1 two" } },
            ["app:a2"] = { { "pass", "a2 one" } },
            ["app:b1"] = { { "fail", "b1 one" } },
        },
        wait_for = { ["app:a1"] = "app:b1" },
        want_code = 1,
        want_max_running = 2,
        want_lines = {
            "pass a1 one", "fail a1 two", "pass a2 one", "suite a",
            "fail b1 one", "suite b",
            "failure a > a1 two", "failure b > b1 one",
        },
    },
    invalid_zero = { workers = "0", invalid = true },
    invalid_word = { workers = "two", invalid = true },
    invalid_fraction = { workers = "1.5", invalid = true },
    worker_error = {
        workers = "2",
        suites = { a = { "app:a1", "app:a2" }, b = { "app:b1" } },
        suite_timeouts = { ["app:a1"] = "1m", ["app:a2"] = "2m" },
        cases = { ["app:b1"] = { { "pass", "b1 one" } } },
        want_code = 1,
        want_error = "conflicting suite_timeout for a",
    },
}

local case = fixture[scenario] or error("unknown scenario " .. tostring(scenario))
if case.invalid then
    case.suites = { a = { "app:a1" } }
    case.cases = { ["app:a1"] = { { "pass", "a1 one" } } }
    case.want_code = 1
    case.want_error = "WIPPY_TEST_WORKERS"
end
case.wait_for = case.wait_for or {}
case.suite_timeouts = case.suite_timeouts or {}

local entries = {}
local suite_names = {}
for name in pairs(case.suites) do table.insert(suite_names, name) end
table.sort(suite_names)
local suites = {}
for _, name in ipairs(suite_names) do
    suites[name] = {}
    for order, id in ipairs(case.suites[name]) do
        local entry = { id = id, meta = { suite = name, order = order, suite_timeout = case.suite_timeouts[id] } }
        table.insert(suites[name], entry)
        table.insert(entries, entry)
    end
end

local function run_entry(id, pid)
    local suite = id:match("^app:(%a)")
    running = running + 1
    if running > max_running then max_running = running end
    suite_running[suite] = (suite_running[suite] or 0) + 1
    if suite_running[suite] > 1 then suite_overlap = true end
    started[id] = true
    changes = changes + 1
    local dependency = case.wait_for[id]
    if dependency then
        wait_until(function() return finished[dependency] end)
    end
    local planned = case.cases[id] or {}
    local names = {}
    for _, item in ipairs(planned) do table.insert(names, item[2]) end
    emit("test:update", { type = "test:plan", data = { ref_id = id, suites = { { tests = names } } } }, pid)
    local passed, failed = 0, 0
    for _, item in ipairs(planned) do
        if item[1] == "pass" then
            passed = passed + 1
            emit("test:update", { type = "test:case:pass", data = { ref_id = id, suite = suite, test = item[2] } }, pid)
        else
            failed = failed + 1
            emit("test:update", { type = "test:case:fail", data = { ref_id = id, suite = suite, test = item[2], error = "boom" } }, pid)
        end
    end
    emit("test:update", { type = "test:complete", data = { ref_id = id, total = #planned, passed = passed, failed = failed, skipped = 0 } }, pid)
    running = running - 1
    suite_running[suite] = suite_running[suite] - 1
    finished[id] = true
    emit("runner:control", { kind = "result", ref_id = id, value = true }, pid)
end

local stamp = { sub = function(self) return self end, milliseconds = function() return 0 end }
local function record(line) table.insert(lines, line) end
local display = setmetatable({
    case_pass = function(_, name) record("pass " .. name) end,
    case_fail = function(_, name) record("fail " .. name) end,
    case_skip = function(_, name) record("skip " .. name) end,
    suite_result = function(name) record("suite " .. name) end,
    failures = function(list) for _, f in ipairs(list) do record("failure " .. f.suite .. " > " .. f.test) end end,
    error = function(text) if text ~= "" then record("error " .. text) end end,
}, { __index = function() return function() end end })

local modules = {
    io = { args = function() return nil end },
    env = { get = function(name)
        if name == "WIPPY_TEST_WORKERS" then return case.workers end
        return nil
    end },
    registry = { find = function() return entries end },
    time = {
        now = function() return stamp end,
        MILLISECOND = 1,
        sleep = function() error("runner slept") end,
        after = function(duration)
            local ch = new_channel()
            ch.duration = duration
            table.insert(timers, ch)
            return ch
        end,
    },
    channel = { new = new_channel, select = channel_select },
    discovery = {
        group_by_suite = function() return suites, {} end,
        sorted_keys = function() return suite_names end,
        short_name = function(id) return id:match(":(.+)$") end,
    },
    display = display,
    verdict = actual_verdict,
}

require = function(name) return assert(modules[name], name) end
coroutine.spawn = spawn
process = {
    pid = function() return "runner" end,
    inbox = function() return inbox end,
    spawn = function(_, _, args)
        local id = args.entry_id
        table.insert(spawned, id)
        local pid = "pid:" .. id
        spawn(function() run_entry(id, pid) end)
        return pid
    end,
    send = function(pid)
        emit("runner:control", { kind = "canceled", ref_id = pid:sub(5), cancel_ok = true }, pid)
        return true
    end,
    terminate = function() return true end,
}

function run_scenario(main)
    spawn(function()
        main_result = main()
        running_at_return = running
    end)
    while main_result == nil do
        local before = changes
        local alive = false
        for _, co in ipairs(tasks) do
            if coroutine.status(co) == "suspended" then
                alive = true
                local ok, err = coroutine.resume(co)
                if not ok then error(err, 0) end
            end
        end
        if main_result ~= nil then break end
        if not alive then error("runner has no live task") end
        if changes == before then
            local timer = table.remove(timers, 1)
            if not timer then error("runner deadlocked") end
            timer:send(true)
        end
    end
    return main_result
end

local function has_line(prefix)
    for _, line in ipairs(lines) do
        if line:sub(1, #prefix) == prefix then return true end
    end
    return false
end

function check()
    local got = tostring(main_result)
    assert(got == tostring(case.want_code), "runner returned " .. got .. ", want " .. tostring(case.want_code)
        .. "; lines: " .. table.concat(lines, " | "))
    assert(not suite_overlap, "two entries of one suite ran at once")
    assert(running_at_return == 0, "runner returned while " .. tostring(running_at_return) .. " entries ran")
    if case.want_error then
        assert(has_line("error ") and table.concat(lines, "\n"):find(case.want_error, 1, true),
            "missing error " .. case.want_error .. "; lines: " .. table.concat(lines, " | "))
    end
    if case.invalid then
        assert(#spawned == 0, "runner started " .. #spawned .. " entries with an invalid worker count")
    end
    if case.want_max_running then
        assert(max_running == case.want_max_running,
            "max entries at once " .. max_running .. ", want " .. case.want_max_running)
    end
    if case.want_lines then
        local got_lines = table.concat(lines, " | ")
        local want_lines = table.concat(case.want_lines, " | ")
        assert(got_lines == want_lines, "output\n got: " .. got_lines .. "\nwant: " .. want_lines)
    end
end
