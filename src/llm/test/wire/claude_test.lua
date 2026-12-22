local test = require("test")
local json = require("json")
local wire = require("wire")
local claude_client = require("claude_client")
local generate_handler = require("generate_handler")

-- Request and response: https://platform.claude.com/docs/en/api/messages
-- Events: https://platform.claude.com/docs/en/build-with-claude/streaming
-- Errors: https://platform.claude.com/docs/en/api/errors
-- Text editor: https://platform.claude.com/docs/en/agents-and-tools/tool-use/text-editor-tool
local MODEL = "claude-sonnet-4-5"
local EDITOR = "str_replace_based_edit_tool"

local function tools()
    return {
        { type = "text_editor_20250728", name = EDITOR, id = "app.tools:editor", parameters = { max_characters = 10000 } },
        { name = "get_weather", description = "Current weather", id = "app.tools:weather",
            schema = { type = "object", properties = { city = { type = "string" } }, required = { "city" } } },
    }
end

local function message(content, stop_reason)
    return { id = "msg_01", type = "message", role = "assistant", model = MODEL, content = content,
        stop_reason = stop_reason, usage = { input_tokens = 25, output_tokens = 40,
            cache_creation_input_tokens = 3, cache_read_input_tokens = 5 } }
end

local function connect(url: string)
    claude_client._ctx = { all = function() return { api_key = "wire-dummy-key", base_url = url } end }
    claude_client._env = { get = function() return nil end }
end

local function request(extra: {[string]: any}?)
    local args: {[string]: any} = { model = MODEL,
        messages = { { role = "user", content = { { type = "text", text = "Show the readme" } } } } }
    for key, value in pairs(extra or {}) do args[key] = value end
    return args
end

local function define_tests()
    describe("Claude wire", function()
        it("sends the text editor entry and maps its tool_use reply to a tool call", function()
            local vendor = wire.serve(wire.json_reply(message({
                { type = "text", text = "I will open it." },
                { type = "tool_use", id = "toolu_01", name = EDITOR, input = { command = "view", path = "README.md" } },
            }, "tool_use"), 200, { ["request-id"] = "req_wire_02" }))
            connect(vendor.url)

            local response, err = generate_handler.handler(request({
                tools = tools(),
                options = { max_tokens = 512, temperature = 0 },
                messages = {
                    { role = "system", content = "You edit files." },
                    { role = "user", content = { { type = "text", text = "Show the readme" } } },
                },
            }))

            test.is_nil(err)
            local body = json.decode(vendor.requests()[1].body)
            test.eq(body.model, MODEL)
            test.eq(body.max_tokens, 512)
            test.eq(body.system[1].text, "You edit files.")
            test.eq(#body.messages, 1)
            test.eq(body.messages[1].content[1].text, "Show the readme")
            test.eq(#body.tools, 2)
            test.eq(body.tools[1].type, "text_editor_20250728")
            test.eq(body.tools[1].name, EDITOR)
            test.eq(body.tools[1].max_characters, 10000)
            test.is_nil(body.tools[1].input_schema)
            test.eq(body.tools[2].input_schema.required[1], "city")
            test.eq(body.tool_choice.type, "auto")

            test.eq(response.result.content, "I will open it.")
            test.eq(#response.result.tool_calls, 1)
            local call = response.result.tool_calls[1]
            test.eq(call.id, "toolu_01")
            test.eq(call.name, EDITOR)
            test.eq(call.registry_id, "app.tools:editor")
            test.eq(call.arguments.command, "view")
            test.eq(call.arguments.path, "README.md")
            test.eq(response.finish_reason, "tool_call")
            test.eq(response.tokens.prompt_tokens, 25)
            test.eq(response.tokens.completion_tokens, 40)
            test.eq(response.tokens.cache_write_tokens, 3)
            test.eq(response.tokens.cache_read_tokens, 5)
            test.eq(response.metadata.request_id, "req_wire_02")
        end)

        it("sends a tool exchange as tool_use and tool_result blocks", function()
            local vendor = wire.serve(wire.json_reply(message({ { type = "text", text = "Done." } }, "end_turn")))
            connect(vendor.url)

            local _, err = generate_handler.handler(request({
                tools = tools(),
                messages = {
                    { role = "user", content = { { type = "text", text = "Show the readme" } } },
                    { role = "function_call", function_call = { id = "toolu_01", name = EDITOR,
                        arguments = { command = "view", path = "README.md" } } },
                    { role = "function_result", function_call_id = "toolu_01", content = "# Title" },
                },
            }))

            test.is_nil(err)
            local messages = json.decode(vendor.requests()[1].body).messages
            test.eq(#messages, 3)
            test.eq(messages[2].role, "assistant")
            test.eq(messages[2].content[1].type, "tool_use")
            test.eq(messages[2].content[1].id, "toolu_01")
            test.eq(messages[2].content[1].input.path, "README.md")
            test.eq(messages[3].role, "user")
            test.eq(messages[3].content[1].type, "tool_result")
            test.eq(messages[3].content[1].tool_use_id, "toolu_01")
        end)

        it("streams thinking, text and a tool call whose input arrives in fragments", function()
            local function delta(index, body)
                return { event = "content_block_delta", data = { type = "content_block_delta", index = index, delta = body } }
            end
            local function start(index, block)
                return { event = "content_block_start", data = { type = "content_block_start", index = index, content_block = block } }
            end
            local function stop(index)
                return { event = "content_block_stop", data = { type = "content_block_stop", index = index } }
            end
            local stream = wire.sse({
                { event = "message_start", data = { type = "message_start", message = { id = "msg_01", type = "message",
                    role = "assistant", model = MODEL, content = {}, usage = { input_tokens = 25, output_tokens = 1 } } } },
                start(0, { type = "thinking", thinking = "", signature = "" }),
                delta(0, { type = "thinking_delta", thinking = "Open the file." }),
                delta(0, { type = "signature_delta", signature = "sig-wire" }),
                stop(0),
                start(1, { type = "text", text = "" }),
                delta(1, { type = "text_delta", text = "Opening — 東京." }),
                stop(1),
                { event = "ping", data = { type = "ping" } },
                start(2, { type = "tool_use", id = "toolu_02", name = EDITOR, input = {} }),
                delta(2, { type = "input_json_delta", partial_json = "" }),
                delta(2, { type = "input_json_delta", partial_json = "{\"command\": \"vi" }),
                delta(2, { type = "input_json_delta", partial_json = "ew\", \"path\": \"README.md\"}" }),
                stop(2),
                { event = "message_delta", data = { type = "message_delta", delta = { stop_reason = "tool_use" },
                    usage = { output_tokens = 40 } } },
                { event = "message_stop", data = { type = "message_stop" } },
            })
            local vendor = wire.serve(wire.stream_reply(wire.cut(stream, 11)))
            connect(vendor.url)
            local inbox = wire.inbox("wire_claude")

            local response, err = generate_handler.handler(request({
                tools = tools(),
                stream = { reply_to = process.pid(), topic = "wire_claude" },
            }))
            local chunks = inbox()

            test.is_nil(err)
            test.eq(json.decode(vendor.requests()[1].body).stream, true)
            test.eq(response.result.content, "Opening — 東京.")
            test.eq(response.result.tool_calls[1].arguments.path, "README.md")
            test.eq(response.result.tool_calls[1].registry_id, "app.tools:editor")
            test.eq(response.finish_reason, "tool_call")
            test.eq(response.tokens.prompt_tokens, 25)
            test.eq(response.tokens.completion_tokens, 40)
            test.eq(response.metadata.thinking_blocks[1].thinking, "Open the file.")
            test.eq(response.metadata.thinking_blocks[1].signature, "sig-wire")

            local content, thinking, calls = "", "", {}
            for _, chunk in ipairs(chunks) do
                if chunk.type == "chunk" then content = content .. chunk.content end
                if chunk.type == "thinking" then thinking = thinking .. chunk.content end
                if chunk.type == "tool_call" then calls[#calls + 1] = chunk end
            end
            test.eq(content, "Opening — 東京.")
            test.eq(thinking, "Open the file.")
            test.eq(#calls, 1)
            test.eq(calls[1].id, "toolu_02")
            test.eq(json.decode(calls[1].arguments).command, "view")
        end)

        it("fails a stream that carries an error event after output", function()
            local stream = wire.sse({
                { event = "content_block_start", data = { type = "content_block_start", index = 0,
                    content_block = { type = "text", text = "" } } },
                { event = "content_block_delta", data = { type = "content_block_delta", index = 0,
                    delta = { type = "text_delta", text = "A partial answer." } } },
                { event = "error", data = { type = "error", error = { type = "overloaded_error", message = "Overloaded" } } },
            })
            local vendor = wire.serve(wire.stream_reply(wire.cut(stream, 13)))
            connect(vendor.url)
            local inbox = wire.inbox("wire_claude_error")

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_claude_error" },
            }))
            local chunks = inbox()

            test.is_nil(response)
            test.eq(err:kind(), errors.UNAVAILABLE)
            test.eq(err:retryable(), true)
            test.contains(err:message(), "Overloaded")
            test.eq(err:details().stream_started, true)
            test.eq(chunks[#chunks].type, "error")
            test.eq(chunks[#chunks].error.message, "Overloaded")
        end)

        it("fails a stream that ends before message_stop", function()
            local stream = wire.sse({
                { event = "message_start", data = { type = "message_start", message = { id = "msg_01", type = "message",
                    role = "assistant", model = MODEL, content = {}, usage = { input_tokens = 10, output_tokens = 1 } } } },
                { event = "content_block_start", data = { type = "content_block_start", index = 0,
                    content_block = { type = "text", text = "" } } },
                { event = "content_block_delta", data = { type = "content_block_delta", index = 0,
                    delta = { type = "text_delta", text = "A partial answer." } } },
            })
            local vendor = wire.serve(wire.stream_reply(wire.cut(stream, 13)))
            connect(vendor.url)
            local inbox = wire.inbox("wire_claude_cut")

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_claude_cut" },
            }))
            local chunks = inbox()

            test.is_nil(response)
            test.contains(err:message(), "before message_stop")
            test.eq(err:details().stream_started, true)
            test.eq(chunks[#chunks].type, "error")
            test.contains(chunks[#chunks].error.message, "before message_stop")
        end)

        local REFUSALS = {
            { status = 400, type = "invalid_request_error", message = "max_tokens: Field required", kind = errors.INVALID, retryable = false },
            { status = 401, type = "authentication_error", message = "invalid x-api-key", kind = errors.PERMISSION_DENIED, retryable = false },
            { status = 413, type = "request_too_large", message = "Request exceeds the maximum size", kind = errors.INVALID, retryable = false },
            { status = 429, type = "rate_limit_error", message = "Rate limited", kind = errors.RATE_LIMITED, retryable = true },
            { status = 529, type = "overloaded_error", message = "Overloaded", kind = errors.UNAVAILABLE, retryable = true },
        }

        for _, refusal in ipairs(REFUSALS) do
            for _, streaming in ipairs({ false, true }) do
                it("maps a " .. refusal.status .. " reply" .. (streaming and " to a streaming request" or ""), function()
                    local vendor = wire.serve(wire.json_reply({ type = "error",
                        error = { type = refusal.type, message = refusal.message }, request_id = "req_wire_03" },
                        refusal.status, { ["request-id"] = "req_wire_03" }))
                    connect(vendor.url)

                    local response, err = generate_handler.handler(request(streaming
                        and { stream = { reply_to = process.pid(), topic = "wire_claude_refused" } } or nil))

                    test.is_nil(response)
                    test.eq(err:kind(), refusal.kind)
                    test.eq(err:retryable(), refusal.retryable)
                    test.eq(err:message(), refusal.message)
                    test.eq(err:details().status_code, refusal.status)
                    test.eq(err:details().request_id, "req_wire_03")
                end)
            end
        end
    end)
end

return test.run_cases(define_tests)
