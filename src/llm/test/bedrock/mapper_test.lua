local mapper = require("mapper")
local prompt = require("prompt")
local output = require("output")
local json = require("json")

local same = require("deep_equal")

local function define_tests()
    describe("Bedrock Converse Mapper", function()

        describe("Positional notes", function()
            local function text(value)
                return { { type = "text", text = value } }
            end

            local function note(role, value)
                return { role = role, content = text(value), metadata = { preserve_position = true } }
            end

            it("renders a positional note as a text block after the preceding user content", function()
                for _, role in ipairs({ "system", "developer" }) do
                    local mapped, err = mapper.map_messages({
                        { role = "system", content = text("Base") },
                        { role = "user", content = text("Question") },
                        note(role, "The current date and time is Tuesday."),
                    })
                    test.is_nil(err)
                    assert(mapped)
                    test.eq(#mapped.system, 1)
                    test.eq(mapped.system[1].text, "Base")
                    test.eq(#mapped.messages, 1)
                    local content = mapped.messages[1].content
                    test.eq(#content, 2)
                    test.eq(content[1].text, "Question")
                    test.eq(content[2].text, role == "developer" and "<developer-instruction>The current date and time is Tuesday.</developer-instruction>"
                        or "The current date and time is Tuesday.")
                end
            end)

            it("appends a positional note after the tool results of the same user turn", function()
                local mapped, err = mapper.map_messages({
                    { role = "user", content = text("Question") },
                    { role = "function_call", content = {}, function_call = { id = "call_1", name = "lookup", arguments = "{}" } },
                    { role = "function_result", name = "lookup", function_call_id = "call_1", content = text("found") },
                    note("system", "Reminder"),
                })
                test.is_nil(err)
                assert(mapped)
                test.is_nil(mapped.system)
                test.eq(#mapped.messages, 3)
                local content = mapped.messages[3].content
                test.eq(#content, 2)
                test.not_nil(content[1].toolResult)
                test.eq(content[2].text, "Reminder")
            end)

            it("keeps the system blocks identical when the note text changes", function()
                local function build(note_text)
                    return assert(mapper.map_messages({
                        { role = "system", content = text("Base") },
                        { role = "cache_marker", marker_id = "agent" },
                        { role = "user", content = text("Question") },
                        note("system", note_text),
                    }))
                end
                local first, second = build("Monday 09:00"), build("Tuesday 10:30")
                test.eq(#first.system, 2)
                test.eq(#second.system, 2)
                test.eq(second.system[1].text, first.system[1].text)
                test.eq(second.system[2].cachePoint.type, first.system[2].cachePoint.type)
                test.eq(first.messages[1].content[2].text, "Monday 09:00")
                test.eq(second.messages[1].content[2].text, "Tuesday 10:30")
            end)

            it("keeps a cache point on the user block before the note", function()
                local mapped = assert(mapper.map_messages({
                    { role = "system", content = text("Base") },
                    { role = "user", content = text("Question") },
                    { role = "cache_marker", marker_id = "conversation_tail" },
                    note("developer", "Recalled memory"),
                }))
                local content = mapped.messages[1].content
                test.eq(#content, 3)
                test.eq(content[1].text, "Question")
                test.eq(content[2].cachePoint.type, "default")
                test.eq(content[3].text, "<developer-instruction>Recalled memory</developer-instruction>")
            end)

            local function same(a, b)
                if type(a) ~= "table" or type(b) ~= "table" then return a == b end
                for k, v in pairs(a) do
                    if k ~= "cache_control" and k ~= "cachePoint" and not same(v, b[k]) then return false end
                end
                for k in pairs(b) do
                    if k ~= "cache_control" and k ~= "cachePoint" and a[k] == nil then return false end
                end
                return true
            end

            -- Every block of the earlier request appears unchanged, in order, in the later one.
            local function assert_prefix(earlier, later, label)
                test.is_true(same(earlier.system, later.system), label .. ": system")
                for m, message in ipairs(earlier.messages) do
                    local other = later.messages[m]
                    test.not_nil(other, label .. ": message " .. m)
                    test.eq(other.role, message.role, label .. ": role " .. m)
                    local b2 = 0
                    for _, block in ipairs(message.content) do
                        if not block.cachePoint then
                            b2 = b2 + 1
                            while other.content[b2] and other.content[b2].cachePoint do b2 = b2 + 1 end
                            test.is_true(same(block, other.content[b2]), label .. ": message " .. m .. " block " .. b2)
                        end
                    end
                end
            end

            local function shapes()
                return {
                    first = {
                        { role = "system", content = text("Base") },
                        note("developer", "Resumed from checkpoint"),
                        { role = "user", content = text("Continue") },
                    },
                    after_assistant = {
                        { role = "user", content = text("Question") },
                        { role = "assistant", content = text("Answer") },
                        note("developer", "Stopped by the user"),
                    },
                    after_result = {
                        { role = "user", content = text("Question") },
                        { role = "function_call", content = {}, function_call = { id = "call_1", name = "lookup", arguments = "{}" } },
                        { role = "function_result", name = "lookup", function_call_id = "call_1", content = text("found") },
                        note("system", "Reminder"),
                    },
                }
            end

            it("wraps developer text in its own developer-instruction block", function()
                for _, metadata in ipairs({ { preserve_position = true }, {} }) do
                    local mapped = assert(mapper.map_messages({
                        { role = "user", content = text("Question") },
                        { role = "developer", content = text("Be concise"), metadata = metadata },
                    }))
                    local content = mapped.messages[1].content
                    test.eq(#content, 2)
                    test.eq(content[1].text, "Question")
                    test.eq(content[2].text, "<developer-instruction>Be concise</developer-instruction>")
                end
            end)

            it("renders positional system notes as plain text", function()
                local mapped = assert(mapper.map_messages({
                    { role = "user", content = text("Question") },
                    note("system", "The current date and time is Tuesday."),
                }))
                test.eq(mapped.messages[1].content[2].text, "The current date and time is Tuesday.")
            end)

            it("opens a user turn for a positional note that follows no user turn", function()
                for label, history in pairs(shapes()) do
                    local mapped, err = mapper.map_messages(history)
                    test.is_nil(err, label)
                    assert(mapped)
                    test.is_true(mapped.system == nil or #mapped.system <= 1, label)
                    local note_text = nil
                    for _, message in ipairs(history) do
                        if message.metadata and message.metadata.preserve_position then
                            note_text = message.content[1].text
                        end
                    end
                    local found = nil
                    for m, message in ipairs(mapped.messages) do
                        for b, block in ipairs(message.content) do
                            if block.text == note_text or block.text == prompt.developer_instruction(note_text) then
                                found = { m = m, b = b, role = message.role }
                            end
                        end
                    end
                    test.not_nil(found, label)
                    test.eq(found.role, "user", label)
                    if label ~= "after_result" then
                        test.eq(found.b, 1, label .. ": the note opens its own turn")
                    end
                end
            end)

            it("keeps earlier assistant output unchanged when a positional note follows it", function()
                local mapped = assert(mapper.map_messages(shapes().after_assistant))
                test.eq(mapped.messages[2].role, "assistant")
                test.eq(#mapped.messages[2].content, 1)
                test.eq(mapped.messages[3].role, "user")
                test.eq(mapped.messages[3].content[1].text, "<developer-instruction>Stopped by the user</developer-instruction>")
            end)

            it("renders each positional note shape as a stable prefix of the next request", function()
                for label, history in pairs(shapes()) do
                    local later = {}
                    for i, message in ipairs(history) do later[i] = message end
                    table.insert(later, { role = "assistant", content = text("Next answer") })
                    table.insert(later, { role = "user", content = text("Next question") })
                    local earlier_mapped = assert(mapper.map_messages(history))
                    local later_mapped = assert(mapper.map_messages(later))
                    assert_prefix(earlier_mapped, later_mapped, label)
                end
            end)

            it("renders developer guidance as user text instead of system blocks", function()
                local function build(guidance)
                    return assert(mapper.map_messages({
                        { role = "system", content = text("Base") },
                        { role = "user", content = text("Question") },
                        { role = "developer", content = text(guidance) },
                    }))
                end
                local first, second = build("Step one guidance"), build("Step two guidance")
                for _, mapped in ipairs({ first, second }) do
                    test.eq(#mapped.system, 1)
                    test.eq(mapped.system[1].text, "Base")
                    test.eq(#mapped.messages, 1)
                    test.eq(mapped.messages[1].role, "user")
                    test.eq(mapped.messages[1].content[1].text, "Question")
                end
                test.eq(first.messages[1].content[2].text, "<developer-instruction>Step one guidance</developer-instruction>")
                test.eq(second.messages[1].content[2].text, "<developer-instruction>Step two guidance</developer-instruction>")
            end)
        end)

        describe("Payment and quota classification", function()
            it("classifies HTTP 402 as non-retryable payment_required", function()
                for _, message in ipairs({ "Payment required", "Network quota unavailable", "Maximum allowed tokens" }) do
                    local input = { status_code = 402, message = message }
                    local kind, returned_message, details = mapper.classify_error(input)
                    test.eq(kind, "payment_required")
                    test.eq(returned_message, message)
                    test.eq(details.status_code, 402)
                    local err = output.errors.generate({ _provider_id = "bedrock" })
                        :classifier(mapper.classify_error):from(input):build()
                    test.eq(err:retryable(), false)
                    test.eq(err:message(), message)
                    test.eq(err:details().error_type, "payment_required")
                end
            end)

            it("classifies machine-readable exhausted quota on HTTP 429 as non-retryable", function()
                for _, field in ipairs({ "code", "type" }) do
                    local input = { status_code = 429, message = "Quota exhausted" }
                    input.error = { [field] = "insufficient_quota", message = input.message }
                    local kind, message, details = mapper.classify_error(input)
                    test.eq(kind, "payment_required")
                    test.eq(message, input.message)
                    test.eq(details.status_code, 429)
                    local err = output.errors.generate({ _provider_id = "bedrock" })
                        :classifier(mapper.classify_error):from(input):build()
                    test.eq(err:retryable(), false)
                    test.eq(err:details().error_type, "payment_required")
                end
            end)

            it("keeps ordinary and unknown HTTP 429 errors retryable", function()
                for _, input in ipairs({
                    { status_code = 429, message = "Rate limit exceeded" },
                    { status_code = 429, message = "Quota exceeded" },
                    { status_code = 429, message = "Rate limited", code = "unknown_quota_code" },
                }) do
                    local kind, message = mapper.classify_error(input)
                    test.eq(kind, "rate_limit_exceeded")
                    test.eq(message, input.message)
                    local err = output.errors.generate({ _provider_id = "bedrock" })
                        :classifier(mapper.classify_error):from(input):build()
                    test.eq(err:retryable(), true)
                end
            end)

            it("keeps other HTTP status classifications with quota metadata", function()
                for _, case in ipairs({
                    { status = 400, kind = "invalid_request" },
                    { status = 401, kind = "authentication_error" },
                    { status = 403, kind = "authentication_error" },
                    { status = 404, kind = "model_error" },
                    { status = 500, kind = "server_error" },
                    { status = 503, kind = "server_error" },
                    { status = 418, kind = "server_error" },
                }) do
                    local kind, message = mapper.classify_error({
                        status_code = case.status, message = "Provider error",
                        code = "insufficient_quota", type = "insufficient_quota",
                    })
                    test.eq(kind, case.kind)
                    test.eq(message, "Provider error")
                end
            end)
        end)
        it("preserves explicit failure status in tool results", function()
            for _, failed in ipairs({ false, true }) do
                local mapped = mapper.map_messages({{ role = "function_result", name = "lookup",
                    function_call_id = "call-1", content = "denied", is_error = failed }})
                local result = mapped.messages[1].content[1].toolResult
                test.eq(result.toolUseId, "call-1")
                test.eq(result.content[1].text, "denied")
                test.eq(result.status, failed and "error" or "success")
            end
        end)

        describe("Declared thinking", function()
            it("encodes adaptive thinking and shared effort levels without a budget", function()
                for _, case in ipairs({ { 1, "low" }, { 20, "medium" }, { 51, "high" }, { 80, "xhigh" }, { 100, "max" } }) do
                    local config, fields = mapper.map_options({ thinking_effort = case[1] }, { thinking = "adaptive" })
                    test.eq(fields.thinking.type, "adaptive")
                    test.is_nil(fields.thinking.budget_tokens)
                    test.eq(fields.output_config.effort, case[2])
                    test.is_nil(config.temperature)
                    test.is_nil(config.maxTokens)
                end
            end)
            it("reports budget temperature adjustments and never sends the dropped value", function()
                local config, fields, adjusted = mapper.map_options({ thinking_effort = 50, temperature = 0.4 }, { thinking = "budget" })
                test.is_nil(config.temperature)
                test.eq(fields.thinking.type, "enabled")
                test.eq(adjusted.temperature.requested, 0.4)
                test.is_nil(adjusted.temperature.sent)
            end)
            it("sends the caller's temperature of 1 unchanged and reports nothing", function()
                local config, fields, adjusted = mapper.map_options({ thinking_effort = 50, temperature = 1 }, { thinking = "budget" })
                test.eq(config.temperature, 1)
                test.is_nil(adjusted.temperature)
            end)
            it("drops and reports the sampling values Claude rejects in every thinking mode", function()
                for _, mode in ipairs({ "budget", "adaptive", "always" }) do
                    local config, fields, adjusted = mapper.map_options({ thinking_effort = 50, temperature = 0.4,
                        top_p = 0.9, top_k = 40 }, { thinking = mode })
                    test.is_nil(config.temperature, mode)
                    test.is_nil(config.topP, mode)
                    test.is_nil(fields.top_k, mode)
                    test.eq(adjusted.temperature.requested, 0.4, mode)
                    test.eq(adjusted.top_p.requested, 0.9, mode)
                    test.eq(adjusted.top_k.requested, 40, mode)
                    local kept, _, unadjusted = mapper.map_options({ thinking_effort = 50, temperature = 1 }, { thinking = mode })
                    test.eq(kept.temperature, 1, mode)
                    test.is_nil(next(unadjusted), mode)
                    local accepted, _, unchanged = mapper.map_options({ thinking_effort = 50, top_p = 0.99 }, { thinking = mode })
                    test.eq(accepted.topP, 0.99, mode)
                    test.is_nil(next(unchanged), mode)
                end
            end)
            it("keeps the sampling values of an adaptive caller that asks for no thinking", function()
                local config, fields, adjusted = mapper.map_options({ temperature = 0.4, top_p = 0.9, top_k = 40 }, { thinking = "adaptive" })
                test.eq(config.temperature, 0.4)
                test.eq(config.topP, 0.9)
                test.eq(fields.top_k, 40)
                test.is_nil(next(adjusted))
            end)
            it("sends the adaptive thinking object without an effort for always at no effort", function()
                for _, options in ipairs({ {}, { thinking_effort = 0 } }) do
                    local config, fields, _, err = mapper.map_options(options, { thinking = "always" })
                    test.is_nil(err)
                    test.eq(fields.thinking.type, "adaptive")
                    test.is_nil(fields.output_config)
                    test.is_nil(config.maxTokens)
                end
            end)
            it("encodes always with a positive effort exactly as adaptive", function()
                local _, always = mapper.map_options({ thinking_effort = 80 }, { thinking = "always" })
                local _, adaptive = mapper.map_options({ thinking_effort = 80 }, { thinking = "adaptive" })
                test.eq(always.output_config.effort, "xhigh")
                test.is_true(same(always, adaptive))
            end)
            it("omits thinking for none and zero adaptive effort", function()
                for _, thinking in ipairs({ "none", "adaptive" }) do
                    local config, fields = mapper.map_options({ thinking_effort = thinking == "none" and 50 or 0 }, { thinking = thinking })
                    test.is_nil(fields.thinking)
                    test.is_nil(fields.output_config)
                    test.is_nil(config.temperature)
                end
            end)
        end)

        describe("Capability validation", function()
            it("rejects structured_output = native, which Bedrock cannot honor", function()
                local _, _, _, err = mapper.map_options({}, { structured_output = "native" })
                test.contains(err, "Bedrock")
                test.contains(err, "structured_output")
                test.contains(err, "native")
                test.contains(err, "tool")
            end)

            it("rejects a declared deferred_tools = true, which Bedrock cannot honor", function()
                local _, _, _, err = mapper.map_options({}, { deferred_tools = true })
                test.contains(err, "Bedrock")
                test.contains(err, "deferred_tools = true")
                local _, _, _, accepted = mapper.map_options({}, { deferred_tools = false })
                test.is_nil(accepted)
            end)
        end)

        describe("map_messages", function()
            it("should map user messages to Converse format", function()
                local result = mapper.map_messages({
                    { role = "user", content = { { type = "text", text = "Hello" } } }
                })

                test.eq(#result.messages, 1)
                test.eq(result.messages[1].role, "user")
                test.eq((result.messages[1].content[1] :: any).text, "Hello")
                test.is_nil(result.system)
            end)

            it("should extract system messages", function()
                local result = mapper.map_messages({
                    { role = "system", content = "You are helpful" },
                    { role = "user", content = { { type = "text", text = "Hi" } } }
                })

                test.eq(#result.messages, 1)
                test.not_nil(result.system)
                test.eq((result.system[1] :: any).text, "You are helpful")
            end)

            it("should map function_call to assistant toolUse", function()
                local result = mapper.map_messages({
                    { role = "user", content = { { type = "text", text = "Weather?" } } },
                    {
                        role = "function_call",
                        function_call = {
                            id = "call_123",
                            name = "get_weather",
                            arguments = { location = "NYC" }
                        }
                    }
                })

                test.eq(#result.messages, 2)
                test.eq(result.messages[2].role, "assistant")
                local tool_use_block = result.messages[2].content[1] :: any
                test.not_nil(tool_use_block.toolUse)
                test.eq(tool_use_block.toolUse.name, "get_weather")
                test.eq(tool_use_block.toolUse.toolUseId, "call_123")
            end)

            it("should map function_result to user toolResult", function()
                local result = mapper.map_messages({
                    { role = "user", content = { { type = "text", text = "Weather?" } } },
                    {
                        role = "function_call",
                        function_call = { id = "call_1", name = "get_weather", arguments = { location = "NYC" } }
                    },
                    {
                        role = "function_result",
                        content = "Sunny, 72F",
                        function_call_id = "call_1"
                    }
                })

                test.eq(#result.messages, 3)
                test.eq(result.messages[3].role, "user")
                local tool_result_block = result.messages[3].content[1] :: any
                test.not_nil(tool_result_block.toolResult)
                test.eq(tool_result_block.toolResult.toolUseId, "call_1")
            end)

            it("should put the history checkpoint after a tool result", function()
                local result = mapper.map_messages({
                    { role = "user", content = "Weather?" },
                    { role = "function_call", function_call = {
                        id = "call_1", name = "weather", arguments = { city = "NYC" }
                    } },
                    { role = "function_result", function_call_id = "call_1", content = "Sunny" },
                    { role = "cache_marker", marker_id = "history_tail" }
                })

                local tail = result.messages[#result.messages].content :: any
                test.not_nil(tail[1].toolResult)
                test.eq(tail[2].cachePoint.type, "default")
            end)

            it("should preserve the cached tool-result prefix across the next step", function()
                local history = {
                    { role = "system", content = "Use tools" },
                    { role = "cache_marker", marker_id = "system_complete" },
                    { role = "user", content = "Weather?" },
                    { role = "function_call", function_call = {
                        id = "call_1", name = "weather", arguments = { city = "NYC" }
                    } },
                    { role = "function_result", function_call_id = "call_1", content = "Sunny" },
                    { role = "cache_marker", marker_id = "history_tail" }
                }
                local first: any = mapper.map_messages(history)
                table.remove(history) -- rebuilt prompts move the sole tail marker
                history[#history + 1] = { role = "assistant", content = "It is sunny." }
                history[#history + 1] = { role = "cache_marker", marker_id = "history_tail" }
                local second: any = mapper.map_messages(history)

                test.eq(second.system[1].text, first.system[1].text)
                test.eq(second.system[2].cachePoint.type, first.system[2].cachePoint.type)
                test.eq(second.messages[1].content[1].text, first.messages[1].content[1].text)
                test.eq(second.messages[2].content[1].toolUse.toolUseId,
                    first.messages[2].content[1].toolUse.toolUseId)
                test.eq(second.messages[2].content[1].toolUse.name,
                    first.messages[2].content[1].toolUse.name)
                test.eq(second.messages[3].content[1].toolResult.toolUseId,
                    first.messages[3].content[1].toolResult.toolUseId)
                test.eq(second.messages[3].content[1].toolResult.content[1].text,
                    first.messages[3].content[1].toolResult.content[1].text)
                test.eq(first.messages[3].content[2].cachePoint.type, "default")
                test.is_nil(second.messages[3].content[2])
                test.eq(second.messages[4].content[2].cachePoint.type, "default")
            end)

            it("should deduplicate checkpoints, cap them at four, and keep the tail", function()
                local messages = {}
                for i = 1, 5 do
                    messages[#messages + 1] = { role = "system", content = "System " .. i }
                    messages[#messages + 1] = { role = "cache_marker" }
                end
                messages[#messages + 1] = { role = "user", content = "History" }
                messages[#messages + 1] = { role = "cache_marker", marker_id = "history_tail" }
                messages[#messages + 1] = { role = "cache_marker", marker_id = "history_tail" }

                local result = mapper.map_messages(messages)
                local count = 0
                for _, block in ipairs(result.system or {}) do
                    if block.cachePoint then count = count + 1 end
                end
                for _, message in ipairs(result.messages) do
                    for _, block in ipairs(message.content) do
                        if block.cachePoint then count = count + 1 end
                    end
                end
                test.eq(count, 4)
                test.not_nil(((result.messages[1].content :: any)[2] :: any).cachePoint)
            end)

            it("marks thinking that predates announced tools as stale", function()
                local function mapped(additions)
                    return mapper.map_messages({
                        { role = "user", content = "Question" },
                        { role = "assistant", content = "Loading", metadata = {
                            thinking_blocks = {{ type = "thinking", thinking = "Reasoning", signature = "sig" }}
                        } },
                        { role = "function_call", content = {}, function_call = { id = "call-1", name = "load", arguments = "{}" } },
                        { role = "function_result", name = "load", function_call_id = "call-1", content = "loaded",
                            metadata = additions and { tool_additions = additions } or nil },
                    })
                end
                test.not_nil(mapped({ "pack_tool" }).stale_thinking)
                test.is_nil(mapped(nil).stale_thinking)
            end)

            it("should place a thinking-only tail checkpoint before reasoning content", function()
                local result = mapper.map_messages({
                    { role = "user", content = "Question" },
                    { role = "assistant", content = {}, metadata = {
                        thinking_blocks = {{ type = "thinking", thinking = "Reasoning", signature = "sig" }}
                    } },
                    { role = "cache_marker", marker_id = "history_tail" }
                })

                test.not_nil(((result.messages[1].content :: any)[2] :: any).cachePoint)
                test.is_nil(result.messages[2])
            end)

            it("should consolidate consecutive same-role messages", function()
                local result = mapper.map_messages({
                    { role = "user", content = { { type = "text", text = "First" } } },
                    { role = "user", content = { { type = "text", text = "Second" } } }
                })

                test.eq(#result.messages, 1)
                test.eq(#result.messages[1].content, 2)
                test.eq((result.messages[1].content[1] :: any).text, "First")
                test.eq((result.messages[1].content[2] :: any).text, "Second")
            end)

            it("should handle string content in user messages", function()
                local result = mapper.map_messages({
                    { role = "user", content = "Plain text" }
                })

                test.eq(#result.messages, 1)
                test.eq((result.messages[1].content[1] :: any).text, "Plain text")
            end)

            it("should map developer messages to user text at their position", function()
                local result = mapper.map_messages({
                    { role = "system", content = "System prompt" },
                    { role = "developer", content = "Developer instruction" },
                    { role = "user", content = { { type = "text", text = "Hello" } } }
                })

                test.not_nil(result.system)
                test.eq(#result.system, 1)
                test.eq((result.system[1] :: any).text, "System prompt")
                test.eq(#result.messages, 1)
                test.eq(result.messages[1].role, "user")
                test.eq(result.messages[1].content[1].text, "<developer-instruction>Developer instruction</developer-instruction>")
                test.eq(result.messages[1].content[2].text, "Hello")
            end)

            it("should preserve thinking blocks in function_call messages", function()
                local result = mapper.map_messages({
                    { role = "user", content = { { type = "text", text = "Hi" } } },
                    {
                        role = "function_call",
                        function_call = { id = "call_1", name = "tool", arguments = {} },
                        metadata = {
                            thinking_blocks = {
                                { type = "thinking", thinking = "Let me think...", signature = "sig123" }
                            }
                        }
                    }
                })

                test.eq(#result.messages[2].content, 2)
                local reasoning_block = result.messages[2].content[1] :: any
                test.not_nil(reasoning_block.reasoningContent)
                test.eq(reasoning_block.reasoningContent.reasoningText.text, "Let me think...")
                local tool_block = result.messages[2].content[2] :: any
                test.not_nil(tool_block.toolUse)
            end)
        end)

        describe("Document Content Conversion", function()
            it("should convert base64 PDF in user message to Converse document block", function()
                local result = mapper.map_messages({
                    {
                        role = "user",
                        content = {
                            {
                                type = "document",
                                source = {
                                    type = "base64",
                                    mime_type = "application/pdf",
                                    data = "JVBERi0xLjQ..."
                                }
                            },
                            { type = "text", text = "Extract invoice data." }
                        }
                    }
                })

                test.eq(#result.messages, 1)
                local doc_block = result.messages[1].content[1] :: any
                test.not_nil(doc_block.document)
                test.eq(doc_block.document.format, "pdf")
                test.eq(doc_block.document.name, "document")
                test.eq(doc_block.document.source.bytes, "JVBERi0xLjQ...")
                local text_block = result.messages[1].content[2] :: any
                test.eq(text_block.text, "Extract invoice data.")
            end)

            it("should convert base64 PDF in assistant message to Converse document block", function()
                local result = mapper.map_messages({
                    { role = "user", content = { { type = "text", text = "Review this." } } },
                    {
                        role = "assistant",
                        content = {
                            {
                                type = "document",
                                source = {
                                    type = "base64",
                                    mime_type = "application/pdf",
                                    data = "JVBERi0xLjQ..."
                                }
                            }
                        }
                    }
                })

                test.eq(#result.messages, 2)
                local doc_block = result.messages[2].content[1] :: any
                test.not_nil(doc_block.document)
                test.eq(doc_block.document.format, "pdf")
                test.eq(doc_block.document.source.bytes, "JVBERi0xLjQ...")
            end)

            it("normalizes JPEG aliases and preserves the encoded bytes", function()
                for _, mime in ipairs({ "image/jpg", " IMAGE/PJPEG ; quality=90", "image/jpeg" }) do
                    local result = mapper.map_messages({ { role = "user", content = {
                        prompt.image_base64(mime, "YWJj") } } })
                    local image = result.messages[1].content[1].image
                    test.eq(image.format, "jpeg")
                    test.eq(image.source.bytes, "YWJj")
                end
            end)

            it("should use the Converse txt format for plain text", function()
                local result = mapper.map_messages({
                    {
                        role = "user",
                        content = {
                            {
                                type = "document",
                                source = {
                                    type = "base64",
                                    mime_type = "text/plain",
                                    data = "aGVsbG8="
                                }
                            }
                        }
                    }
                })

                local doc_block = result.messages[1].content[1] :: any
                test.not_nil(doc_block.document)
                test.eq(doc_block.document.format, "txt")
            end)

            it("should default format to pdf when mime_type is absent", function()
                local result = mapper.map_messages({
                    {
                        role = "user",
                        content = {
                            {
                                type = "document",
                                source = { type = "base64", data = "JVBERi0xLjQ..." }
                            }
                        }
                    }
                })

                local doc_block = result.messages[1].content[1] :: any
                test.not_nil(doc_block.document)
                test.eq(doc_block.document.format, "pdf")
            end)
        end)

        describe("map_tools", function()
            it("should map contract tools to Converse toolConfig format", function()
                local tools, name_map = mapper.map_tools({
                    {
                        id = "tool_1",
                        name = "get_weather",
                        description = "Get the weather",
                        schema = {
                            type = "object",
                            properties = { location = { type = "string" } },
                            required = { "location" }
                        }
                    }
                })

                test.not_nil(tools)
                test.eq(#tools, 1)
                test.eq(tools[1].toolSpec.name, "get_weather")
                test.eq(tools[1].toolSpec.description, "Get the weather")
                test.not_nil(tools[1].toolSpec.inputSchema.json)
                test.eq(name_map["get_weather"], "tool_1")
            end)

            it("should return nil tools for empty input", function()
                local tools, name_map = mapper.map_tools({})
                test.is_nil(tools)
            end)
        end)

        describe("map_tool_choice", function()
            it("should return nil for auto choice (default behavior)", function()
                local choice = mapper.map_tool_choice("auto", { { toolSpec = { name = "t" } } })
                test.is_nil(choice)
            end)

            it("should map any choice", function()
                local choice = mapper.map_tool_choice("any", { { toolSpec = { name = "t" } } })
                test.not_nil(choice)
                test.not_nil(choice.any)
            end)

            it("should map specific tool choice", function()
                local choice = mapper.map_tool_choice("get_weather", { { toolSpec = { name = "get_weather" } } })
                test.not_nil(choice)
                test.eq(choice.tool.name, "get_weather")
            end)

            it("should return nil for none", function()
                local choice = mapper.map_tool_choice("none", { { toolSpec = { name = "t" } } })
                test.is_nil(choice)
            end)
        end)

        describe("map_options", function()
            it("should map standard options to inferenceConfig", function()
                local config, additional = mapper.map_options({
                    temperature = 0.7,
                    max_tokens = 1000,
                    top_p = 0.9,
                    stop_sequences = { "END" }
                })

                test.eq(config.temperature, 0.7)
                test.eq(config.maxTokens, 1000)
                test.eq(config.topP, 0.9)
                test.eq((config :: any).stopSequences[1], "END")
            end)

            it("should map thinking_effort to additionalModelRequestFields", function()
                local config, additional = mapper.map_options({
                    thinking_effort = 50,
                    max_tokens = 5000
                })

                test.not_nil(additional.thinking)
                test.eq(additional.thinking.type, "enabled")
                test.is_true(additional.thinking.budget_tokens > 1024)
                test.is_nil(config.temperature) -- Caller sent none; budget never injects one
            end)

            it("should map top_k to additionalModelRequestFields", function()
                local config, additional = mapper.map_options({
                    top_k = 40
                })

                test.eq(additional.top_k, 40)
            end)
        end)

        describe("map_tokens", function()
            it("should map Converse usage to contract tokens", function()
                local tokens = mapper.map_tokens({
                    inputTokens = 100,
                    outputTokens = 50,
                    totalTokens = 150
                })

                test.eq(tokens.prompt_tokens, 100)
                test.eq(tokens.completion_tokens, 50)
                test.eq(tokens.total_tokens, 150)
            end)

            it("should handle cache tokens", function()
                local tokens = mapper.map_tokens({
                    inputTokens = 100,
                    outputTokens = 50,
                    cacheReadInputTokens = 80,
                    cacheWriteInputTokens = 20
                })

                test.eq(tokens.cache_read_tokens, 80)
                test.eq(tokens.cache_write_tokens, 20)
            end)
        end)

        describe("map_finish_reason", function()
            it("should map end_turn to stop", function()
                test.eq(mapper.map_finish_reason("end_turn"), "stop")
            end)

            it("should map tool_use to tool_call", function()
                test.eq(mapper.map_finish_reason("tool_use"), "tool_call")
            end)

            it("should map max_tokens to length", function()
                test.eq(mapper.map_finish_reason("max_tokens"), "length")
            end)
        end)

        describe("extract_response_content", function()
            it("should extract text content", function()
                local extracted = mapper.extract_response_content({
                    output = {
                        message = {
                            role = "assistant",
                            content = {
                                { text = "Hello world" }
                            }
                        }
                    }
                })

                test.eq(extracted.content, "Hello world")
                test.eq(#extracted.tool_calls, 0)
            end)

            it("should extract tool calls", function()
                local extracted = mapper.extract_response_content({
                    output = {
                        message = {
                            role = "assistant",
                            content = {
                                { toolUse = { toolUseId = "call_1", name = "get_weather", input = { location = "NYC" } } }
                            }
                        }
                    }
                })

                test.eq(#extracted.tool_calls, 1)
                test.eq(extracted.tool_calls[1].name, "get_weather")
                test.eq(extracted.tool_calls[1].id, "call_1")
            end)

            it("should parse Llama 3.3 text-embedded tool call", function()
                local extracted = mapper.extract_response_content({
                    output = {
                        message = {
                            role = "assistant",
                            content = {
                                { text = '{"type": "function", "name": "get_weather", "parameters": {"location": "SF"}}' }
                            }
                        }
                    }
                }, { get_weather = "tool_1" })

                test.eq(#extracted.tool_calls, 1)
                test.eq(extracted.tool_calls[1].name, "get_weather")
                test.eq((extracted.tool_calls[1].arguments :: any).location, "SF")
                test.eq(extracted.content, "")
            end)

            it("should parse name+arguments text format tool call", function()
                local extracted = mapper.extract_response_content({
                    output = {
                        message = {
                            role = "assistant",
                            content = {
                                { text = '{"name": "search", "arguments": {"query": "hello"}}' }
                            }
                        }
                    }
                }, { search = "tool_1" })

                test.eq(#extracted.tool_calls, 1)
                test.eq(extracted.tool_calls[1].name, "search")
                test.eq((extracted.tool_calls[1].arguments :: any).query, "hello")
            end)

            it("should parse <tool_call> wrapped format", function()
                local extracted = mapper.extract_response_content({
                    output = {
                        message = {
                            role = "assistant",
                            content = {
                                { text = '<tool_call>{"name": "search", "arguments": {"q": "foo"}}</tool_call>' }
                            }
                        }
                    }
                }, { search = "tool_1" })

                test.eq(#extracted.tool_calls, 1)
                test.eq(extracted.tool_calls[1].name, "search")
            end)

            it("should NOT parse text as tool call when tool name doesn't match", function()
                local extracted = mapper.extract_response_content({
                    output = {
                        message = {
                            role = "assistant",
                            content = {
                                { text = '{"name": "unknown_tool", "arguments": {}}' }
                            }
                        }
                    }
                }, { real_tool = "tool_1" })

                test.eq(#extracted.tool_calls, 0)
                test.eq(extracted.content, '{"name": "unknown_tool", "arguments": {}}')
            end)

            it("should NOT parse text when no tools were provided", function()
                local extracted = mapper.extract_response_content({
                    output = {
                        message = {
                            role = "assistant",
                            content = {
                                { text = '{"name": "something"}' }
                            }
                        }
                    }
                })

                test.eq(#extracted.tool_calls, 0)
                test.eq(extracted.content, '{"name": "something"}')
            end)

            it("should extract reasoning content", function()
                local extracted = mapper.extract_response_content({
                    output = {
                        message = {
                            role = "assistant",
                            content = {
                                {
                                    reasoningContent = {
                                        reasoningText = { text = "Thinking...", signature = "sig" }
                                    }
                                },
                                { text = "Answer" }
                            }
                        }
                    }
                })

                test.eq(extracted.content, "Answer")
                test.eq(#extracted.thinking_blocks, 1)
                test.eq(extracted.thinking_blocks[1].thinking, "Thinking...")
            end)
        end)

        describe("Thinking binding", function()
            local BINDING_BETA = "thinking-binding-controls-2026-08-01"

            local function payload(fields, response_paths): any
                return {
                    messages = {
                        { role = "user", content = { { text = "Plan" } } },
                        { role = "assistant", content = { { reasoningContent = { reasoningText = { text = "t", signature = "sig" } } } } },
                        { role = "user", content = { { text = "Book" } } }
                    },
                    additionalModelRequestFields = fields,
                    additionalModelResponseFieldPaths = response_paths
                }
            end

            it("appends the beta and response path to lists the payload already carries", function()
                local p: any = payload(
                    { thinking = { type = "adaptive" }, anthropic_beta = { "context-1m-2025-08-07" } },
                    { "/stop_sequence" }
                )

                mapper.bind_thinking(p)

                local fields: any = p.additionalModelRequestFields
                test.eq(fields.thinking.block_binding.prefix_mismatch_behavior, "drop_block")
                test.eq(#fields.anthropic_beta, 2)
                test.eq(fields.anthropic_beta[1], "context-1m-2025-08-07")
                test.eq(fields.anthropic_beta[2], BINDING_BETA)
                test.eq(#p.additionalModelResponseFieldPaths, 2)
                test.eq(p.additionalModelResponseFieldPaths[1], "/stop_sequence")
                test.eq(p.additionalModelResponseFieldPaths[2], "/input_transformations")
            end)

            it("names the beta and response path once when already present", function()
                local p: any = payload(
                    { thinking = { type = "adaptive" }, anthropic_beta = { BINDING_BETA } },
                    { "/input_transformations" }
                )

                mapper.bind_thinking(p)

                test.eq(#p.additionalModelRequestFields.anthropic_beta, 1)
                test.eq(#p.additionalModelResponseFieldPaths, 1)
            end)

            it("keeps a block_binding the payload already carries", function()
                local p: any = payload({ thinking = { type = "adaptive", block_binding = { prefix_mismatch_behavior = "error" } } })

                mapper.bind_thinking(p)

                local fields: any = p.additionalModelRequestFields
                test.eq(fields.thinking.block_binding.prefix_mismatch_behavior, "error")
                test.eq(fields.anthropic_beta[1], BINDING_BETA)
            end)

            it("requires the beta for a block_binding set without replayed reasoning", function()
                local p: any = {
                    messages = { { role = "user", content = { { text = "Plan" } } } },
                    additionalModelRequestFields = {
                        thinking = { type = "adaptive", block_binding = { prefix_mismatch_behavior = "error" } }
                    }
                }

                mapper.bind_thinking(p)

                test.eq(p.additionalModelRequestFields.anthropic_beta[1], BINDING_BETA)
                test.eq(p.additionalModelResponseFieldPaths[1], "/input_transformations")
            end)
        end)

        describe("Redacted reasoning", function()
            it("extracts redacted reasoning in response order", function()
                local extracted = mapper.extract_response_content({
                    output = {
                        message = {
                            role = "assistant",
                            content = {
                                { reasoningContent = { reasoningText = { text = "first", signature = "sig-1" } } },
                                { reasoningContent = { redactedContent = "b3BhcXVl" } },
                                { text = "Answer" }
                            }
                        }
                    }
                })

                test.eq(#extracted.thinking_blocks, 2)
                test.eq(extracted.thinking_blocks[1].type, "thinking")
                test.eq(extracted.thinking_blocks[1].signature, "sig-1")
                test.eq(extracted.thinking_blocks[2].type, "redacted_thinking")
                test.eq(extracted.thinking_blocks[2].data, "b3BhcXVl")
                test.is_nil(extracted.thinking_blocks[2].thinking)
            end)

            it("replays redacted blocks as redactedContent in their position", function()
                local blocks = {
                    { type = "thinking", thinking = "first", signature = "sig-1" },
                    { type = "redacted_thinking", thinking = "", data = "b3BhcXVl", signature = "" },
                    { type = "thinking", thinking = "third", signature = "sig-3" }
                }
                local result = mapper.map_messages({
                    { role = "user", content = { { type = "text", text = "Hi" } } },
                    { role = "function_call", function_call = { id = "call_1", name = "tool", arguments = {} }, metadata = { thinking_blocks = blocks } },
                    { role = "function_result", function_call_id = "call_1", content = "ok" },
                    { role = "assistant", content = { { type = "text", text = "Done" } }, metadata = { thinking_blocks = blocks } }
                })

                for _, index in ipairs({ 2, 4 }) do
                    local content = result.messages[index].content :: any
                    test.eq(content[1].reasoningContent.reasoningText.text, "first")
                    test.eq(content[1].reasoningContent.reasoningText.signature, "sig-1")
                    test.eq(content[2].reasoningContent.redactedContent, "b3BhcXVl")
                    test.is_nil(content[2].reasoningContent.reasoningText)
                    test.eq(content[3].reasoningContent.reasoningText.text, "third")
                end
            end)
        end)

        describe("classify_error", function()
            it("should classify HTTP status to kind", function()
                local k, m, d = mapper.classify_error({ status_code = 429, message = "Rate limited" })
                test.eq(k, output.ERROR_TYPE.RATE_LIMIT)
                test.eq(m, "Rate limited")
                test.eq(d.status_code, 429)
            end)

            it("should classify auth errors", function()
                local k = mapper.classify_error({ status_code = 403, message = "Access denied" })
                test.eq(k, output.ERROR_TYPE.AUTHENTICATION)
            end)

            it("should handle nil error", function()
                local k, m = mapper.classify_error(nil)
                test.eq(k, output.ERROR_TYPE.SERVER_ERROR)
                test.eq(m, "Unknown Bedrock error")
            end)
        end)

        describe("error builder integration", function()
            it("should attach provider/operation/model to details via builder", function()
                local err = output.errors.generate({ _provider_id = "bedrock", model = "claude-bedrock" })
                    :classifier(mapper.classify_error)
                    :from({ status_code = 401, message = "Invalid key" })
                    :build()

                test.eq(err:kind(), "PermissionDenied")
                test.eq(err:retryable(), false)
                local d = err:details() :: any
                test.eq(d.provider, "bedrock")
                test.eq(d.operation, "generate")
                test.eq(d.model, "claude-bedrock")
                test.eq(d.status_code, 401)
            end)
        end)

        describe("Malformed tool arguments", function()
            it("carries raw arguments and the decoder error onto the contract tool call", function()
                local client_result = {
                    content = "",
                    tool_calls = {
                        {
                            id = "call_1",
                            name = "test_tool",
                            arguments = '{"a":',
                            raw_arguments = '{"a":',
                            arguments_error = "unexpected end of JSON input"
                        }
                    },
                    thinking = {}
                }

                local result = mapper.format_streaming_response(client_result, { test_tool = "app:test_tool" }, nil, "tool_use", {})
                local call = result.result.tool_calls[1]
                test.eq(call.arguments, '{"a":')
                test.eq(call.raw_arguments, '{"a":')
                test.eq(call.arguments_error, "unexpected end of JSON input")
                test.eq(call.registry_id, "app:test_tool")
            end)
        end)

        describe("format_success_response", function()
            it("should format a full Converse response", function()
                local response = mapper.format_success_response({
                    output = {
                        message = {
                            role = "assistant",
                            content = { { text = "Hello!" } }
                        }
                    },
                    stopReason = "end_turn",
                    usage = { inputTokens = 10, outputTokens = 5, totalTokens = 15 },
                    metadata = {}
                }, {})

                test.is_true(response.success)
                test.eq(response.result.content, "Hello!")
                test.eq(#response.result.tool_calls, 0)
                test.eq(response.tokens.prompt_tokens, 10)
                test.eq(response.tokens.completion_tokens, 5)
                test.eq(response.finish_reason, "stop")
            end)
        end)

        describe("Tool JSON fidelity", function()
            local json_extensions = json :: any
            local raw = json_extensions.raw
            local it_with_raw = raw and it or it_skip

            it("resends tool call arguments with the runtime null behavior", function()
                local messages = mapper.map_messages({
                    { role = "user", content = { { type = "text", text = "Look it up" } } },
                    { role = "function_call", content = {},
                        function_call = { id = "call_1", name = "lookup", arguments = '{"q":null,"r":1}' } },
                    { role = "function_result", name = "lookup", function_call_id = "call_1",
                        content = { { type = "text", text = "found" } } },
                })
                local expected = json_extensions.null and '{"q":null,"r":1}' or '{"r":1}'
                test.is_true(json.encode(messages):find('"input":' .. expected, 1, true) ~= nil)
            end)

            it_with_raw("sends a json.raw tool schema with its property order", function()
                local text = '{"type":"object","properties":{"zeta":{"type":"string"},"alpha":{"type":["integer","null"]}},"required":["zeta","alpha"],"additionalProperties":false}'
                local schema, raw_err = raw(text)
                test.is_nil(raw_err)
                local tools = mapper.map_tools({ { name = "lookup", description = "Look up", schema = schema } })
                test.is_true(json.encode(tools):find('"inputSchema":{"json":' .. text .. '}', 1, true) ~= nil)
            end)
        end)
    end)
end

return require("test").run_cases(define_tests)
