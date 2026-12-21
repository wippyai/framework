local store = require("store")

-- LLM driver fixture: answers with the scenario a test scripts.
local function load_scenario()
    local s, serr = store.get("app:test_store")
    if serr then return nil, errors.new({ message = "store error: " .. tostring(serr), kind = "Internal" }) end
    local scenario = s:get("model_scenario")
    s:release()
    if not scenario then
        return nil, errors.new({ message = "no model scenario is scripted", kind = "Internal" })
    end
    return scenario, nil
end

-- A scripted call names a tool the request offers, as a model's call does.
local function generate(contract_args)
    local scenario, err = load_scenario()
    if not scenario then return nil, err end

    local offered = {}
    for _, tool in ipairs(contract_args.tools or {}) do offered[tool.name] = true end
    local tool_calls = scenario.tool_calls or {}
    for _, call in ipairs(tool_calls) do
        if not offered[call.name] then
            return nil, errors.new({ message = "scripted tool is not offered: " .. call.name, kind = "Invalid" })
        end
    end

    return {
        success = true,
        result = { content = scenario.content or "", tool_calls = tool_calls },
        tokens = { prompt_tokens = 3, completion_tokens = 2, total_tokens = 5 },
        finish_reason = #tool_calls > 0 and "tool_call" or "stop",
    }
end

local function structured_output()
    local scenario, err = load_scenario()
    if not scenario then return nil, err end
    return {
        success = true,
        result = { data = scenario.data },
        tokens = { prompt_tokens = 3, completion_tokens = 2, total_tokens = 5 },
        finish_reason = "stop",
    }
end

return { generate = generate, structured_output = structured_output }
