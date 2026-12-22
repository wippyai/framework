local test = require("test")
local json = require("json")
local wire = require("wire")
local compat_client = require("compat_client")
local generate_handler = require("generate_handler")
local embed_handler = require("embed_handler")

-- Shapes: CreateChatCompletionResponse, CreateChatCompletionStreamResponse,
-- CreateEmbeddingResponse and ErrorResponse in https://github.com/openai/openai-openapi
-- Line endings: https://html.spec.whatwg.org/multipage/server-sent-events.html allows CRLF,
-- which servers built on https://github.com/sysid/sse-starlette send.
-- Upstream errors: https://openrouter.ai/docs/api-reference/errors
local MODEL = "gpt-4o-mini"

local function connect(url: string)
    compat_client._ctx = { all = function() return { api_key = "wire-dummy-key", base_url = url .. "/v1" } end }
    compat_client._env = { get = function() return nil end }
end

local function request(extra: {[string]: any}?)
    local args: {[string]: any} = { model = MODEL,
        messages = { { role = "user", content = { { type = "text", text = "Weather in Paris?" } } } },
        tools = { { name = "get_weather", description = "Current weather",
            schema = { type = "object", properties = { city = { type = "string" } } } } } }
    for key, value in pairs(extra or {}) do args[key] = value end
    return args
end

local USAGE = { prompt_tokens = 30, completion_tokens = 12, total_tokens = 42,
    prompt_tokens_details = { cached_tokens = 10 } }

local function chunk(choices, usage)
    return { data = { id = "chatcmpl-01", object = "chat.completion.chunk", created = 1700000000, model = MODEL,
        choices = choices, usage = usage } }
end

local function events(done: boolean)
    local function delta(body, finish_reason)
        return chunk({ { index = 0, delta = body, finish_reason = finish_reason } })
    end
    local list = {
        delta({ role = "assistant", content = "" }),
        delta({ content = "Checking — 東京." }),
        delta({ tool_calls = { { index = 0, id = "call_01", type = "function",
            ["function"] = { name = "get_weather", arguments = "" } } } }),
        delta({ tool_calls = { { index = 0, ["function"] = { arguments = "{\"city\":" } } } }),
        delta({ tool_calls = { { index = 0, ["function"] = { arguments = "\"Paris\"}" } } } }),
        delta({}, "tool_calls"),
        chunk({}, USAGE),
    }
    if done then list[#list + 1] = { data = "[DONE]" } end
    return list
end

local function define_tests()
    describe("OpenAI-compatible wire", function()
        it("maps a completion with a tool call", function()
            local vendor = wire.serve(wire.json_reply({ id = "chatcmpl-01", object = "chat.completion",
                created = 1700000000, model = MODEL,
                choices = { { index = 0, finish_reason = "tool_calls", message = { role = "assistant",
                    content = json.null, tool_calls = { { id = "call_01", type = "function",
                        ["function"] = { name = "get_weather", arguments = "{\"city\":\"Paris\"}" } } } } } },
                usage = USAGE }))
            connect(vendor.url)

            local response, err = generate_handler.handler(request({ options = { max_tokens = 100 } }))

            test.is_nil(err)
            local sent = vendor.requests()[1]
            test.eq(sent.path, "/v1/chat/completions")
            local body = json.decode(sent.body)
            test.eq(body.messages[1].role, "user")
            test.eq(body.tools[1]["function"].name, "get_weather")
            test.eq(body.tool_choice, "auto")
            test.eq(response.result.content, "")
            test.eq(response.result.tool_calls[1].id, "call_01")
            test.eq(response.result.tool_calls[1].arguments.city, "Paris")
            test.eq(response.finish_reason, "tool_call")
            test.eq(response.tokens.prompt_tokens, 20)
            test.eq(response.tokens.cache_read_tokens, 10)
        end)

        for _, shape in ipairs({
            { name = "with a [DONE] marker", done = true, newline = "\n" },
            { name = "without a [DONE] marker", done = false, newline = "\n" },
            { name = "with CRLF line endings", done = true, newline = "\r\n" },
        }) do
            it("streams chunks " .. shape.name, function()
                local stream = wire.sse(events(shape.done), shape.newline)
                local vendor = wire.serve(wire.stream_reply(wire.cut(stream, 9)))
                connect(vendor.url)
                local inbox = wire.inbox("wire_compat")

                local response, err = generate_handler.handler(request({
                    stream = { reply_to = process.pid(), topic = "wire_compat" } }))
                local chunks = inbox()

                test.is_nil(err)
                test.eq(response.result.content, "Checking — 東京.")
                test.eq(#response.result.tool_calls, 1)
                test.eq(response.result.tool_calls[1].arguments.city, "Paris")
                test.eq(response.finish_reason, "tool_call")
                test.eq(response.tokens.completion_tokens, 12)

                local content, calls = "", 0
                for _, part in ipairs(chunks) do
                    if part.type == "chunk" then content = content .. part.content end
                    if part.type == "tool_call" then calls = calls + 1 end
                end
                test.eq(content, "Checking — 東京.")
                test.eq(calls, 1)
            end)
        end

        it("fails a stream that carries an error after output", function()
            local stream = wire.sse({
                chunk({ { index = 0, delta = { content = "A partial answer." } } }),
                { data = { error = { message = "Upstream provider failed", type = "server_error", code = "502" } } },
            })
            local vendor = wire.serve(wire.stream_reply(wire.cut(stream, 16)))
            connect(vendor.url)

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_compat_failed" } }))

            test.is_nil(response)
            test.contains(err:message(), "Upstream provider failed")
            test.eq(err:details().stream_started, true)
        end)

        it("fails a stream that ends before a finish reason", function()
            local vendor = wire.serve(wire.stream_reply({
                wire.sse({ chunk({ { index = 0, delta = { content = "A partial" } } }) }) }))
            connect(vendor.url)

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_compat_cut" } }))

            test.is_nil(response)
            test.contains(err:message(), "before a finish reason")
        end)

        it("keeps the upstream provider's failure from a refusal", function()
            local vendor = wire.serve(wire.json_reply({ error = { message = "Provider returned error", code = 429,
                metadata = { raw = "{\"message\":\"slow down\"}", provider_name = "Upstream" } } }, 429))
            connect(vendor.url)

            local response, err = generate_handler.handler(request())

            test.is_nil(response)
            test.eq(err:kind(), errors.RATE_LIMITED)
            test.eq(err:details().upstream_provider, "Upstream")
            test.eq(err:details().nested_error, "{\"message\":\"slow down\"}")
        end)

        it("embeds a batch through /embeddings", function()
            local vendor = wire.serve(wire.json_reply({ object = "list", model = "text-embedding-3-small",
                data = { { object = "embedding", index = 0, embedding = { 0.25, -0.5 } },
                    { object = "embedding", index = 1, embedding = { 0.125, 1 } } },
                usage = { prompt_tokens = 4, total_tokens = 4 } }))
            connect(vendor.url)

            local response, err = embed_handler.handler({ model = "text-embedding-3-small",
                input = { "first", "second" }, options = { dimensions = 2 } })

            test.is_nil(err)
            local sent = vendor.requests()[1]
            test.eq(sent.path, "/v1/embeddings")
            test.eq(json.decode(sent.body).input[2], "second")
            local vectors = (response :: any).result.embeddings
            test.eq(vectors[2][2], 1)
            test.eq(response.tokens.total_tokens, 4)
        end)
    end)
end

return test.run_cases(define_tests)
