local prompt = require("prompt")
local json = require("json")

local function define_tests()
    describe("Prompt Library", function()
        it("preserves positional messages on both sides of consolidation", function()
            for _, role in ipairs({ "system", "developer", "user", "assistant" }) do
                local builder = prompt.new()
                builder:add_message(role, { prompt.text("before") })
                builder:add_message(role, { prompt.text("boundary") }, nil, { preserve_position = true })
                builder:add_message(role, { prompt.text("after") })
                for _, messages in ipairs({ builder:get_messages(), builder:clone():get_messages() }) do
                    test.eq(#messages, 3)
                    test.eq(messages[1].content[1].text, "before")
                    test.eq(messages[2].content[1].text, "boundary")
                    test.is_true(messages[2].metadata.preserve_position)
                    test.eq(messages[3].content[1].text, "after")
                end
            end
        end)
        it("keeps a guard_content user message apart from the user messages around it", function()
            local builder = prompt.new()
            builder:add_user("Host context")
            builder:add_user("My own words", { guard_content = true })
            builder:add_user("Host addition")
            for _, messages in ipairs({ builder:get_messages(), builder:clone():get_messages() }) do
                test.eq(#messages, 3)
                test.eq(messages[1].content[1].text, "Host context")
                test.eq(#messages[2].content, 1)
                test.eq(messages[2].content[1].text, "My own words")
                test.is_true(messages[2].metadata.guard_content)
                test.eq(messages[3].content[1].text, "Host addition")
            end
        end)
        it("keeps positional notes and thinking metadata through clone", function()
            local blocks = { { type = "thinking", thinking = "plan", signature = "sig" } }
            local builder = prompt.new()
            builder:add_user("question")
            builder:add_system("note", { preserve_position = true })
            builder:add_developer("guidance", { preserve_position = true })
            builder:add_function_call("lookup", "{}", "call_1")
            builder.messages[#builder.messages].metadata = { thinking_blocks = blocks }
            local cloned: any = builder:clone()
            local messages = cloned:get_messages()
            test.eq(#messages, 4)
            test.eq(messages[2].role, prompt.ROLE.SYSTEM)
            test.is_true(messages[2].metadata.preserve_position)
            test.eq(messages[3].role, prompt.ROLE.DEVELOPER)
            test.is_true(messages[3].metadata.preserve_position)
            test.eq(#messages[4].metadata.thinking_blocks, 1)
            test.eq(messages[4].metadata.thinking_blocks[1].signature, "sig")
        end)

        describe("drop_stale_thinking", function()
            local function block(name)
                return { { type = "thinking", thinking = name, signature = "sig-" .. name } }
            end

            local function history()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_function_call("lookup", "{}", "call_1")
                builder.messages[#builder.messages].metadata = { thinking_blocks = block("a"), turn = 1 }
                builder:add_function_result("lookup", "found", "call_1")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("answer one") }, nil,
                    { thinking_blocks = block("b"), turn = 1 })
                builder:add_user("second")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("answer two") }, nil,
                    { thinking_blocks = block("c"), turn = 2 })
                return builder
            end

            local function thinking_of(messages, index)
                local blocks = messages[index].metadata.thinking_blocks
                return blocks and blocks[1] and blocks[1].thinking or nil
            end

            it("strips thinking blocks from a leading run of older messages", function()
                local builder = history()
                local dropped, err = builder:drop_stale_thinking(function(msg) return msg.metadata.turn >= 2 end)
                test.is_nil(err)
                test.eq(dropped, builder)
                local messages = builder:get_messages()
                test.is_nil(messages[2].metadata.thinking_blocks)
                test.eq(messages[2].metadata.turn, 1)
                test.eq(messages[2].function_call.id, "call_1")
                test.is_nil(messages[4].metadata.thinking_blocks)
                test.eq(messages[4].content[1].text, "answer one")
                test.eq(thinking_of(messages, 6), "c")
            end)

            it("keeps every block when all messages are current", function()
                local builder = history()
                local _, err = builder:drop_stale_thinking(function() return true end)
                test.is_nil(err)
                local messages = builder:get_messages()
                test.eq(thinking_of(messages, 2), "a")
                test.eq(thinking_of(messages, 4), "b")
                test.eq(thinking_of(messages, 6), "c")
            end)

            it("strips every block up to the last stale message", function()
                local builder = history()
                local _, err = builder:drop_stale_thinking(function(msg)
                    return msg.metadata.thinking_blocks[1].thinking ~= "b"
                end)
                test.is_nil(err)
                local messages = builder:get_messages()
                test.is_nil(messages[2].metadata.thinking_blocks)
                test.is_nil(messages[4].metadata.thinking_blocks)
                test.eq(thinking_of(messages, 6), "c")
            end)

            it("treats an empty thinking block list as carrying nothing", function()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("old") }, nil, { thinking_blocks = {} })
                builder:add_user("second")
                builder:add_function_call("lookup", "{}", "call_open")
                builder.messages[#builder.messages].metadata = { thinking_blocks = {} }
                local consulted = 0
                local dropped, err = builder:drop_stale_thinking(function()
                    consulted = consulted + 1
                    return false
                end)
                test.is_nil(err)
                test.eq(dropped, builder)
                test.eq(consulted, 0)
            end)

            it("refuses to strip a function call whose result is not present", function()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("old") }, nil, { thinking_blocks = block("a") })
                builder:add_user("second")
                builder:add_function_call("lookup", "{}", "call_open")
                builder.messages[#builder.messages].metadata = { thinking_blocks = block("b") }
                builder:add_user("later")
                local dropped, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(dropped)
                test.contains(tostring(err), "call_open")
                local messages = builder:get_messages()
                test.eq(thinking_of(messages, 2), "a")
                test.eq(thinking_of(messages, 4), "b")
            end)

            it("refuses to strip an assistant message whose turn still has an open call", function()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("Looking it up") }, nil,
                    { thinking_blocks = block("a") })
                builder:add_function_call("lookup", "{}", "call_done")
                builder:add_function_call("fetch", "{}", "call_open")
                builder:add_function_result("lookup", "found", "call_done")
                builder:add_assistant("Partial summary")
                builder:add_user("later")
                local dropped, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(dropped)
                test.contains(tostring(err), "call_open")
                test.contains(tostring(err), "fetch")
                test.eq(thinking_of(builder:get_messages(), 2), "a")
            end)

            it("refuses to strip an assistant message with an unanswered function call part", function()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, {
                    prompt.text("Looking it up"),
                    { type = "function_call", id = "call_part", name = "lookup", arguments = "{}" },
                }, nil, { thinking_blocks = block("a") })
                builder:add_user("later")
                local dropped, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(dropped)
                test.contains(tostring(err), "call_part")
                test.contains(tostring(err), "lookup")
            end)

            it("strips an assistant turn once every call in it has a result", function()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("Looking it up") }, nil,
                    { thinking_blocks = block("a") })
                builder:add_function_call("lookup", "{}", "call_1")
                builder:add_function_call("fetch", "{}", "call_2")
                builder:add_function_result("lookup", "found", "call_1")
                builder:add_function_result("fetch", "fetched", "call_2")
                builder:add_assistant("Summary")
                builder:add_user("later")
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                test.is_nil(builder:get_messages()[2].metadata.thinking_blocks)
            end)

            local function current_round()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("old answer") }, nil,
                    { thinking_blocks = block("earlier") })
                builder:add_user("second")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("Looking it up") }, nil,
                    { thinking_blocks = block("round") })
                builder:add_function_call("lookup", "{}", "call_1")
                builder:add_function_result("lookup", "found", "call_1")
                return builder
            end

            for _, role in ipairs({ "cache_marker", "system" }) do
                local function transparent_row()
                    return { role = role, content = { prompt.text("policy") }, marker_id = "m" }
                end

                it("keeps and marks the current round across " .. role, function()
                    for _, placement in ipairs({ 3, 4 }) do
                        local builder = prompt.new()
                        builder:add_user("q")
                        builder:add_assistant("A", { thinking_blocks = block("round") })
                        builder:add_function_call("lookup", "{}", "call_1")
                        builder:add_function_result("lookup", "found", "call_1")
                        table.insert(builder.messages, placement, transparent_row())
                        local consulted = 0
                        local dropped, err = builder:drop_stale_thinking(function()
                            consulted = consulted + 1
                            return false
                        end)
                        test.is_nil(err)
                        test.eq(dropped, builder)
                        test.eq(thinking_of(builder.messages, 2), "round", "current thinking survives " .. role)
                        test.eq(consulted, 0)
                        builder:mark_stale_thinking(function() return false end)
                        test.is_true(builder.messages[2].metadata.stale_thinking)
                        test.eq(thinking_of(builder.messages, 2), "round")
                    end
                end)

                for _, carrier in ipairs({ "before", "after" }) do
                    it("protects an open call with thinking " .. carrier .. " " .. role, function()
                        local builder = prompt.new()
                        builder:add_user("q")
                        builder:add_assistant("A", carrier == "before" and { thinking_blocks = block("round") } or nil)
                        builder:add_function_call("lookup", "{}", "call_open")
                        builder:add_function_call("fetch", "{}", "call_done")
                        if carrier == "after" then builder.messages[4].metadata = { thinking_blocks = block("round") } end
                        builder:add_function_result("fetch", "found", "call_done")
                        builder:add_assistant("later")
                        builder:add_user("next")
                        table.insert(builder.messages, carrier == "before" and 3 or 4, transparent_row())
                        local dropped, err = builder:drop_stale_thinking(function() return false end)
                        test.is_nil(dropped, "open call across " .. role)
                        test.contains(tostring(err), "call_open")
                        test.eq(thinking_of(builder.messages, carrier == "before" and 2 or 5), "round")
                    end)
                end
            end

            it("keeps the round when a user message joins its tool-result turn", function()
                local builder = current_round()
                builder:add_user("Use metric units")
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                local messages = builder:get_messages()
                test.is_nil(messages[2].metadata.thinking_blocks)
                test.eq(thinking_of(messages, 4), "round")
            end)

            it("keeps the round when its tool result carries images", function()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("Taking a screenshot") }, nil,
                    { thinking_blocks = block("round") })
                builder:add_function_call("screenshot", "{}", "call_1")
                builder:add_function_result("screenshot",
                    '{"result":"captured","_images":[{"url":"https://example.com/shot.png"}]}', "call_1")
                local processed = prompt.new(builder:get_messages())
                local last = processed.messages[#processed.messages]
                test.eq(last.role, prompt.ROLE.USER)
                test.eq(last.content[1].type, "image")
                local _, err = processed:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                test.eq(thinking_of(processed:get_messages(), 2), "round")
            end)

            local function answered()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("answer") }, nil,
                    { thinking_blocks = block("stale") })
                return builder
            end

            it("strips a stale text-only turn that a developer note follows", function()
                local builder = answered()
                builder:add_developer("Lifecycle note")
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                test.is_nil(builder:get_messages()[2].metadata.thinking_blocks)
            end)

            it("strips a stale text-only turn that a positional system note follows", function()
                local builder = answered()
                builder:add_system("Stopped by the user", { preserve_position = true })
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                test.is_nil(builder:get_messages()[2].metadata.thinking_blocks)
            end)

            it("keeps the round when a developer note follows its tool results", function()
                local builder = current_round()
                builder:add_developer("Reminder")
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                test.eq(thinking_of(builder:get_messages(), 4), "round")
            end)

            it("keeps the last turn current when only a hoisted system message follows", function()
                local builder = answered()
                builder:add_system("Mode: review")
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                test.eq(thinking_of(builder:get_messages(), 2), "stale")
            end)

            it("strips a stale text-only turn that a user message follows", function()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("answer") }, nil,
                    { thinking_blocks = block("stale") })
                builder:add_user("second")
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                test.is_nil(builder:get_messages()[2].metadata.thinking_blocks)
            end)

            it("keeps the current round's blocks when its results end the history", function()
                local builder = current_round()
                builder:add_developer("Reminder", { preserve_position = true })
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                local messages = builder:get_messages()
                test.is_nil(messages[2].metadata.thinking_blocks)
                test.eq(thinking_of(messages, 4), "round")
            end)

            it("keeps the current round's blocks while its calls await results", function()
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("Looking it up") }, nil,
                    { thinking_blocks = block("round") })
                builder:add_function_call("lookup", "{}", "call_open")
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                test.eq(thinking_of(builder:get_messages(), 2), "round")
            end)

            it("strips the same turn once a later assistant turn closes the round", function()
                local builder = current_round()
                builder:add_assistant("Final answer")
                builder:add_user("third")
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                local messages = builder:get_messages()
                test.is_nil(messages[2].metadata.thinking_blocks)
                test.is_nil(messages[4].metadata.thinking_blocks)
            end)

            it("leaves the caller's message tables unchanged when it strips", function()
                local persisted = { role = prompt.ROLE.ASSISTANT, content = { prompt.text("old") },
                    metadata = { thinking_blocks = block("a"), turn = 1 } }
                local builder = prompt.new({
                    { role = prompt.ROLE.USER, content = { prompt.text("question") } },
                    persisted,
                    { role = prompt.ROLE.USER, content = { prompt.text("again") } },
                })
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                test.eq(#persisted.metadata.thinking_blocks, 1)
                local stripped = builder:get_messages()[2]
                test.is_nil(stripped.metadata.thinking_blocks)
                test.eq(stripped.metadata.turn, 1)
                test.eq(stripped.content[1].text, "old")
            end)

            it("is a no-op when no message carries thinking blocks", function()
                local builder = prompt.new()
                builder:add_user("hello")
                builder:add_assistant("hi", { turn = 1 })
                builder:add_function_call("lookup", "{}", "call_1")
                local consulted = false
                local dropped, err = builder:drop_stale_thinking(function()
                    consulted = true
                    return false
                end)
                test.is_nil(err)
                test.eq(dropped, builder)
                test.is_false(consulted)
                local messages = builder:get_messages()
                test.eq(#messages, 3)
                test.eq(messages[2].metadata.turn, 1)
                test.is_nil(messages[3].metadata)
            end)

            it("drops and marks stale reasoning_details alongside thinking_blocks", function()
                local details = { { type = "reasoning.encrypted", data = "enc-1" } }
                local builder = prompt.new()
                builder:add_user("first")
                builder:add_message(prompt.ROLE.ASSISTANT, { prompt.text("answer one") }, nil,
                    { reasoning_details = details, turn = 1 })
                builder:add_user("second")
                builder:add_function_call("lookup", "{}", "call_2")
                builder.messages[#builder.messages].metadata = { reasoning_details = details, turn = 2 }
                builder:add_function_result("lookup", "found", "call_2")

                local _, err = builder:drop_stale_thinking(function(msg) return msg.metadata.turn >= 2 end)
                test.is_nil(err)
                local after_drop = builder:get_messages()
                test.is_nil(after_drop[2].metadata.reasoning_details)
                test.eq(after_drop[4].metadata.reasoning_details, details)

                builder:mark_stale_thinking(function() return false end)
                local after_mark = builder:get_messages()
                test.is_true(after_mark[4].metadata.stale_thinking)
            end)

            it("drops legacy reasoning fields without mutating stored rows and retains display text", function()
                local details = { { type = "reasoning.encrypted", data = "encrypted" } }
                local legacy = { role = prompt.ROLE.ASSISTANT, content = { prompt.text("answer") },
                    reasoning_details = details, reasoning_content = "old content", reasoning = "old reasoning" }
                local display = { role = prompt.ROLE.ASSISTANT, content = { prompt.text("answer") },
                    metadata = { thinking = "visible thought", thinking_kind = "text", reasoning_details = details } }
                local builder = prompt.new({
                    { role = prompt.ROLE.USER, content = { prompt.text("first") } }, legacy,
                    { role = prompt.ROLE.USER, content = { prompt.text("second") } }, display,
                    { role = prompt.ROLE.USER, content = { prompt.text("third") } },
                })
                local _, err = builder:drop_stale_thinking(function() return false end)
                test.is_nil(err)
                local rows = builder:get_messages()
                test.is_nil(rows[2].reasoning_details)
                test.is_nil(rows[2].reasoning_content)
                test.is_nil(rows[2].reasoning)
                test.eq(legacy.reasoning_details, details)
                test.eq(legacy.reasoning_content, "old content")
                test.is_nil(rows[4].metadata.reasoning_details)
                test.eq(rows[4].metadata.thinking, "visible thought")
                test.is_true(rows[4].metadata.stale_thinking)
                test.is_nil(display.metadata.stale_thinking)
            end)

            it("marks stale plaintext and legacy reasoning in the current round", function()
                for _, row in ipairs({
                    { role = prompt.ROLE.FUNCTION_CALL, function_call = { id = "c", name = "lookup", arguments = "{}" },
                        reasoning_details = { { type = "reasoning.encrypted", data = "encrypted" } } },
                    { role = prompt.ROLE.FUNCTION_CALL, function_call = { id = "c", name = "lookup", arguments = "{}" },
                        reasoning_content = "legacy" },
                    { role = prompt.ROLE.FUNCTION_CALL, function_call = { id = "c", name = "lookup", arguments = "{}" },
                        metadata = { thinking = "visible", thinking_kind = "text" } },
                }) do
                    local builder = prompt.new({ { role = prompt.ROLE.USER, content = { prompt.text("question") } }, row })
                    local _, err = builder:drop_stale_thinking(function() return false end)
                    test.is_nil(err)
                    builder:mark_stale_thinking(function() return false end)
                    test.is_true(builder:get_messages()[2].metadata.stale_thinking)
                    test.is_nil(row.metadata and row.metadata.stale_thinking)
                end
            end)
        end)

        describe("active_user_turn_start", function()
            it("ignores tool-result image and steering user messages after function_result", function()
                local messages = {
                    { role = prompt.ROLE.SYSTEM, content = "sys" },
                    { role = prompt.ROLE.USER, content = "first" },
                    { role = prompt.ROLE.ASSISTANT, content = "done" },
                    { role = prompt.ROLE.USER, content = "second" },
                    { role = prompt.ROLE.FUNCTION_CALL, function_call = { id = "c1", name = "snap", arguments = "{}" } },
                    { role = prompt.ROLE.FUNCTION_RESULT, function_call_id = "c1", name = "snap", content = "ok" },
                    { role = prompt.ROLE.USER, content = { { type = "image", source = { type = "url", url = "https://x/1.png" } } } },
                    { role = prompt.ROLE.FUNCTION_CALL, function_call = { id = "c2", name = "check", arguments = "{}" } },
                    { role = prompt.ROLE.FUNCTION_RESULT, function_call_id = "c2", name = "check", content = "ok" },
                    { role = prompt.ROLE.USER, content = "steering reminder" },
                }
                test.eq(prompt.active_user_turn_start(messages), 4)
            end)

            it("returns 0 when no user message exists", function()
                test.eq(prompt.active_user_turn_start({
                    { role = prompt.ROLE.SYSTEM, content = "sys" },
                    { role = prompt.ROLE.FUNCTION_CALL, function_call = { id = "c1", name = "f", arguments = "{}" } },
                }), 0)
            end)
        end)

        it("preserves explicit result failures through build and clone without inspecting success payloads", function()
            local builder = prompt.new()
            builder:add_function_result("lookup", "denied", "failed", { is_error = true })
            builder:add_function_result("lookup", '{"error":"application data"}', "success")
            local cloned = builder:clone()
            for _, messages in ipairs({ builder:get_messages(), cloned:get_messages() }) do
                test.is_true(messages[1].is_error)
                test.eq(messages[1].function_call_id, "failed")
                test.eq(messages[1].content[1].text, "denied")
                test.is_nil(messages[2].is_error)
                test.eq(messages[2].content[1].text, '{"error":"application data"}')
            end
        end)

        it("keeps a function result's metadata through build and clone", function()
            local source = { loaded_traits = { agent = "app:agent", keys = { "app:pack" } } }
            local builder = prompt.new()
            builder:add_function_result("load", "loaded", "call_1", { metadata = source })
            builder:add_function_result("lookup", "found", "call_2")
            source.loaded_traits = nil
            local cloned = builder:clone()
            for _, messages in ipairs({ builder:get_messages(), cloned:get_messages() }) do
                test.eq(messages[1].metadata.loaded_traits.agent, "app:agent")
                test.eq(messages[1].metadata.loaded_traits.keys[1], "app:pack")
                test.is_nil(messages[1].is_error)
                test.is_nil(messages[2].metadata)
            end
        end)

        it("should create a basic prompt with system, user, and assistant messages", function()
            local builder = prompt.new()

            builder:add_system("You are a helpful assistant.", nil)
            builder:add_user("Hello, can you help me?", nil)
            builder:add_assistant("Of course! What do you need help with?", nil)

            local messages = builder:get_messages()

            test.eq(#messages, 3, "Expected 3 messages")

            local msg1 = assert(messages[1])
            local msg2 = assert(messages[2])
            local msg3 = assert(messages[3])

            test.eq(msg1.role, "system", "First message should be system")
            test.eq(msg2.role, "user", "Second message should be user")
            test.eq(msg3.role, "assistant", "Third message should be assistant")

            local part1 = assert(msg1.content[1])
            local part2 = assert(msg2.content[1])
            local part3 = assert(msg3.content[1])

            test.eq(part1.text, "You are a helpful assistant.")
            test.eq(part2.text, "Hello, can you help me?")
            test.eq(part3.text, "Of course! What do you need help with?")
        end)

        it("should support developer messages", function()
            local builder = prompt.new()

            builder:add_system("You are a helpful assistant.", nil)
            builder:add_user("How do I fix this code error?", nil)
            builder:add_developer("User is asking about code errors. Provide debugging steps.", nil)
            builder:add_assistant("I'd be happy to help debug your code.", nil)

            local messages = builder:get_messages()
            test.eq(#messages, 4, "Expected 4 messages with developer message")

            local msg1 = assert(messages[1])
            local msg2 = assert(messages[2])
            local msg3 = assert(messages[3])
            local msg4 = assert(messages[4])

            test.eq(msg1.role, "system")
            test.eq(msg2.role, "user")
            test.eq(msg3.role, "developer", "Third message should be developer")

            local part3 = assert(msg3.content[1])
            test.eq(part3.text, "User is asking about code errors. Provide debugging steps.")
            test.eq(msg4.role, "assistant")
        end)

        it("should create multi-modal messages with text and images", function()
            local builder = prompt.new()

            -- Create a user message with text and image content
            builder:add_message(
                prompt.ROLE.USER,
                {
                    prompt.text("What's in this image?"),
                    prompt.image("https://example.com/test.jpg")
                }
            )

            local messages = builder:get_messages()
            test.eq(#messages, 1, "Expected 1 message")

            local msg1 = assert(messages[1])
            test.eq(#msg1.content, 2, "Expected 2 content parts")

            local c1 = assert(msg1.content[1])
            local c2 = assert(msg1.content[2])

            test.eq(c1.type, "text")
            test.eq(c1.text, "What's in this image?")

            test.eq(c2.type, "image")
            test.eq(c2.source.url, "https://example.com/test.jpg")
        end)

        it("should handle function calls and results", function()
            local builder = prompt.new()

            -- Add function call from assistant
            builder:add_function_call(
                "get_weather",
                '{"location":"London","units":"celsius"}',
                "call_123"
            )

            -- Add function result
            builder:add_function_result(
                "get_weather",
                '{"temp":20,"condition":"Sunny"}',
                "call_123"
            )

            local messages = builder:get_messages()
            test.eq(#messages, 2, "Expected 2 messages")

            -- Check function call
            local msg1 = assert(messages[1])
            test.eq(msg1.role, "function_call")
            test.not_nil(msg1.function_call, "Function call should exist")
            local fc = assert(msg1.function_call)
            test.eq(fc.name, "get_weather")
            test.eq(fc.arguments, '{"location":"London","units":"celsius"}')
            test.eq(fc.id, "call_123")

            -- Check function result
            local msg2 = assert(messages[2])
            test.eq(msg2.role, "function_result")
            test.eq(msg2.name, "get_weather")
            local part2 = assert(msg2.content[1])
            test.eq(part2.text, '{"temp":20,"condition":"Sunny"}')
            test.eq(msg2.function_call_id, "call_123")
        end)

        it("should process function results with images", function()
            local builder = prompt.new()

            builder:add_user("Generate a chart showing sales data", nil)

            -- Add function result with images
            local result_with_images = json.encode({
                result = "Chart generated successfully",
                data = { sales = 1000, month = "January" },
                _images = {
                    {
                        url = "https://example.com/chart.jpg"
                    },
                    {
                        url = "data:image/png;base64,iVBORw0KGgo..."
                    }
                }
            })

            builder:add_function_result("generate_chart", result_with_images, "call_456")

            local messages = builder:get_messages()
            test.eq(#messages, 3, "Expected 3 messages: user, function_result, user_with_images")

            -- Check that function result content is cleaned
            local function_result = assert(messages[2])
            test.eq(function_result.role, "function_result")
            test.eq(function_result.name, "generate_chart")

            -- Parse the cleaned content
            local fr_part = assert(function_result.content[1])
            local cleaned_data, err = json.decode(tostring(fr_part.text))
            test.is_nil(err, "Should parse cleaned JSON without error")
            test.is_nil(cleaned_data._images, "_images should be removed")
            test.contains(cleaned_data.result, "(see image results below)", "Should contain image placeholder")

            -- Check that images are in the new user message (message 3)
            local user_with_images = assert(messages[3])
            test.eq(user_with_images.role, "user")
            test.eq(#user_with_images.content, 2, "User message should have 2 images")

            local uc1 = assert(user_with_images.content[1])
            local uc2 = assert(user_with_images.content[2])
            test.eq(uc1.type, "image")
            test.eq(uc2.type, "image")

            -- Verify image details
            test.eq(uc1.source.url, "https://example.com/chart.jpg")
            test.eq(uc2.source.url, "data:image/png;base64,iVBORw0KGgo...")
        end)

        it("should handle function results with table content containing images", function()
            local builder = prompt.new()

            builder:add_user("Generate a chart", nil)

            -- Add function result with table content (not string)
            local result_table = {
                result = "Chart generated successfully",
                data = { sales = 1000, month = "January" },
                _images = {
                    {
                        url = "https://example.com/chart.jpg"
                    }
                }
            }

            builder:add_function_result("generate_chart", result_table, "call_456")

            local messages = builder:get_messages()
            test.eq(#messages, 3, "Expected 3 messages: user, function_result, user_with_images")

            -- Check that function result content is cleaned (table should be converted to string)
            local function_result = assert(messages[2])
            test.eq(function_result.role, "function_result")
            test.eq(function_result.name, "generate_chart")

            -- Parse the cleaned content
            local fr_part = assert(function_result.content[1])
            local cleaned_data, err = json.decode(tostring(fr_part.text))
            test.is_nil(err, "Should parse cleaned JSON without error")
            test.is_nil(cleaned_data._images, "_images should be removed from table")
            test.contains(cleaned_data.result, "(see image results below)", "Should contain image placeholder")

            -- Check that images are inserted after function result as new user message
            local image_message = assert(messages[3])
            test.eq(image_message.role, "user")
            test.eq(#image_message.content, 1, "Image message should have 1 image")

            local ic1 = assert(image_message.content[1])
            test.eq(ic1.type, "image")
            test.eq(ic1.source.url, "https://example.com/chart.jpg")
        end)

        it("should insert images after tool calling sequence, not at conversation end", function()
            local builder = prompt.new()

            -- Initial conversation
            builder:add_user("Hello", nil)
            builder:add_assistant("Hi there!", nil)

            -- Tool calling sequence
            builder:add_user("Generate a chart", nil)
            builder:add_function_call("generate_chart", '{"type":"sales"}', "call_1")

            local result_with_image = {
                result = "Chart created",
                _images = { { url = "https://example.com/chart.jpg" } }
            }
            builder:add_function_result("generate_chart", result_with_image, "call_1")

            -- Later conversation
            builder:add_assistant("Here's your chart!", nil)
            builder:add_user("Thanks, now generate a report", nil)

            local messages = builder:get_messages()

            -- Verify the structure with image insertions:
            -- 1: user ("Hello")
            -- 2: assistant ("Hi there!")
            -- 3: user ("Generate a chart")
            -- 4: func_call (generate_chart)
            -- 5: func_result (generate_chart result)
            -- 6: user (images from tool result) <- NEW
            -- 7: assistant ("Here's your chart!")
            -- 8: user ("Thanks, now generate a report")

            test.eq(#messages, 8, "Expected 8 messages")

            -- Verify order: user, assistant, user, function_call, function_result, [NEW USER WITH IMAGES], assistant, user
            local m1 = assert(messages[1])
            local m2 = assert(messages[2])
            local m3 = assert(messages[3])
            local m4 = assert(messages[4])
            local m5 = assert(messages[5])
            local m6 = assert(messages[6])
            local m7 = assert(messages[7])
            local m8 = assert(messages[8])

            test.eq(m1.role, "user")           -- "Hello"
            test.eq(m2.role, "assistant")      -- "Hi there!"
            test.eq(m3.role, "user")           -- "Generate a chart"
            test.eq(m4.role, "function_call")  -- generate_chart call
            test.eq(m5.role, "function_result") -- generate_chart result
            test.eq(m6.role, "user")           -- NEW: images from tool result
            test.eq(m7.role, "assistant")      -- "Here's your chart!"
            test.eq(m8.role, "user")           -- "Thanks, now generate a report"

            -- Verify the image is in the right place (message 6)
            local image_message = m6
            test.eq(#image_message.content, 1)
            local ic1 = assert(image_message.content[1])
            test.eq(ic1.type, "image")
            test.eq(ic1.source.url, "https://example.com/chart.jpg")
        end)

        it("should handle multiple function calls with images in correct sequence", function()
            local builder = prompt.new()

            builder:add_user("Process two tasks", nil)

            -- First function sequence
            builder:add_function_call("task1", '{"action":"analyze"}', "call_1")
            local result1 = {
                result = "Analysis complete",
                _images = { { url = "https://example.com/analysis.jpg" } }
            }
            builder:add_function_result("task1", result1, "call_1")

            -- Second function sequence
            builder:add_function_call("task2", '{"action":"summarize"}', "call_2")
            local result2 = {
                result = "Summary complete",
                _images = { { url = "https://example.com/summary.png" } }
            }
            builder:add_function_result("task2", result2, "call_2")

            builder:add_assistant("Both tasks completed!", nil)

            local messages = builder:get_messages()
            test.eq(#messages, 7, "Expected 7 messages")

            -- Verify sequence: user, func_call1, func_result1, func_call2, func_result2, [NEW USER WITH IMAGES], assistant
            local m1 = assert(messages[1])
            local m2 = assert(messages[2])
            local m3 = assert(messages[3])
            local m4 = assert(messages[4])
            local m5 = assert(messages[5])
            local m6 = assert(messages[6])
            local m7 = assert(messages[7])

            test.eq(m1.role, "user")            -- "Process two tasks"
            test.eq(m2.role, "function_call")   -- task1 call
            test.eq(m3.role, "function_result") -- task1 result
            test.eq(m4.role, "function_call")   -- task2 call
            test.eq(m5.role, "function_result") -- task2 result
            test.eq(m6.role, "user")            -- NEW: all images from both results
            test.eq(m7.role, "assistant")       -- "Both tasks completed!"

            -- Verify all images are collected in message 6
            local image_message = m6
            test.eq(#image_message.content, 2, "Should have both images")

            local ic1 = assert(image_message.content[1])
            local ic2 = assert(image_message.content[2])
            test.eq(ic1.type, "image")
            test.eq(ic1.source.url, "https://example.com/analysis.jpg")
            test.eq(ic2.type, "image")
            test.eq(ic2.source.url, "https://example.com/summary.png")
        end)

        it("should handle mixed table and string function results with images", function()
            local builder = prompt.new()

            builder:add_user("Mixed results test", nil)

            -- String result with images
            local string_result = json.encode({
                result = "String result",
                _images = { { url = "https://example.com/string.jpg" } }
            })
            builder:add_function_result("func1", string_result, "call_1")

            -- Table result with images
            local table_result = {
                result = "Table result",
                _images = { { url = "https://example.com/table.png" } }
            }
            builder:add_function_result("func2", table_result, "call_2")

            local messages = builder:get_messages()
            test.eq(#messages, 4, "Expected 4 messages")

            -- Both function results should be cleaned
            local func1_result = assert(messages[2])
            local f1_part = assert(func1_result.content[1])
            local cleaned1, err1 = json.decode(tostring(f1_part.text))
            test.is_nil(err1, "String result should parse")
            test.is_nil(cleaned1._images, "String result _images should be removed")

            local func2_result = assert(messages[3])
            local f2_part = assert(func2_result.content[1])
            local cleaned2, err2 = json.decode(tostring(f2_part.text))
            test.is_nil(err2, "Table result should parse")
            test.is_nil(cleaned2._images, "Table result _images should be removed")

            -- Images should be collected in final user message
            local image_message = assert(messages[4])
            test.eq(image_message.role, "user")
            test.eq(#image_message.content, 2, "Should have both images")

            local ic1 = assert(image_message.content[1])
            local ic2 = assert(image_message.content[2])
            test.eq(ic1.source.url, "https://example.com/string.jpg")
            test.eq(ic2.source.url, "https://example.com/table.png")
        end)

        it("should handle function results without images normally", function()
            local builder = prompt.new()

            builder:add_user("Get weather info", nil)
            builder:add_function_result("get_weather", '{"temp":25,"sunny":true}', "call_789")

            local messages = builder:get_messages()
            test.eq(#messages, 2, "Expected 2 messages")

            -- User message should be unchanged
            local user_message = assert(messages[1])
            test.eq(#user_message.content, 1, "User message should only have text")
            local uc1 = assert(user_message.content[1])
            test.eq(uc1.text, "Get weather info")

            -- Function result should be unchanged
            local function_result = assert(messages[2])
            local fr1 = assert(function_result.content[1])
            test.eq(fr1.text, '{"temp":25,"sunny":true}')
        end)

        it("should handle invalid JSON in function results gracefully", function()
            local builder = prompt.new()

            builder:add_user("Test invalid JSON", nil)
            builder:add_function_result("test", 'invalid json with "_images" text', "call_bad")

            local messages = builder:get_messages()
            test.eq(#messages, 2, "Expected 2 messages")

            -- Should not crash and should preserve original content
            local function_result = assert(messages[2])
            local fr1 = assert(function_result.content[1])
            test.eq(fr1.text, 'invalid json with "_images" text')

            -- User message should be unchanged
            local user_message = assert(messages[1])
            test.eq(#user_message.content, 1, "User message should only have text")
        end)

        it("should handle empty or malformed _images arrays", function()
            local builder = prompt.new()

            builder:add_user("Test malformed images", nil)

            -- Empty _images array
            local result1 = { result = "No images", _images = {} }
            builder:add_function_result("func1", result1, "call_1")

            -- Malformed _images (not array)
            local result2 = { result = "Bad images", _images = "not an array" }
            builder:add_function_result("func2", result2, "call_2")

            -- _images with invalid entries
            local result3 = {
                result = "Invalid images",
                _images = {
                    { url = "https://valid.jpg" },  -- valid
                    { no_url = "invalid" },         -- invalid - no url
                    "string instead of object"      -- invalid - not object
                }
            }
            builder:add_function_result("func3", result3, "call_3")

            local messages = builder:get_messages()

            -- Should only create image message for result3 with 1 valid image
            test.eq(#messages, 5, "Expected 5 messages: user + 3 func_results + 1 image_message")

            local image_message = assert(messages[5])
            test.eq(image_message.role, "user")
            test.eq(#image_message.content, 1, "Should have 1 valid image")
            local ic1 = assert(image_message.content[1])
            test.eq(ic1.source.url, "https://valid.jpg")
        end)

        it("should handle multiple clusters of tool calls with images", function()
            local builder = prompt.new()

            builder:add_user("Do multiple task clusters", nil)

            -- First cluster: single tool with image
            builder:add_function_call("task1", '{"action":"analyze"}', "call_1")
            local result1 = {
                result = "Analysis done",
                _images = { { url = "https://example.com/analysis.jpg" } }
            }
            builder:add_function_result("task1", result1, "call_1")
            -- Assistant response breaks the cluster
            builder:add_assistant("Task 1 completed", nil)

            -- Second cluster: two tools, both with images
            builder:add_user("Continue with next tasks", nil)
            builder:add_function_call("task2", '{"action":"process"}', "call_2")
            local result2 = {
                result = "Processing done",
                _images = { { url = "https://example.com/process.jpg" } }
            }
            builder:add_function_result("task2", result2, "call_2")

            builder:add_function_call("task3", '{"action":"render"}', "call_3")
            local result3 = {
                result = "Rendering done",
                _images = { { url = "https://example.com/render.png" } }
            }
            builder:add_function_result("task3", result3, "call_3")

            -- Third cluster: three tools, only two have images
            builder:add_assistant("Moving to final cluster", nil)
            builder:add_user("Final batch of tasks", nil)
            builder:add_function_call("task4", '{"action":"validate"}', "call_4")
            local result4 = {
                result = "Validation done",
                _images = { { url = "https://example.com/validate.gif" } }
            }
            builder:add_function_result("task4", result4, "call_4")

            builder:add_function_call("task5", '{"action":"optimize"}', "call_5")
            local result5 = { result = "Optimization done" } -- No images
            builder:add_function_result("task5", result5, "call_5")

            builder:add_function_call("task6", '{"action":"finalize"}', "call_6")
            local result6 = {
                result = "Finalization done",
                _images = { { url = "https://example.com/final.webp" } }
            }
            builder:add_function_result("task6", result6, "call_6")

            builder:add_assistant("All tasks completed!", nil)

            local messages = builder:get_messages()

            -- Verify the structure with image insertions:
            -- 1: user ("Do multiple task clusters")
            -- 2: func_call (task1)
            -- 3: func_result (task1)
            -- 4: user (images from task1) <- NEW
            -- 5: assistant ("Task 1 completed")
            -- 6: user ("Continue with next tasks")
            -- 7: func_call (task2)
            -- 8: func_result (task2)
            -- 9: func_call (task3)
            -- 10: func_result (task3)
            -- 11: user (images from task2 + task3) <- NEW
            -- 12: assistant ("Moving to final cluster")
            -- 13: user ("Final batch of tasks")
            -- 14: func_call (task4)
            -- 15: func_result (task4)
            -- 16: func_call (task5)
            -- 17: func_result (task5)
            -- 18: func_call (task6)
            -- 19: func_result (task6)
            -- 20: user (images from task4 + task6, no task5) <- NEW
            -- 21: assistant ("All tasks completed!")

            test.eq(#messages, 21, "Expected 21 messages with image insertions")

            -- Check first cluster image insertion (after task1)
            local cluster1_images = assert(messages[4])
            test.eq(cluster1_images.role, "user")
            test.eq(#cluster1_images.content, 1, "Cluster 1 should have 1 image")
            local c1i1 = assert(cluster1_images.content[1])
            test.eq(c1i1.source.url, "https://example.com/analysis.jpg")

            -- Check second cluster image insertion (after task2 + task3)
            local cluster2_images = assert(messages[11])
            test.eq(cluster2_images.role, "user")
            test.eq(#cluster2_images.content, 2, "Cluster 2 should have 2 images")
            local c2i1 = assert(cluster2_images.content[1])
            local c2i2 = assert(cluster2_images.content[2])
            test.eq(c2i1.source.url, "https://example.com/process.jpg")
            test.eq(c2i2.source.url, "https://example.com/render.png")

            -- Check third cluster image insertion (after task4 + task5 + task6, but only task4 and task6 have images)
            local cluster3_images = assert(messages[20])
            test.eq(cluster3_images.role, "user")
            test.eq(#cluster3_images.content, 2, "Cluster 3 should have 2 images (task4 + task6)")
            local c3i1 = assert(cluster3_images.content[1])
            local c3i2 = assert(cluster3_images.content[2])
            test.eq(c3i1.source.url, "https://example.com/validate.gif")
            test.eq(c3i2.source.url, "https://example.com/final.webp")
        end)

        it("should add cache markers", function()
            local builder = prompt.new()

            builder:add_system("You are a helpful assistant.", nil)
            builder:add_cache_marker("system_cache")
            builder:add_user("Hello!", nil)

            local messages = builder:get_messages()
            test.eq(#messages, 3, "Expected 3 messages")

            local msg2 = assert(messages[2])
            test.eq(msg2.role, "cache_marker")
            test.eq(msg2.marker_id, "system_cache")
        end)

        it("should clone builders with all message types", function()
            local builder = prompt.new()

            -- Add various message types
            builder:add_system("You are a helpful assistant.", nil)
            builder:add_cache_marker("system_cache")
            builder:add_user("Look at this code", nil)
            builder:add_developer("User is asking about code. Provide code examples.", nil)

            -- Clone the builder
            local cloned: any = builder:clone()
            local original_messages = builder:get_messages()
            local cloned_messages = cloned:get_messages()

            -- Check basic structure
            test.eq(#cloned_messages, #original_messages)

            -- Check that modifying the clone doesn't affect the original
            cloned:add_user("This is a new message", nil)
            test.eq(#cloned:get_messages(), #original_messages + 1)
            test.eq(#builder:get_messages(), #original_messages)
        end)

        it("should initialize with existing messages", function()
            local existing_messages = {
                {
                    role = "system",
                    content = {
                        { type = "text", text = "You are a helpful assistant." }
                    }
                },
                {
                    role = "user",
                    content = {
                        { type = "text", text = "Hello!" }
                    }
                }
            }

            local builder = prompt.new(existing_messages)
            local messages = builder:get_messages()

            test.eq(#messages, 2)

            local msg1 = assert(messages[1])
            local msg2 = assert(messages[2])
            test.eq(msg1.role, "system")
            test.eq(msg2.role, "user")

            -- Should be able to add more messages
            builder:add_assistant("Hi there!", nil)
            test.eq(#builder:get_messages(), 3)
        end)

        it("should support developer messages with multi-modal content", function()
            local builder = prompt.new()

            builder:add_message(
                prompt.ROLE.DEVELOPER,
                {
                    prompt.text("Here's a screenshot of the error:"),
                    prompt.image("https://example.com/error.jpg")
                }
            )

            local messages = builder:get_messages()
            test.eq(#messages, 1, "Expected 1 message")

            local msg1 = assert(messages[1])
            test.eq(msg1.role, "developer")
            test.eq(#msg1.content, 2, "Expected 2 content parts")

            local c1 = assert(msg1.content[1])
            local c2 = assert(msg1.content[2])
            test.eq(c1.type, "text")
            test.eq(c2.type, "image")
        end)

        it("should expose DOCUMENT in CONTENT_TYPE constants", function()
            test.eq(prompt.CONTENT_TYPE.DOCUMENT, "document")
        end)

        it("should create a document content part from base64 data", function()
            local part = prompt.document_base64("application/pdf", "JVBERi0xLjQ...")

            test.eq(part.type, "document")
            test.not_nil(part.source)
            local src = assert(part.source)
            test.eq(src.type, "base64")
            test.eq(src.mime_type, "application/pdf")
            test.eq(src.data, "JVBERi0xLjQ...")
        end)

        it("should include document parts in user messages", function()
            local builder = prompt.new()

            builder:add_message(prompt.ROLE.USER, {
                prompt.document_base64("application/pdf", "JVBERi0xLjQ..."),
                prompt.text("Extract the invoice data from this PDF."),
            })

            local messages = builder:get_messages()
            test.eq(#messages, 1)

            local msg = assert(messages[1])
            test.eq(#msg.content, 2)

            local doc_part = assert(msg.content[1])
            test.eq(doc_part.type, "document")
            test.eq(doc_part.source.mime_type, "application/pdf")
            test.eq(doc_part.source.data, "JVBERi0xLjQ...")

            local text_part = assert(msg.content[2])
            test.eq(text_part.type, "text")
            test.eq(text_part.text, "Extract the invoice data from this PDF.")
        end)
    end)
end

return require("test").run_cases(define_tests)
