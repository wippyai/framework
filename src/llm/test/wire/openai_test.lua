local test = require("test")
local json = require("json")
local wire = require("wire")
local openai_client = require("openai_client")
local generate_handler = require("generate_handler")
local embed_handler = require("embed_handler")

-- Shapes: Response, ResponseStreamEvent, CreateEmbeddingResponse and ErrorResponse in
-- https://github.com/openai/openai-openapi
local MODEL = "gpt-4o-mini"

local function connect(url: string)
    openai_client._ctx = { all = function() return { api_key = "wire-dummy-key", base_url = url .. "/v1" } end }
    openai_client._env = { get = function() return nil end }
end

local function request(extra: {[string]: any}?)
    local args: {[string]: any} = { model = MODEL,
        messages = { { role = "user", content = { { type = "text", text = "Weather in Paris?" } } } },
        tools = { { name = "get_weather", description = "Current weather",
            schema = { type = "object", properties = { city = { type = "string" } } } } } }
    for key, value in pairs(extra or {}) do args[key] = value end
    return args
end

local function call_item(status: string, arguments: string)
    return { type = "function_call", id = "fc_01", call_id = "call_01", name = "get_weather",
        arguments = arguments, status = status }
end

local USAGE = { input_tokens = 30, input_tokens_details = { cached_tokens = 10 }, output_tokens = 12,
    output_tokens_details = { reasoning_tokens = 4 }, total_tokens = 42 }

local function events()
    local function event(name, data)
        data.type = name
        return { event = name, data = data }
    end
    return {
        event("response.created", { response = { id = "resp_01", status = "in_progress" } }),
        event("response.reasoning_summary_text.delta", { item_id = "rs_01", delta = "Look it up." }),
        event("response.output_text.delta", { item_id = "msg_01", delta = "Checking — 東京." }),
        event("response.output_item.added", { output_index = 1, item = call_item("in_progress", "") }),
        event("response.function_call_arguments.delta", { item_id = "fc_01", delta = "{\"city\":" }),
        event("response.function_call_arguments.delta", { item_id = "fc_01", delta = "\"Paris\"}" }),
        event("response.function_call_arguments.done", { item_id = "fc_01", arguments = "{\"city\":\"Paris\"}" }),
        event("response.output_item.done", { output_index = 1, item = call_item("completed", "{\"city\":\"Paris\"}") }),
        event("response.completed", { response = { id = "resp_01", status = "completed", output = {}, usage = USAGE } }),
    }
end

local function define_tests()
    describe("OpenAI wire", function()
        it("maps a response with reasoning, text and a function call", function()
            local vendor = wire.serve(wire.json_reply({ id = "resp_01", object = "response", status = "completed",
                output = {
                    { type = "reasoning", id = "rs_01", summary = { { type = "summary_text", text = "Look it up." } } },
                    { type = "message", id = "msg_01", role = "assistant", status = "completed",
                        content = { { type = "output_text", text = "Checking.", annotations = {} } } },
                    call_item("completed", "{\"city\":\"Paris\"}"),
                }, usage = USAGE }, 200, { ["x-request-id"] = "req_wire_04" }))
            connect(vendor.url)
            local args = request({ options = { max_tokens = 100 } })
            table.insert(args.messages, 1, { role = "system", content = "Be brief." })

            local response, err = generate_handler.handler(args)

            test.is_nil(err)
            local sent = vendor.requests()[1]
            test.eq(sent.path, "/v1/responses")
            local body = json.decode(sent.body)
            test.eq(body.instructions, "Be brief.")
            test.eq(body.input[1].role, "user")
            test.eq(body.input[1].content[1].type, "input_text")
            test.eq(body.max_output_tokens, 100)
            test.eq(body.tools[1].type, "function")
            test.eq(body.tools[1].name, "get_weather")
            test.eq(body.tool_choice, "auto")

            test.eq(response.result.content, "Checking.")
            test.eq(response.result.tool_calls[1].id, "call_01")
            test.eq(response.result.tool_calls[1].arguments.city, "Paris")
            test.eq(response.finish_reason, "tool_call")
            test.eq(response.tokens.prompt_tokens, 20)
            test.eq(response.tokens.cache_read_tokens, 10)
            test.eq(response.tokens.thinking_tokens, 4)
            test.eq(response.metadata.thinking, "Look it up.")
            test.eq(response.metadata.request_id, "req_wire_04")
        end)

        for _, shape in ipairs({
            { name = "without a [DONE] marker", tail = "", newline = "\n" },
            { name = "with a [DONE] marker", tail = "data: [DONE]\n\n", newline = "\n" },
            { name = "with CRLF line endings", tail = "", newline = "\r\n" },
        }) do
            it("streams events " .. shape.name, function()
                local stream = wire.sse(events(), shape.newline) .. shape.tail
                local vendor = wire.serve(wire.stream_reply(wire.cut(stream, 9)))
                connect(vendor.url)
                local inbox = wire.inbox("wire_openai")

                local response, err = generate_handler.handler(request({
                    stream = { reply_to = process.pid(), topic = "wire_openai" } }))
                local chunks = inbox()

                test.is_nil(err)
                test.eq(json.decode(vendor.requests()[1].body).stream, true)
                test.eq(response.result.content, "Checking — 東京.")
                test.eq(#response.result.tool_calls, 1)
                test.eq(response.result.tool_calls[1].arguments.city, "Paris")
                test.eq(response.finish_reason, "tool_call")
                test.eq(response.tokens.completion_tokens, 12)
                test.eq(response.metadata.response_id, "resp_01")

                local content, thinking, calls = "", "", 0
                for _, chunk in ipairs(chunks) do
                    if chunk.type == "chunk" then content = content .. chunk.content end
                    if chunk.type == "thinking" then thinking = thinking .. chunk.content end
                    if chunk.type == "tool_call" then calls = calls + 1 end
                end
                test.eq(content, "Checking — 東京.")
                test.eq(thinking, "Look it up.")
                test.eq(calls, 1)
            end)
        end

        it("fails a stream that ends in response.failed", function()
            local stream = wire.sse({
                { event = "response.output_text.delta", data = { type = "response.output_text.delta", delta = "A partial answer." } },
                { event = "response.failed", data = { type = "response.failed", response = { id = "resp_01", status = "failed",
                    error = { code = "server_error", message = "The model failed to generate a response" } } } },
            })
            local vendor = wire.serve(wire.stream_reply(wire.cut(stream, 16)))
            connect(vendor.url)

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_openai_failed" } }))

            test.is_nil(response)
            test.eq(err:kind(), errors.UNAVAILABLE)
            test.contains(err:message(), "The model failed to generate a response")
            test.eq(err:details().stream_started, true)
        end)

        it("fails a stream that ends before a terminal event", function()
            local stream = wire.sse({
                { event = "response.created", data = { type = "response.created", response = { id = "resp_01", status = "in_progress" } } },
                { event = "response.output_text.delta", data = { type = "response.output_text.delta", delta = "A partial answer." } },
            })
            local vendor = wire.serve(wire.stream_reply(wire.cut(stream, 16)))
            connect(vendor.url)
            local inbox = wire.inbox("wire_openai_cut")

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_openai_cut" } }))
            local chunks = inbox()

            test.is_nil(response)
            test.contains(err:message(), "before a terminal event")
            test.eq(err:details().stream_started, true)
            test.eq(chunks[#chunks].type, "error")
            test.contains(chunks[#chunks].error.message, "before a terminal event")
        end)

        it("maps an exhausted quota to a payment failure", function()
            local vendor = wire.serve(wire.json_reply({ error = { message = "You exceeded your current quota",
                type = "insufficient_quota", param = json.null, code = "insufficient_quota" } }, 429))
            connect(vendor.url)

            local response, err = generate_handler.handler(request())

            test.is_nil(response)
            test.eq(err:message(), "You exceeded your current quota")
            test.eq(err:details().error_type, "payment_required")
            test.eq(err:retryable(), false)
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
            local body = json.decode(sent.body)
            test.eq(body.input[2], "second")
            test.eq(body.dimensions, 2)
            test.eq(body.encoding_format, "float")
            local vectors = (response :: any).result.embeddings
            test.eq(vectors[1][2], -0.5)
            test.eq(vectors[2][1], 0.125)
            test.eq(response.tokens.prompt_tokens, 4)
        end)

        it("reports a refused embeddings request", function()
            local vendor = wire.serve(wire.json_reply({ error = { message = "Invalid model", type = "invalid_request_error",
                param = "model", code = "model_not_found" } }, 404))
            connect(vendor.url)

            local response, err = embed_handler.handler({ model = "nope", input = "text" })

            test.is_nil(response)
            test.eq(err:message(), "Invalid model")
            test.eq(err:kind(), errors.NOT_FOUND)
        end)
    end)
end

return test.run_cases(define_tests)
