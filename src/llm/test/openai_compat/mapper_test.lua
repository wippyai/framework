local openai_mapper = require("openai_mapper")
local output = require("output")
local json = require("json")
local registry = require("registry")
local test = require("test")

local function define_tests()
    describe("OpenAI Mapper", function()

        describe("Payment and quota classification", function()
            it("classifies HTTP 402 as non-retryable payment_required", function()
                for _, message in ipairs({ "Payment required", "Network quota unavailable", "Maximum allowed tokens" }) do
                    local input = { status_code = 402, message = message }
                    local kind, returned_message, details = openai_mapper.classify_error(input)
                    test.eq(kind, "payment_required")
                    test.eq(returned_message, message)
                    test.eq(details.status_code, 402)
                    local err = output.errors.generate({ _provider_id = "openai_compat" })
                        :classifier(openai_mapper.classify_error):from(input):build()
                    test.eq(err:retryable(), false)
                    test.eq(err:message(), message)
                    test.eq(err:details().error_type, "payment_required")
                end
            end)

            it("classifies machine-readable exhausted quota on HTTP 429 as non-retryable", function()
                for _, field in ipairs({ "code", "type" }) do
                    local input = { status_code = 429, message = "Quota exhausted" }
                    input[field] = "insufficient_quota"
                    local kind, message, details = openai_mapper.classify_error(input)
                    test.eq(kind, "payment_required")
                    test.eq(message, input.message)
                    test.eq(details.status_code, 429)
                    local err = output.errors.generate({ _provider_id = "openai_compat" })
                        :classifier(openai_mapper.classify_error):from(input):build()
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
                    local kind, message = openai_mapper.classify_error(input)
                    test.eq(kind, "rate_limit_exceeded")
                    test.eq(message, input.message)
                    local err = output.errors.generate({ _provider_id = "openai_compat" })
                        :classifier(openai_mapper.classify_error):from(input):build()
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
                    local kind, message = openai_mapper.classify_error({
                        status_code = case.status, message = "Provider error",
                        code = "insufficient_quota", type = "insufficient_quota",
                    })
                    test.eq(kind, case.kind)
                    test.eq(message, "Provider error")
                end
            end)
        end)
        it("preserves explicit failure in standalone and assistant-attached tool results", function()
            for _, failed in ipairs({ false, true }) do
                for _, attached in ipairs({ false, true }) do
                    local messages = {}
                    if attached then messages[#messages + 1] = { role = "assistant", content = "checking" } end
                    messages[#messages + 1] = { role = "function_result", name = "lookup",
                        function_call_id = "call-1", content = "denied", is_error = failed }
                    local mapped = openai_mapper.map_messages(messages)
                    local result = mapped[#mapped]
                    test.eq(result.tool_call_id, "call-1")
                    if failed then test.eq(json.decode(result.content).error, "denied")
                    else test.eq(result.content, "denied") end
                end
            end
        end)

        describe("Capability validation", function()
            it("rejects a declared thinking = budget, which OpenAI-compatible cannot honor", function()
                local opts, err = openai_mapper.map_options({ temperature = 0.5 }, { thinking = "budget" })
                test.contains(err, "OpenAI-compatible")
                test.contains(err, "thinking")
                test.contains(err, "budget")
            end)

            it("rejects a declared deferred_tools = true, which OpenAI-compatible cannot honor", function()
                local _, err = openai_mapper.map_options({}, { deferred_tools = true })
                test.contains(err, "OpenAI-compatible")
                test.contains(err, "deferred_tools = true")
                local _, accepted = openai_mapper.map_options({}, { deferred_tools = false })
                test.is_nil(accepted)
            end)

            it("rejects a declared thinking = always, naming the supported values", function()
                local _, err = openai_mapper.map_options({}, { thinking = "always" })
                test.contains(err, "OpenAI-compatible does not support thinking = always")
                test.contains(err, "supported: adaptive, none")
            end)

            it("rejects a declared structured_output mode it cannot honor", function()
                local opts, err = openai_mapper.map_options({}, { structured_output = "tool" })
                test.contains(err, "structured_output")
                test.contains(err, "native")
            end)
        end)

        describe("Message Mapping", function()
            it("keeps positional system and developer notes at their conversation position", function()
                for _, role in ipairs({ "system", "developer" }) do
                    local mapped = openai_mapper.map_messages({
                        { role = "system", content = "Base" },
                        { role = "user", content = "Question" },
                        { role = role, content = "Note", metadata = { preserve_position = true } },
                        { role = "user", content = "Follow-up" },
                    }, { model = "gpt-5" })
                    test.eq(#mapped, 4)
                    test.eq(mapped[1].role, "system")
                    test.eq(mapped[1].content[1].text, "Base")
                    test.eq(mapped[2].role, "user")
                    test.eq(mapped[3].role, "system")
                    test.eq(mapped[3].content[1].text, "Note")
                    test.eq(mapped[4].role, "user")
                end
            end)

            it("should map standard user, assistant, system messages", function()
                local contract_messages = {
                    {
                        role = "system",
                        content = {{ type = "text", text = "You are a helpful assistant" }}
                    },
                    {
                        role = "user",
                        content = {{ type = "text", text = "Hello" }}
                    },
                    {
                        role = "assistant",
                        content = {{ type = "text", text = "Hi there!" }}
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 3)
                test.eq(openai_messages[1].role, "system")
                local sys_content = openai_messages[1].content :: any
                test.eq(sys_content[1].type, "text")
                test.eq(sys_content[1].text, "You are a helpful assistant")
                test.eq(openai_messages[2].role, "user")
                local usr_content = openai_messages[2].content :: any
                test.eq(usr_content[1].text, "Hello")
                test.eq(openai_messages[3].role, "assistant")
                test.eq(openai_messages[3].content, "Hi there!")
            end)

            it("should convert string content to processed format", function()
                local contract_messages = {
                    {
                        role = "user",
                        content = "Simple string message"
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 1)
                local msg_content = openai_messages[1].content :: any
                test.eq(msg_content[1].type, "text")
                test.eq(msg_content[1].text, "Simple string message")
            end)

            it("should convert image content to OpenAI format", function()
                local contract_messages = {
                    {
                        role = "user",
                        content = {
                            { type = "text", text = "What's in this image?" },
                            {
                                type = "image",
                                source = {
                                    type = "url",
                                    url = "https://example.com/image.jpg"
                                }
                            }
                        }
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 1)
                local img_content = openai_messages[1].content :: any
                test.eq(img_content[1].type, "text")
                test.eq(img_content[2].type, "image_url")
                test.eq(img_content[2].image_url.url, "https://example.com/image.jpg")
            end)

            it("should convert base64 image content with mime type", function()
                local contract_messages = {
                    {
                        role = "user",
                        content = {
                            {
                                type = "image",
                                source = {
                                    type = "base64",
                                    mime_type = "image/jpeg",
                                    data = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg=="
                                }
                            }
                        }
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 1)
                local b64_content = openai_messages[1].content :: any
                test.eq(b64_content[1].type, "image_url")
                test.contains(tostring(b64_content[1].image_url.url), "data:image/jpeg;base64,")
                test.contains(tostring(b64_content[1].image_url.url), "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==")
            end)

            it("preserves empty tool arguments when replaying either assistant shape", function()
                for _, preceding in ipairs({false, true}) do
                    for _, arguments in ipairs({{}, "{}"}) do
                        local history = {}
                        if preceding then history[#history + 1] = {role = "assistant", content = "Discover resources"} end
                        history[#history + 1] = {role = "function_call", function_call = {
                            id = "empty-call", name = "ListResources", arguments = arguments,
                        }}
                        history[#history + 1] = {role = "function_result", function_call_id = "empty-call", content = "[]"}
                        local mapped = openai_mapper.map_messages(history)
                        local calls = assert(mapped[1].tool_calls)
                        test.eq(calls[1]["function"].arguments, "{}")
                        if type(arguments) == "table" then test.is_nil(next(arguments)) end
                    end
                end
            end)

            it("should consolidate function_call messages into assistant message", function()
                local contract_messages = {
                    {
                        role = "function_call",
                        function_call = {
                            id = "call_123",
                            name = "get_weather",
                            arguments = { location = "New York" }
                        }
                    },
                    {
                        role = "function_call",
                        function_call = {
                            id = "call_456",
                            name = "calculate",
                            arguments = { expression = "2+2" }
                        }
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 1)
                test.eq(openai_messages[1].role, "assistant")
                test.eq(openai_messages[1].content, "")
                local tool_calls = openai_messages[1].tool_calls :: any
                test.eq(#tool_calls, 2)

                test.eq(tool_calls[1].id, "call_123")
                test.eq(tool_calls[1].type, "function")
                test.eq(tool_calls[1]["function"].name, "get_weather")

                local args1 = json.decode(tostring(tool_calls[1]["function"].arguments))
                test.eq(args1.location, "New York")

                test.eq(tool_calls[2].id, "call_456")
                test.eq(tool_calls[2]["function"].name, "calculate")
            end)

            it("should handle interleaved function_call and function_result after assistant", function()
                local contract_messages = {
                    { role = "user", content = "Show me containers and images" },
                    {
                        role = "assistant",
                        content = {{ type = "text", text = "Let me look that up." }}
                    },
                    {
                        role = "function_call",
                        function_call = {
                            id = "call_AAA",
                            name = "ListContainers",
                            arguments = {}
                        }
                    },
                    {
                        role = "function_result",
                        content = "3 containers found",
                        function_call_id = "call_AAA",
                        name = "ListContainers"
                    },
                    {
                        role = "function_call",
                        function_call = {
                            id = "call_BBB",
                            name = "ListImages",
                            arguments = {}
                        }
                    },
                    {
                        role = "function_result",
                        content = "5 images found",
                        function_call_id = "call_BBB",
                        name = "ListImages"
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                -- user, assistant(tool_calls=[AAA,BBB]), tool(AAA), tool(BBB)
                test.eq(#openai_messages, 4)

                test.eq(openai_messages[1].role, "user")

                test.eq(openai_messages[2].role, "assistant")
                local tool_calls = openai_messages[2].tool_calls :: any
                test.eq(#tool_calls, 2)
                test.eq(tool_calls[1].id, "call_AAA")
                test.eq(tool_calls[1]["function"].name, "ListContainers")
                test.eq(tool_calls[2].id, "call_BBB")
                test.eq(tool_calls[2]["function"].name, "ListImages")

                test.eq(openai_messages[3].role, "tool")
                test.eq(openai_messages[3].tool_call_id, "call_AAA")
                test.eq(openai_messages[3].content, "3 containers found")

                test.eq(openai_messages[4].role, "tool")
                test.eq(openai_messages[4].tool_call_id, "call_BBB")
                test.eq(openai_messages[4].content, "5 images found")
            end)

            it("should handle three interleaved tool calls after assistant", function()
                local contract_messages = {
                    {
                        role = "assistant",
                        content = ""
                    },
                    {
                        role = "function_call",
                        function_call = { id = "call_1", name = "ToolA", arguments = { x = 1 } }
                    },
                    {
                        role = "function_result",
                        content = "result_A",
                        function_call_id = "call_1"
                    },
                    {
                        role = "function_call",
                        function_call = { id = "call_2", name = "ToolB", arguments = { y = 2 } }
                    },
                    {
                        role = "function_result",
                        content = "result_B",
                        function_call_id = "call_2"
                    },
                    {
                        role = "function_call",
                        function_call = { id = "call_3", name = "ToolC", arguments = { z = 3 } }
                    },
                    {
                        role = "function_result",
                        content = "result_C",
                        function_call_id = "call_3"
                    },
                    {
                        role = "assistant",
                        content = "Here are the results."
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                -- assistant(tool_calls=[1,2,3]), tool(1), tool(2), tool(3), assistant
                test.eq(#openai_messages, 5)

                test.eq(openai_messages[1].role, "assistant")
                local tc = openai_messages[1].tool_calls :: any
                test.eq(#tc, 3)
                test.eq(tc[1].id, "call_1")
                test.eq(tc[2].id, "call_2")
                test.eq(tc[3].id, "call_3")

                test.eq(openai_messages[2].role, "tool")
                test.eq(openai_messages[2].tool_call_id, "call_1")
                test.eq(openai_messages[3].role, "tool")
                test.eq(openai_messages[3].tool_call_id, "call_2")
                test.eq(openai_messages[4].role, "tool")
                test.eq(openai_messages[4].tool_call_id, "call_3")

                test.eq(openai_messages[5].role, "assistant")
                test.eq(openai_messages[5].content, "Here are the results.")
                test.is_nil(openai_messages[5].tool_calls)
            end)

            it("should handle interleaved calls followed by user message", function()
                local contract_messages = {
                    {
                        role = "assistant",
                        content = ""
                    },
                    {
                        role = "function_call",
                        function_call = { id = "call_X", name = "Navigate", arguments = { page = "home" } }
                    },
                    {
                        role = "function_result",
                        content = "navigated",
                        function_call_id = "call_X"
                    },
                    {
                        role = "function_call",
                        function_call = { id = "call_Y", name = "GetData", arguments = {} }
                    },
                    {
                        role = "function_result",
                        content = "data fetched",
                        function_call_id = "call_Y"
                    },
                    {
                        role = "user",
                        content = "Thanks"
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                -- assistant(tool_calls=[X,Y]), tool(X), tool(Y), user
                test.eq(#openai_messages, 4)

                test.eq(openai_messages[1].role, "assistant")
                local tc = openai_messages[1].tool_calls :: any
                test.eq(#tc, 2)
                test.eq(tc[1].id, "call_X")
                test.eq(tc[2].id, "call_Y")

                test.eq(openai_messages[2].role, "tool")
                test.eq(openai_messages[2].tool_call_id, "call_X")
                test.eq(openai_messages[3].role, "tool")
                test.eq(openai_messages[3].tool_call_id, "call_Y")

                test.eq(openai_messages[4].role, "user")
            end)

            it("should preserve user messages after assistant without tool calls", function()
                local contract_messages = {
                    {
                        role = "user",
                        content = {{ type = "text", text = "Do you see this file?" }}
                    },
                    {
                        role = "assistant",
                        content = {{ type = "text", text = "Yes, I see the file." }}
                    },
                    {
                        role = "user",
                        content = {{ type = "text", text = "Build me a data model" }}
                    },
                    {
                        role = "assistant",
                        content = {{ type = "text", text = "Sure, here is the model." }}
                    },
                    {
                        role = "user",
                        content = {{ type = "text", text = "Use your tools" }}
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 5)

                test.eq(openai_messages[1].role, "user")
                local u1 = openai_messages[1].content :: any
                test.eq(u1[1].text, "Do you see this file?")

                test.eq(openai_messages[2].role, "assistant")
                test.eq(openai_messages[2].content, "Yes, I see the file.")

                test.eq(openai_messages[3].role, "user")
                local u2 = openai_messages[3].content :: any
                test.eq(u2[1].text, "Build me a data model")

                test.eq(openai_messages[4].role, "assistant")
                test.eq(openai_messages[4].content, "Sure, here is the model.")

                test.eq(openai_messages[5].role, "user")
                local u3 = openai_messages[5].content :: any
                test.eq(u3[1].text, "Use your tools")
            end)

            it("should skip function_call messages without id", function()
                local contract_messages = {
                    {
                        role = "function_call",
                        function_call = {
                            name = "get_weather",
                            arguments = { location = "New York" }
                            -- Missing id
                        }
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 0)
            end)

            it("should convert function_result messages to tool messages", function()
                local contract_messages = {
                    {
                        role = "function_result",
                        content = {{ type = "text", text = "The weather is sunny" }},
                        function_call_id = "call_123",
                        name = "get_weather"
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 1)
                local msg = openai_messages[1] :: any
                test.eq(msg.role, "tool")
                test.eq(msg.content, "The weather is sunny")
                test.eq(msg.tool_call_id, "call_123")
                test.eq(msg.name, "get_weather")
            end)

            it("should handle string content in function_result", function()
                local contract_messages = {
                    {
                        role = "function_result",
                        content = "Simple string result",
                        function_call_id = "call_123"
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 1)
                test.eq(openai_messages[1].role, "tool")
                test.eq(openai_messages[1].content, "Simple string result")
            end)

            it("should leave a Claude tool result unchanged when a history marker follows", function()
                local messages = openai_mapper.map_messages({
                    { role = "function_result", content = "Tool output", function_call_id = "call_1" },
                    { role = "cache_marker", marker_id = "history_tail" }
                }, { model = "anthropic/claude-sonnet" })

                test.eq(#messages, 1)
                test.eq(messages[1].role, "tool")
                test.eq(messages[1].content, "Tool output")
            end)

            it("should mark only the final structured text part for Claude", function()
                local messages = openai_mapper.map_messages({
                    { role = "user", content = {
                        { type = "text", text = "First" },
                        { type = "text", text = "Second" }
                    } },
                    { role = "cache_marker" }
                }, { model = "anthropic/claude-sonnet" })

                test.is_nil(messages[1].content[1].cache_control)
                test.eq(messages[1].content[2].cache_control.type, "ephemeral")
            end)

            it("should cap Claude markers and send none to other models", function()
                local contract_messages = {}
                for i = 1, 6 do
                    contract_messages[#contract_messages + 1] = { role = "user", content = "Message " .. i }
                    contract_messages[#contract_messages + 1] = { role = "cache_marker" }
                end

                local claude_messages = openai_mapper.map_messages(contract_messages,
                    { model = "anthropic/claude-sonnet" })
                local count = 0
                for _, message in ipairs(claude_messages) do
                    for _, part in ipairs(message.content) do
                        if part.cache_control then count = count + 1 end
                    end
                end
                test.eq(count, 4)
                test.not_nil(claude_messages[#claude_messages].content[1].cache_control)

                local other_messages = openai_mapper.map_messages(contract_messages,
                    { model = "llama-3" })
                for _, message in ipairs(other_messages) do
                    for _, part in ipairs(message.content) do
                        test.is_nil(part.cache_control)
                    end
                end
            end)

            it("should convert developer messages to system messages", function()
                local contract_messages = {
                    {
                        role = "developer",
                        content = {{ type = "text", text = "Debug: Use detailed explanations" }}
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 1)
                test.eq(openai_messages[1].role, "system")
                local dev_content = openai_messages[1].content :: any
                test.eq(dev_content[1].type, "text")
                test.eq(dev_content[1].text, "Debug: Use detailed explanations")
            end)

            it("should handle developer messages for o1-mini with no previous user message", function()
                local contract_messages = {
                    {
                        role = "developer",
                        content = {{ type = "text", text = "Be precise" }}
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages, { model = "o1-mini" })

                test.eq(#openai_messages, 1)
                test.eq(openai_messages[1].role, "system")
                local o1_content = openai_messages[1].content :: any
                test.eq(o1_content[1].type, "text")
                test.eq(o1_content[1].text, "Be precise")
            end)

            it("should skip unknown message roles", function()
                local contract_messages = {
                    {
                        role = "unknown_role",
                        content = {{ type = "text", text = "This should be skipped" }}
                    },
                    {
                        role = "user",
                        content = {{ type = "text", text = "This should be kept" }}
                    }
                }

                local openai_messages = openai_mapper.map_messages(contract_messages)

                test.eq(#openai_messages, 1)
                test.eq(openai_messages[1].role, "user")
                local kept_content = openai_messages[1].content :: any
                test.eq(kept_content[1].text, "This should be kept")
            end)
        end)

        describe("System placement", function()
            it("resolves the system_placement a driver context declares", function()
                test.eq(openai_mapper.system_placement(nil), "preserve")
                test.eq(openai_mapper.system_placement(false), "preserve")
                test.eq(openai_mapper.system_placement("preserve"), "preserve")
                test.eq(openai_mapper.system_placement("leading"), "leading")

                for _, invalid in ipairs({ "merge", true, 42 }) do
                    local mode, err = openai_mapper.system_placement(invalid)
                    test.is_nil(mode)
                    test.contains(tostring(err), "system_placement must be preserve or leading")
                end
            end)

            it("hoists non-positional system and leading developer into one leading system message", function()
                local messages = openai_mapper.map_messages({
                    { role = "system", content = "Base instructions" },
                    { role = "cache_marker", marker_id = "system_complete" },
                    { role = "system", content = "Use tools." },
                    { role = "developer", content = "Trait guidance." },
                    { role = "user", content = "Run task" },
                    { role = "developer", content = "Remember preference", metadata = { preserve_position = true } },
                    { role = "assistant", content = "" },
                    { role = "function_call", function_call = { id = "c1", name = "lookup", arguments = { q = "x" } } },
                    { role = "system", content = "Round rule" },
                    { role = "function_result", name = "lookup", function_call_id = "c1", content = "ok" },
                    { role = "system", content = "Positional reminder", metadata = { preserve_position = true } },
                    { role = "system", content = "Late rule" },
                }, { text_content = "string", system_placement = "leading" })

                test.eq(#messages, 5)
                test.eq(messages[1].role, "system")
                test.eq(messages[1].content, "Base instructions\n\nUse tools.\n\nTrait guidance.\n\nRound rule\n\nLate rule")
                test.eq(messages[2].role, "user")
                test.eq(messages[2].content, "Run task\n\n<developer-instruction>Remember preference</developer-instruction>")
                test.eq(messages[3].role, "assistant")
                test.eq(messages[4].role, "tool")
                test.eq(messages[5].role, "user")
                test.eq(messages[5].content, "Positional reminder")
            end)

            it("does not merge non-positional system into a leading positional note", function()
                local messages = openai_mapper.map_messages({
                    { role = "system", content = "Positional first", metadata = { preserve_position = true } },
                    { role = "system", content = "Global rule" },
                    { role = "user", content = "Hi" },
                }, { text_content = "string", system_placement = "leading" })

                test.eq(#messages, 3)
                test.eq(messages[1].role, "system")
                test.eq(messages[1].content, "Global rule")
                test.eq(messages[2].role, "user")
                test.eq(messages[2].content, "Positional first")
                test.eq(messages[3].role, "user")
                test.eq(messages[3].content, "Hi")
            end)

            it("preserves Claude cache_control breakpoint on leading system in parts mode", function()
                local messages = openai_mapper.map_messages({
                    { role = "system", content = "Stable prefix" },
                    { role = "cache_marker", marker_id = "system_complete" },
                    { role = "system", content = "Dynamic tool instruction" },
                    { role = "user", content = "Hello" }
                }, { model = "anthropic/claude-sonnet", system_placement = "leading" })

                test.eq(#messages, 2)
                test.eq(messages[1].role, "system")
                local parts = messages[1].content :: any
                test.eq(#parts, 2)
                test.eq(parts[1].text, "Stable prefix")
                test.eq(parts[1].cache_control.type, "ephemeral")
                test.eq(parts[2].text, "Dynamic tool instruction")
                test.is_nil(parts[2].cache_control)
            end)
        end)

        describe("Reasoning replay", function()
            it("resolves the reasoning_replay a driver context declares", function()
                test.eq(openai_mapper.reasoning_replay(nil), "none")
                test.eq(openai_mapper.reasoning_replay(false), "none")
                test.eq(openai_mapper.reasoning_replay("none"), "none")
                test.eq(openai_mapper.reasoning_replay("reasoning_content"), "reasoning_content")
                test.eq(openai_mapper.reasoning_replay("reasoning"), "reasoning")
                test.eq(openai_mapper.reasoning_replay("reasoning_details"), "reasoning_details")

                for _, invalid in ipairs({ "thinking", true, 7 }) do
                    local mode, err = openai_mapper.reasoning_replay(invalid)
                    test.is_nil(mode)
                    test.contains(tostring(err), "reasoning_replay must be")
                end
            end)

            it("omits all replay fields by default, including legacy top-level details", function()
                local details = { { type = "reasoning.text", text = "OR detail" } }
                local messages = openai_mapper.map_messages({
                    { role = "user", content = "Question" },
                    { role = "assistant", content = "", metadata = { thinking = "Plain", thinking_kind = "text", reasoning_details = details } },
                    { role = "function_call", function_call = { id = "c1", name = "lookup", arguments = {} } },
                    { role = "function_result", name = "lookup", function_call_id = "c1", content = "ok" },
                }, { model = "gpt-5" })

                test.is_nil(messages[2].reasoning_content)
                test.is_nil(messages[2].reasoning)
                test.is_nil(messages[2].reasoning_details)

                local legacy = openai_mapper.map_messages({
                    { role = "user", content = "Question" },
                    { role = "assistant", content = "Answer", reasoning_details = details },
                })
                test.is_nil(legacy[2].reasoning_details)
            end)

            it("replays reasoning_content and reasoning on active-turn tool calls including standalone function_call and tool images", function()
                local conversation = {
                    { role = "user", content = "First question" },
                    { role = "function_call", function_call = { id = "call_old", name = "lookup", arguments = { q = "old" } },
                        metadata = { thinking = "Prior turn thought", thinking_kind = "text" } },
                    { role = "function_result", name = "lookup", function_call_id = "call_old", content = "old_res" },
                    { role = "assistant", content = "First answer", metadata = { thinking = "Final thought", thinking_kind = "text" } },
                    { role = "user", content = "Second question" },
                    { role = "assistant", content = "", metadata = { thinking = "Checking tool first", thinking_kind = "text" } },
                    { role = "function_call", function_call = { id = "call_1", name = "lookup", arguments = { q = "a" } } },
                    { role = "function_result", name = "lookup", function_call_id = "call_1", content = "res_a" },
                    -- Tool-result image user message directly after function_result stays in the active user turn
                    { role = "user", content = { { type = "image", source = { type = "url", url = "https://example.com/a.png" } } } },
                    -- Standalone function_call without preceding assistant row
                    { role = "function_call", function_call = { id = "call_2", name = "inspect", arguments = { q = "b" } },
                        metadata = { thinking = "Inspecting image", thinking_kind = "text" } },
                    { role = "function_result", name = "inspect", function_call_id = "call_2", content = "res_b" },
                }

                for _, field in ipairs({ "reasoning_content", "reasoning" }) do
                    local messages = openai_mapper.map_messages(conversation, {
                        model = "gemma-4-26b",
                        text_content = "string",
                        reasoning_replay = field
                    })

                    -- Prior turn tool call omits reasoning
                    test.eq(messages[2].role, "assistant")
                    test.is_nil(messages[2].reasoning)
                    test.is_nil(messages[2].reasoning_content)
                    -- Final non-tool answer omits reasoning
                    test.eq(messages[4].role, "assistant")
                    test.is_nil(messages[4].reasoning)
                    test.is_nil(messages[4].reasoning_content)
                    -- First active-turn tool call keeps reasoning across trailing tool-image user message
                    test.eq(messages[6].role, "assistant")
                    test.eq(messages[6].reasoning, field == "reasoning" and "Checking tool first" or nil)
                    test.eq(messages[6].reasoning_content, field == "reasoning_content" and "Checking tool first" or nil)
                    -- Standalone active-turn function_call keeps reasoning
                    test.eq(messages[9].role, "assistant")
                    test.eq(messages[9].reasoning, field == "reasoning" and "Inspecting image" or nil)
                    test.eq(messages[9].reasoning_content, field == "reasoning_content" and "Inspecting image" or nil)
                end
            end)

            it("skips summary, progress, withheld, and stale thinking in plaintext replay and never leaks reasoning_details", function()
                local details = { { type = "reasoning.summary", summary = "Summary" } }
                for _, meta in ipairs({
                    { thinking = "Claude summary", thinking_kind = "summary" },
                    { thinking = "Progress update", thinking_kind = "progress" },
                    { thinking = "Hidden", thinking_kind = "withheld" },
                    { thinking = "Old", thinking_kind = "text", stale_thinking = true },
                    { thinking = "Legacy blocks", thinking_blocks = { { type = "thinking", thinking = "Legacy blocks", signature = "s" } } },
                    { thinking = "OR summary", thinking_kind = "summary", reasoning_details = details },
                }) do
                    local messages = openai_mapper.map_messages({
                        { role = "user", content = "Hi" },
                        { role = "assistant", content = "", metadata = meta },
                        { role = "function_call", function_call = { id = "c1", name = "t", arguments = {} } },
                        { role = "function_result", name = "t", function_call_id = "c1", content = "ok" },
                    }, { model = "gemma-4-26b", reasoning_replay = "reasoning_content" })
                    test.is_nil(messages[2].reasoning_content)
                    test.is_nil(messages[2].reasoning_details)
                end
            end)

            it("keeps standalone calls adjacent to results when instructions intervene", function()
                local messages = openai_mapper.map_messages({
                    { role = "user", content = "Question" },
                    { role = "function_call", function_call = { id = "a", name = "find", arguments = {} },
                        metadata = { thinking_kind = "text", thinking = "Inspect" } },
                    { role = "developer", content = "Check result" },
                    { role = "function_result", function_call_id = "a", content = "found" },
                }, { model = "openrouter/custom", text_content = "string",
                     system_placement = "leading", reasoning_replay = "reasoning_details" })
                test.eq(messages[2].reasoning, "Inspect")
                test.eq(messages[3].role, "tool")
                test.eq(messages[4].role, "user")
            end)

            it("never uses untyped display text or replays a summary alias", function()
                local messages = openai_mapper.map_messages({
                    { role = "user", content = "Question" },
                    { role = "assistant", content = "", reasoning = "Summary", metadata = { thinking_kind = "summary" } },
                    { role = "function_call", function_call = { id = "a", name = "find", arguments = {} },
                        metadata = { thinking = "UI text" } },
                }, { reasoning_replay = "reasoning" })
                test.is_nil(messages[2].reasoning)
            end)

            it("replays reasoning_details from metadata on assistant and standalone function_call when non-stale", function()
                local details = { { type = "reasoning.encrypted", data = "enc-1" } }
                local messages = openai_mapper.map_messages({
                    { role = "user", content = "Hi" },
                    { role = "function_call", function_call = { id = "c1", name = "t", arguments = {} },
                        metadata = { reasoning_details = details } },
                    { role = "function_result", name = "t", function_call_id = "c1", content = "ok" },
                    { role = "assistant", content = "", metadata = { reasoning_details = details, stale_thinking = true } },
                    { role = "function_call", function_call = { id = "c2", name = "t", arguments = {} } },
                    { role = "function_result", name = "t", function_call_id = "c2", content = "ok" },
                }, { model = "anthropic/claude-sonnet", reasoning_replay = "reasoning_details" })

                test.eq(messages[2].reasoning_details, details)
                test.is_nil(messages[2].reasoning_content)
                test.is_nil(messages[4].reasoning_details)
            end)
        end)

        describe("String text content", function()
            it("sends text-only system, developer and user content as one string", function()
                local messages = openai_mapper.map_messages({
                    { role = "system", content = "Be brief" },
                    { role = "developer", content = {{ type = "text", text = "Use Lua" }} },
                    { role = "user", content = {
                        { type = "text", text = "Hello" },
                        { type = "text", text = { text = " world" } }
                    } }
                }, { text_content = "string" })

                test.eq(#messages, 3)
                test.eq(messages[1].role, "system")
                test.eq(messages[1].content, "Be brief")
                test.eq(messages[2].role, "system")
                test.eq(messages[2].content, "Use Lua")
                test.eq(messages[3].content, "Hello world")
            end)

            it("keeps content parts for a message that carries an image", function()
                local messages = openai_mapper.map_messages({
                    { role = "user", content = {
                        { type = "text", text = "Describe" },
                        { type = "image", source = { type = "base64", mime_type = "image/png", data = "AAA" } }
                    } }
                }, { text_content = "string" })

                local parts = messages[1].content :: any
                test.eq(type(parts), "table")
                test.eq(parts[1].text, "Describe")
                test.eq(parts[2].type, "image_url")
                test.eq(parts[2].image_url.url, "data:image/png;base64,AAA")
            end)

            it("joins every text part, an empty one included", function()
                local messages = openai_mapper.map_messages({
                    { role = "system", content = "Rules" },
                    { role = "user", content = {{ type = "text", text = "" }, { type = "text", text = "Hi" }} }
                }, { text_content = "string" })

                test.eq(messages[2].content, "Hi")
            end)

            it("sends content parts when text_content is parts", function()
                local messages = openai_mapper.map_messages({
                    { role = "user", content = "Hello" }
                }, { text_content = "parts" })

                local parts = messages[1].content :: any
                test.eq(parts[1].type, "text")
                test.eq(parts[1].text, "Hello")
            end)

            it("resolves the text_content a driver context declares", function()
                test.eq(openai_mapper.text_content(nil), "parts")
                test.eq(openai_mapper.text_content(false), "parts")
                test.eq(openai_mapper.text_content("parts"), "parts")
                test.eq(openai_mapper.text_content("string"), "string")

                for _, invalid in ipairs({ "plain", true, 29 }) do
                    local form, err = openai_mapper.text_content(invalid)
                    test.is_nil(form)
                    test.contains(tostring(err), "text_content must be parts or string")
                end
            end)

            it("places no cache breakpoint on string content", function()
                local messages = openai_mapper.map_messages({
                    { role = "user", content = "Cached prefix" },
                    { role = "cache_marker" }
                }, { model = "anthropic/claude-sonnet", text_content = "string" })

                test.eq(messages[1].content, "Cached prefix")
            end)
        end)

        describe("Tool Mapping", function()
            it("should map contract tools to OpenAI format", function()
                local contract_tools = {
                    {
                        name = "get_weather",
                        description = "Get weather information",
                        schema = {
                            type = "object",
                            properties = {
                                location = { type = "string" },
                                units = { type = "string", enum = {"celsius", "fahrenheit"} }
                            },
                            required = { "location" }
                        }
                    },
                    {
                        name = "calculate",
                        description = "Perform calculations",
                        schema = {
                            type = "object",
                            properties = {
                                expression = { type = "string" }
                            },
                            required = { "expression" }
                        }
                    }
                }

                local openai_tools, tool_map = openai_mapper.map_tools(contract_tools)

                test.eq(#openai_tools, 2)
                test.eq(openai_tools[1].type, "function")
                test.eq(openai_tools[1]["function"].name, "get_weather")
                test.eq(openai_tools[1]["function"].description, "Get weather information")
                test.eq(openai_tools[1]["function"].parameters.type, "object")
                test.eq(openai_tools[1]["function"].parameters.properties.location.type, "string")

                test.not_nil(tool_map["get_weather"])
                test.not_nil(tool_map["calculate"])
            end)

            it("should handle empty tools array", function()
                local openai_tools, tool_map = openai_mapper.map_tools({})

                test.is_nil(openai_tools)
                test.is_nil(next(tool_map))
            end)

            it("should handle nil tools", function()
                local openai_tools, tool_map = openai_mapper.map_tools(nil)

                test.is_nil(openai_tools)
                test.is_nil(next(tool_map))
            end)

            it("should send a tool declared without a description", function()
                local openai_tools, tool_map = openai_mapper.map_tools({
                    { name = "ping", schema = { type = "object", properties = {} } }
                })

                test.eq(#openai_tools, 1)
                test.eq(openai_tools[1]["function"].name, "ping")
                test.is_nil(openai_tools[1]["function"].description)
                test.eq(openai_tools[1]["function"].parameters.type, "object")
                test.not_nil(tool_map["ping"])
            end)

            it("should skip tools with missing required fields", function()
                local contract_tools = {
                    {
                        name = "valid_tool",
                        description = "Valid tool",
                        schema = { type = "object" }
                    },
                    {
                        name = "invalid_tool"
                        -- Missing description and schema
                    }
                }

                local openai_tools, tool_map = openai_mapper.map_tools(contract_tools)

                test.eq(#openai_tools, 1)
                test.eq(openai_tools[1]["function"].name, "valid_tool")
                test.not_nil(tool_map["valid_tool"])
                test.is_nil(tool_map["invalid_tool"])
            end)
        end)

        describe("Tool Choice Mapping", function()
            local test_tools = {
                { name = "get_weather" },
                { name = "calculate" }
            }

            it("should map auto tool choice", function()
                local choice, error = openai_mapper.map_tool_choice("auto", test_tools)

                test.is_nil(error)
                test.eq(choice, "auto")
            end)

            it("should map none tool choice", function()
                local choice, error = openai_mapper.map_tool_choice("none", test_tools)

                test.is_nil(error)
                test.eq(choice, "none")
            end)

            it("should map any tool choice to required", function()
                local choice, error = openai_mapper.map_tool_choice("any", test_tools)

                test.is_nil(error)
                test.eq(choice, "required")
            end)

            it("should map specific tool name", function()
                local choice, error = openai_mapper.map_tool_choice("get_weather", test_tools)

                test.is_nil(error)
                test.eq(choice.type, "function")
                test.eq(choice["function"].name, "get_weather")
            end)

            it("should error on non-existent tool", function()
                local choice, error = openai_mapper.map_tool_choice("nonexistent_tool", test_tools)

                test.is_nil(choice)
                test.contains(tostring(error), "not found")
            end)

            it("should default to auto for nil input", function()
                local choice, error = openai_mapper.map_tool_choice(nil, test_tools)

                test.is_nil(error)
                test.eq(choice, "auto")
            end)
        end)

        describe("Options Mapping", function()
            it("should map standard options", function()
                local contract_options = {
                    temperature = 0.7,
                    max_tokens = 150,
                    top_p = 0.9,
                    frequency_penalty = 0.5,
                    presence_penalty = 0.3,
                    stop_sequences = {"STOP", "END"},
                    seed = 42,
                    user = "test-user"
                }

                local openai_options = openai_mapper.map_options(contract_options)

                test.eq(openai_options.temperature, 0.7)
                test.eq(openai_options.max_tokens, 150)
                test.eq(openai_options.top_p, 0.9)
                test.eq(openai_options.frequency_penalty, 0.5)
                test.eq(openai_options.presence_penalty, 0.3)
                test.not_nil(openai_options.stop)
                test.eq(#openai_options.stop, 2)
                test.eq(openai_options.stop[1], "STOP")
                test.eq(openai_options.stop[2], "END")
                test.eq(openai_options.seed, 42)
                test.eq(openai_options.user, "test-user")
            end)

            it("should handle reasoning model options", function()
                local contract_options = {
                    thinking_effort = 50,
                    max_tokens = 100,
                    temperature = 0.5
                }

                local openai_options = openai_mapper.map_options(contract_options, { thinking = "adaptive" })

                test.eq(openai_options.max_completion_tokens, 100)
                test.is_nil(openai_options.max_tokens)
                test.eq(openai_options.reasoning_effort, "medium")
                test.eq(openai_options.temperature, 0.5)
            end)

            it("should map thinking effort levels correctly", function()
                local test_cases = {
                    { effort = 10, expected = "low" },
                    { effort = 24, expected = "low" },
                    { effort = 25, expected = "medium" },
                    { effort = 50, expected = "medium" },
                    { effort = 74, expected = "medium" },
                    { effort = 75, expected = "high" },
                    { effort = 100, expected = "high" }
                }

                for _, case in ipairs(test_cases) do
                    local contract_options = {
                        thinking_effort = case.effort
                    }

                    local openai_options = openai_mapper.map_options(contract_options, { thinking = "adaptive" })

                    test.eq(openai_options.reasoning_effort, case.expected)
                end
            end)

            -- Many OpenAI-compatible servers (vLLM chat templates such as Gemma and
            -- Qwen) turn thinking on for any reasoning_effort they receive.
            it("should send no reasoning_effort for zero or absent thinking effort", function()
                for _, effort in ipairs({ 0, -1 }) do
                    local openai_options = openai_mapper.map_options({
                        thinking_effort = effort,
                        max_tokens = 100
                    }, { thinking = "adaptive" })

                    test.is_nil(openai_options.reasoning_effort)
                    test.eq(openai_options.max_completion_tokens, 100)
                end

                local absent = openai_mapper.map_options({ max_tokens = 100 }, { thinking = "adaptive" })
                test.is_nil(absent.reasoning_effort)
            end)

            it("should handle nil options", function()
                local openai_options = openai_mapper.map_options(nil)

                test.is_nil(next(openai_options))
            end)

            it("should handle empty options", function()
                local openai_options = openai_mapper.map_options({})

                test.is_nil(next(openai_options))
            end)
        end)

        describe("Tool Calls Response Mapping", function()
            it("should map OpenAI tool calls to contract format", function()
                local openai_tool_calls = {
                    {
                        id = "call_123",
                        type = "function",
                        ["function"] = {
                            name = "get_weather",
                            arguments = '{"location": "New York", "units": "celsius"}'
                        }
                    },
                    {
                        id = "call_456",
                        type = "function",
                        ["function"] = {
                            name = "calculate",
                            arguments = '{"expression": "2+2"}'
                        }
                    }
                }

                local tool_name_map = {
                    ["get_weather"] = { name = "get_weather" },
                    ["calculate"] = { name = "calculate" }
                }

                local contract_tool_calls = openai_mapper.map_tool_calls(openai_tool_calls, tool_name_map)

                test.eq(#contract_tool_calls, 2)

                local tc1 = contract_tool_calls[1]
                if tc1 then
                    test.eq(tc1.id, "call_123")
                    test.eq(tc1.name, "get_weather")
                    test.eq(tc1.arguments.location, "New York")
                    test.eq(tc1.arguments.units, "celsius")
                end

                local tc2 = contract_tool_calls[2]
                if tc2 then
                    test.eq(tc2.id, "call_456")
                    test.eq(tc2.name, "calculate")
                    test.eq(tc2.arguments.expression, "2+2")
                end
            end)

            it("preserves malformed arguments and the decoder error", function()
                local generator, lookup_err = registry.get("wippy.llm:generator")
                test.is_nil(lookup_err)
                assert(generator)
                local schema = generator.data.methods[1].output_schemas[1].definition
                for _, raw in ipairs({ 'invalid json {', '{"answer":', '' }) do
                    local _, expected_error = json.decode(raw)
                    test.not_nil(expected_error)
                    local calls = openai_mapper.map_tool_calls({ { id = "bad", type = "function", ["function"] = { name = "lookup", arguments = raw } } })
                    test.eq(#calls, 1)
                    test.eq(calls[1].id, "bad")
                    test.eq(calls[1].name, "lookup")
                    test.eq(calls[1].arguments, raw)
                    test.eq(calls[1].raw_arguments, raw)
                    test.eq(calls[1].arguments_error, tostring(expected_error))
                    local valid, validation_err = json.validate(schema, {
                        success = true, result = { content = "", tool_calls = calls }
                    })
                    test.is_nil(validation_err)
                    test.is_true(valid)
                end
            end)

            it("keeps valid and absent argument behavior unchanged", function()
                for _, raw in ipairs({ '{}', '{"answer":"done"}' }) do
                    local calls = openai_mapper.map_tool_calls({ { id = "good", ["function"] = { name = "lookup", arguments = raw } } })
                    local expected = json.decode(raw)
                    local expected_json = json.encode(expected)
                    local actual_json = json.encode(calls[1].arguments)
                    test.eq(actual_json, expected_json)
                    test.is_nil(calls[1].arguments_error)
                    test.is_nil(calls[1].raw_arguments)
                end
                local raw = nil
                local calls = openai_mapper.map_tool_calls({ { id = "good", ["function"] = { name = "lookup", arguments = raw } } })
                test.eq(type(calls[1].arguments), "table")
                test.is_nil(next(calls[1].arguments))
                test.is_nil(calls[1].arguments_error)
                test.is_nil(calls[1].raw_arguments)
            end)

            it("should handle nil tool calls", function()
                local contract_tool_calls = openai_mapper.map_tool_calls(nil, {})

                test.eq(#contract_tool_calls, 0)
            end)
        end)

        describe("Finish Reason Mapping", function()
            it("should map all OpenAI finish reasons correctly", function()
                local test_cases = {
                    { openai = "stop", expected = "stop" },
                    { openai = "length", expected = "length" },
                    { openai = "content_filter", expected = "filtered" },
                    { openai = "tool_calls", expected = "tool_call" },
                    { openai = "unknown_reason", expected = "error" },
                    { openai = nil, expected = "error" }
                }

                for _, case in ipairs(test_cases) do
                    local result = openai_mapper.map_finish_reason(case.openai)
                    test.eq(result, case.expected)
                end
            end)
        end)

        describe("Token Usage Mapping", function()
            it("should map standard token usage", function()
                local openai_usage = {
                    prompt_tokens = 100,
                    completion_tokens = 50,
                    total_tokens = 150
                }

                local contract_tokens = openai_mapper.map_tokens(openai_usage)

                test.eq(contract_tokens.prompt_tokens, 100)
                test.eq(contract_tokens.completion_tokens, 50)
                test.eq(contract_tokens.total_tokens, 150)
                test.eq(contract_tokens.cache_creation_input_tokens, 0)
                test.eq(contract_tokens.cache_read_input_tokens, 0)
                test.eq(contract_tokens.thinking_tokens, 0)
            end)

            it("should map reasoning tokens (thinking tokens)", function()
                local openai_usage = {
                    prompt_tokens = 100,
                    completion_tokens = 80,
                    total_tokens = 200,
                    completion_tokens_details = {
                        reasoning_tokens = 20
                    }
                }

                local contract_tokens = openai_mapper.map_tokens(openai_usage)

                test.eq(contract_tokens.thinking_tokens, 20)
                test.eq(contract_tokens.prompt_tokens, 100)
                test.eq(contract_tokens.completion_tokens, 80)
                test.eq(contract_tokens.total_tokens, 200)
            end)

            it("should map cache tokens", function()
                local openai_usage = {
                    prompt_tokens = 100,
                    completion_tokens = 50,
                    total_tokens = 150,
                    prompt_tokens_details = {
                        cached_tokens = 30
                    }
                }

                local contract_tokens = openai_mapper.map_tokens(openai_usage)

                test.eq(contract_tokens.cache_read_input_tokens, 30)
                test.eq(contract_tokens.cache_creation_input_tokens, 0)
                test.eq(contract_tokens.cache_write_tokens, 0)
                test.eq(contract_tokens.prompt_tokens, 70) -- adjusted: total minus cached
                test.eq(contract_tokens.completion_tokens, 50)
            end)

            it("should handle nil usage", function()
                local contract_tokens = openai_mapper.map_tokens(nil)

                test.is_nil(contract_tokens)
            end)

            it("should handle partial usage data", function()
                local openai_usage = {
                    prompt_tokens = 50
                    -- Missing other fields
                }

                local contract_tokens = openai_mapper.map_tokens(openai_usage)

                test.eq(contract_tokens.prompt_tokens, 50)
                test.eq(contract_tokens.completion_tokens, 0)
                test.eq(contract_tokens.total_tokens, 0)
                test.eq(contract_tokens.thinking_tokens, 0)
            end)
        end)

        describe("Success Response Mapping", function()
            it("should map text-only response", function()
                local openai_response = {
                    choices = {
                        {
                            message = {
                                content = "Hello, world!"
                            },
                            finish_reason = "stop"
                        }
                    },
                    usage = {
                        prompt_tokens = 10,
                        completion_tokens = 5,
                        total_tokens = 15
                    },
                    metadata = { request_id = "req_test123" }
                }

                local context = { tool_name_map = {} }
                local contract_response = openai_mapper.map_success_response(openai_response, context) :: any

                test.is_true(contract_response.success)
                test.eq(contract_response.result.content, "Hello, world!")
                test.not_nil(contract_response.result.tool_calls)
                test.eq(#contract_response.result.tool_calls, 0)
                test.eq(contract_response.finish_reason, "stop")
                test.eq(contract_response.tokens.prompt_tokens, 10)
            end)

            it("should map tool call response", function()
                local openai_response = {
                    choices = {
                        {
                            message = {
                                content = "I'll help with that.",
                                tool_calls = {
                                    {
                                        id = "call_123",
                                        type = "function",
                                        ["function"] = {
                                            name = "calculate",
                                            arguments = '{"expression": "2+2"}'
                                        }
                                    }
                                }
                            },
                            finish_reason = "tool_calls"
                        }
                    },
                    usage = {
                        prompt_tokens = 20,
                        completion_tokens = 10,
                        total_tokens = 30
                    },
                    metadata = { request_id = "req_tool123" }
                }

                local context = {
                    tool_name_map = {
                        ["calculate"] = { name = "calculate" }
                    }
                }

                local contract_response = openai_mapper.map_success_response(openai_response, context) :: any

                test.is_true(contract_response.success)
                test.eq(contract_response.result.content, "I'll help with that.")
                local tc = contract_response.result.tool_calls :: any
                test.eq(#tc, 1)
                test.eq(tc[1].name, "calculate")
                test.eq(contract_response.finish_reason, "tool_call")
            end)

            it("should handle refusal responses", function()
                local openai_response = {
                    choices = {
                        {
                            message = {
                                refusal = "I cannot assist with that request."
                            },
                            finish_reason = "stop"
                        }
                    },
                    usage = {
                        prompt_tokens = 15,
                        completion_tokens = 8,
                        total_tokens = 23
                    },
                    metadata = { request_id = "req_refusal123" }
                }

                local err_builder = output.errors.generate({ _provider_id = "openai_compat" })
                    :classifier(openai_mapper.classify_error)
                local context = { tool_name_map = {}, err = err_builder }
                local contract_response, err = openai_mapper.map_success_response(openai_response, context)

                test.is_nil(contract_response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "refused")
                test.contains(tostring(err:message()), "I cannot assist with that request.")
            end)
        end)

        describe("Reasoning Response Mapping", function()
            -- A vLLM 0.30 chat completion with a reasoning parser: the reasoning
            -- sits beside the answer on the message as `reasoning`.
            local vllm_response = [[{"choices":[{"finish_reason":"stop","index":0,"message":{"content":"51",
                "reasoning":"The user wants 17 multiplied by 3.\n17 * 3 = 51.","role":"assistant"},"stop_reason":106}],
                "created":1795334197,"id":"chatcmpl-9e6490d47c5a8c39","model":"gemma-4-26b","object":"chat.completion",
                "usage":{"completion_tokens":145,"completion_tokens_details":{"reasoning_tokens":140},
                "prompt_tokens":27,"total_tokens":172}}]]

            it("maps message reasoning to metadata.thinking with its thinking tokens", function()
                local decoded = json.decode(vllm_response)
                local response = openai_mapper.map_success_response(decoded, { tool_name_map = {} }) :: any

                test.eq(response.result.content, "51")
                test.eq(response.metadata.thinking, "The user wants 17 multiplied by 3.\n17 * 3 = 51.")
                test.is_nil(response.metadata.reasoning_details)
                test.eq(response.tokens.thinking_tokens, 140)
                test.eq(response.tokens.completion_tokens, 145)
            end)

            it("maps message reasoning_content to metadata.thinking", function()
                local response = openai_mapper.map_success_response({
                    choices = { { message = { role = "assistant", content = "51",
                        reasoning_content = "17 * 3 = 51." }, finish_reason = "stop" } },
                    usage = { prompt_tokens = 25, completion_tokens = 46, total_tokens = 71,
                        completion_tokens_details = { reasoning_tokens = 38 } }
                }, { tool_name_map = {} }) :: any

                test.eq(response.result.content, "51")
                test.eq(response.metadata.thinking, "17 * 3 = 51.")
                test.eq(response.tokens.thinking_tokens, 38)
            end)

            it("takes the thinking of a message with reasoning_details from the details alone", function()
                local details = { { type = "reasoning.text", text = "First. " }, { type = "reasoning.text", text = "Second." } }
                local response = openai_mapper.map_success_response({
                    choices = { { message = { role = "assistant", content = "done",
                        reasoning = "First. Second.", reasoning_details = details }, finish_reason = "stop" } }
                }, { tool_name_map = {} }) :: any

                test.eq(response.metadata.thinking, "First. Second.")
                test.eq(response.metadata.reasoning_details, details)
            end)

            it("uses plain reasoning when the details have no text", function()
                for _, details in ipairs({ {}, { { type = "reasoning.encrypted" }, { text = "" } } }) do
                    local response = openai_mapper.map_success_response({
                        choices = { { message = { content = "done", reasoning = "Plain.",
                            reasoning_details = details }, finish_reason = "stop" } }
                    }, { tool_name_map = {} }) :: any

                    test.eq(response.metadata.thinking, "Plain.")
                    test.eq(response.metadata.reasoning_details, details)
                end
            end)

            it("keeps top-level reasoning_details", function()
                local details = { { type = "reasoning.text", text = "Top level." } }
                local response = openai_mapper.map_success_response({
                    reasoning_details = details,
                    choices = { { message = { role = "assistant", content = "done" }, finish_reason = "stop" } }
                }, { tool_name_map = {} }) :: any

                test.eq(response.metadata.thinking, "Top level.")
                test.eq(response.metadata.reasoning_details, details)
            end)

            it("sets no thinking for a message without reasoning", function()
                local response = openai_mapper.map_success_response(json.decode(
                    [[{"choices":[{"finish_reason":"stop","index":0,"message":{"content":"51","role":"assistant"}}],
                    "usage":{"completion_tokens":3,"completion_tokens_details":{"reasoning_tokens":0},
                    "prompt_tokens":24,"total_tokens":27}}]]), { tool_name_map = {} }) :: any

                test.eq(response.result.content, "51")
                test.eq(response.metadata.thinking, "")
                test.eq(response.metadata.thinking_kind, "none")
                test.eq(response.tokens.thinking_tokens, 0)
            end)
        end)

        describe("Error Classification", function()
            -- classify_error is a pure function returning (kind, message, details).

            it("should classify errors by status code", function()
                local test_cases = {
                    { status = 401, kind = "authentication_error",   message = "Invalid API key" },
                    { status = 404, kind = "model_error",            message = "Model not found" },
                    { status = 429, kind = "rate_limit_exceeded",    message = "Rate limit exceeded" },
                    { status = 500, kind = "server_error",           message = "Internal server error" }
                }

                for _, case in ipairs(test_cases) do
                    local k, m, d = openai_mapper.classify_error({
                        status_code = case.status,
                        message = case.message
                    })

                    test.eq(k, case.kind)
                    test.eq(m, case.message)
                    test.not_nil(d)
                    test.eq(d.status_code, case.status)
                end
            end)

            it("should classify errors by message content", function()
                local test_cases = {
                    { message = "context length exceeded",            kind = "context_length_exceeded" },
                    { message = "maximum context length is 4096 tokens", kind = "context_length_exceeded" },
                    { message = "string too long",                    kind = "context_length_exceeded" },
                    { message = "content policy violation",           kind = "content_filtered" },
                    { message = "content filter triggered",           kind = "content_filtered" }
                }

                for _, case in ipairs(test_cases) do
                    local k = openai_mapper.classify_error({
                        status_code = 400,
                        message = case.message
                    })

                    test.eq(k, case.kind)
                end
            end)

            it("should handle nil error", function()
                local k, m = openai_mapper.classify_error(nil)
                test.eq(k, "server_error")
                test.eq(m, "Unknown OpenAI-compatible error")
            end)

            it("should expose status_code, code, type, param in details", function()
                local _, _, d = openai_mapper.classify_error({
                    status_code = 400,
                    message = "Bad",
                    code = "invalid_param",
                    type = "invalid_request_error",
                    param = "model"
                })
                test.eq(d.status_code, 400)
                test.eq(d.code, "invalid_param")
                test.eq(d.type, "invalid_request_error")
                test.eq(d.param, "model")
            end)
        end)

        describe("Error Builder Integration", function()
            it("should build a structured error with provider context for HTTP errors", function()
                local err = output.errors.generate({ _provider_id = "openai_compat", model = "llama-3.3" })
                    :classifier(openai_mapper.classify_error)
                    :from({ status_code = 401, message = "Invalid API key" })
                    :build()

                test.eq(err:kind(), "PermissionDenied")
                test.eq(err:message(), "Invalid API key")
                test.eq(err:retryable(), false)
                local d = err:details() :: any
                test.eq(d.provider, "openai_compat")
                test.eq(d.operation, "generate")
                test.eq(d.model, "llama-3.3")
                test.eq(d.status_code, 401)
            end)

            it("should mark 429 as retryable through the builder", function()
                local err = output.errors.generate({ _provider_id = "openai_compat" })
                    :classifier(openai_mapper.classify_error)
                    :from({ status_code = 429, message = "Rate limited" })
                    :build()
                test.eq(err:kind(), "RateLimited")
                test.eq(err:retryable(), true)
            end)
        end)

        describe("Tool JSON fidelity", function()
            local json_extensions = json :: any
            local raw = json_extensions.raw
            local it_with_raw = raw and it or it_skip

            it("keeps null tool call arguments when supported by the runtime", function()
                local calls = openai_mapper.map_tool_calls({
                    { id = "c1", type = "function", ["function"] = { name = "lookup", arguments = '{"items":[1,null],"q":null,"r":1}' } }
                })
                local args = calls[1].arguments
                test.eq(args.q, json_extensions.null)
                test.eq(args.items[2], json_extensions.null)
                test.is_nil(calls[1].raw_arguments)
                test.is_nil(calls[1].arguments_error)
                test.eq(args.r, 1)
                local expected = json_extensions.null and '{"items":[1,null],"q":null,"r":1}' or '{"items":[1],"r":1}'
                test.eq(json.encode(args), expected)
            end)

            it_with_raw("sends a json.raw tool schema with its property order", function()
                local text = '{"type":"object","properties":{"zeta":{"type":"string"},"alpha":{"type":["integer","null"]}},"required":["zeta","alpha"],"additionalProperties":false}'
                local schema, raw_err = raw(text)
                test.is_nil(raw_err)
                local tools = openai_mapper.map_tools({ { name = "lookup", description = "Look up", schema = schema } })
                test.is_true(json.encode(tools):find('"parameters":' .. text, 1, true) ~= nil)
            end)

            it("replays invalid or truncated raw string tool arguments as valid JSON without losing visibility", function()
                local raw_truncated = '{"path":"/tmp/foo.lua","content":"local x = 1'
                local mapped = openai_mapper.map_messages({
                    { role = "user", content = "Write foo.lua" },
                    { role = "function_call", function_call = { id = "call_bad", name = "write_file", arguments = raw_truncated } },
                    { role = "function_result", function_call_id = "call_bad", name = "write_file", content = "Failed to parse arguments", is_error = true },
                    { role = "function_call", function_call = { id = "call_empty", name = "write_file", arguments = "" } },
                    { role = "function_result", function_call_id = "call_empty", name = "write_file", content = "Failed to parse arguments", is_error = true },
                    { role = "function_call", function_call = { id = "call_nil", name = "ping", arguments = nil } },
                    { role = "function_result", function_call_id = "call_nil", name = "ping", content = "ok" },
                })

                local args_bad = mapped[2].tool_calls[1]["function"].arguments
                local decoded_bad, err_bad = json.decode(args_bad)
                test.is_nil(err_bad)
                test.eq(decoded_bad._raw_arguments, raw_truncated)

                local args_empty = mapped[4].tool_calls[1]["function"].arguments
                local decoded_empty, err_empty = json.decode(args_empty)
                test.is_nil(err_empty)
                test.eq(decoded_empty._raw_arguments, "")

                local args_nil = mapped[6].tool_calls[1]["function"].arguments
                test.eq(args_nil, "{}")
            end)
        end)
    end)
end

return require("test").run_cases(define_tests)
