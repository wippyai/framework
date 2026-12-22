local test = require("test")
local json = require("json")
local wire = require("wire")
local claude_client = require("claude_client")
local openai_client = require("openai_client")
local compat_client = require("compat_client")
local google_config = require("google_config")
local generative_ai_client = require("generative_ai_client")

local KEY = "wire-dummy-key"
-- Multi-byte characters make some cuts fall inside one character.
local TEXT = { "Zürich ", "— 東京 ", "done" }
local ANSWER = table.concat(TEXT)

local function no_env() return nil end

local function configure(client, values: {[string]: any})
    client._ctx = { all = function() return values end, get = function(key) return values[key] end }
    client._env = { get = no_env }
end

-- Event shapes: https://platform.claude.com/docs/en/build-with-claude/streaming
local function claude_events()
    local events = {
        { event = "message_start", data = { type = "message_start", message = { id = "msg_01", type = "message",
            role = "assistant", content = {}, model = "claude-sonnet-4-5", usage = { input_tokens = 11, output_tokens = 1 } } } },
        { event = "content_block_start", data = { type = "content_block_start", index = 0,
            content_block = { type = "text", text = "" } } },
        { event = "ping", data = { type = "ping" } },
    }
    for _, text in ipairs(TEXT) do
        events[#events + 1] = { event = "content_block_delta", data = { type = "content_block_delta", index = 0,
            delta = { type = "text_delta", text = text } } }
    end
    events[#events + 1] = { event = "content_block_stop", data = { type = "content_block_stop", index = 0 } }
    events[#events + 1] = { event = "message_delta", data = { type = "message_delta",
        delta = { stop_reason = "end_turn" }, usage = { output_tokens = 7 } } }
    events[#events + 1] = { event = "message_stop", data = { type = "message_stop" } }
    return events
end

-- Event shapes: ResponseStreamEvent in https://github.com/openai/openai-openapi
local function responses_events()
    local events = {
        { event = "response.created", data = { type = "response.created", sequence_number = 0,
            response = { id = "resp_01", object = "response", status = "in_progress" } } },
    }
    for _, text in ipairs(TEXT) do
        events[#events + 1] = { event = "response.output_text.delta", data = { type = "response.output_text.delta",
            item_id = "msg_01", output_index = 0, content_index = 0, delta = text } }
    end
    events[#events + 1] = { event = "response.completed", data = { type = "response.completed",
        response = { id = "resp_01", object = "response", status = "completed", output = {},
            usage = { input_tokens = 11, output_tokens = 7, total_tokens = 18 } } } }
    return events
end

-- Chunk shapes: CreateChatCompletionStreamResponse in https://github.com/openai/openai-openapi
local function chat_events()
    local function chunk(choices, usage)
        return { data = { id = "chatcmpl-01", object = "chat.completion.chunk", created = 1700000000,
            model = "gpt-4o-mini", choices = choices, usage = usage } }
    end
    local events = {}
    for _, text in ipairs(TEXT) do
        events[#events + 1] = chunk({ { index = 0, delta = { content = text } } })
    end
    events[#events + 1] = chunk({ { index = 0, delta = {}, finish_reason = "stop" } })
    events[#events + 1] = chunk({}, { prompt_tokens = 11, completion_tokens = 7, total_tokens = 18 })
    events[#events + 1] = { data = "[DONE]" }
    return events
end

-- Chunk shapes: GenerateContentResponse in https://ai.google.dev/api/generate-content
local function google_events()
    local events = {}
    for i, text in ipairs(TEXT) do
        events[#events + 1] = { data = {
            candidates = { { content = { parts = { { text = text } }, role = "model" }, index = 0,
                finishReason = i == #TEXT and "STOP" or nil } },
            usageMetadata = { promptTokenCount = 11, candidatesTokenCount = 7, totalTokenCount = 18 },
            modelVersion = "gemini-2.5-flash", responseId = "resp-01",
        } }
    end
    return events
end

-- Failure of one call in the fields every client reports.
local function failure(err: any)
    if type(err) == "table" then return err end
    return { message = tostring(err) }
end

local function sse_client(client, path: string)
    return function(url: string, options)
        local response, request_err = client.request(path, options.payload,
            { stream = options.stream, timeout = options.timeout, retry = options.retry })
        if not response then return nil, failure(request_err) end
        if not options.stream then return response end
        local content, stream_err, result = client.process_stream(response, {})
        if stream_err then return nil, failure(stream_err) end
        return { content = content, result = result }
    end
end

local DRIVERS = {
    {
        name = "Claude",
        setup = function(url: string)
            configure(claude_client, { api_key = KEY, base_url = url })
        end,
        call = sse_client(claude_client, "/v1/messages"),
        payload = { model = "claude-sonnet-4-5", max_tokens = 64,
            messages = { { role = "user", content = "Hi" } } },
        path = "/v1/messages",
        stream_path = "/v1/messages",
        headers = { ["x-api-key"] = KEY, ["anthropic-version"] = "2023-06-01", ["content-type"] = "application/json" },
        stream_body = { stream = true },
        events = claude_events,
        reply = { id = "msg_01", type = "message", role = "assistant", model = "claude-sonnet-4-5",
            content = { { type = "text", text = "Hello" } }, stop_reason = "end_turn",
            usage = { input_tokens = 11, output_tokens = 2 } },
        -- https://platform.claude.com/docs/en/api/errors and /api/rate-limits
        error_body = { type = "error", error = { type = "rate_limit_error", message = "Number of requests has exceeded your limit" } },
        error_headers = { ["request-id"] = "req_wire_01", ["anthropic-ratelimit-requests-remaining"] = "0" },
        rate_limit = "requests_remaining",
    },
    {
        name = "OpenAI",
        setup = function(url: string)
            configure(openai_client, { api_key = KEY, base_url = url .. "/v1", organization = "org-wire" })
        end,
        call = sse_client(openai_client, "/responses"),
        payload = { model = "gpt-4o-mini", input = "Hi" },
        path = "/v1/responses",
        stream_path = "/v1/responses",
        headers = { authorization = "Bearer " .. KEY, ["openai-organization"] = "org-wire", ["content-type"] = "application/json" },
        stream_body = { stream = true },
        events = responses_events,
        reply = { id = "resp_01", object = "response", status = "completed", output = {},
            usage = { input_tokens = 11, output_tokens = 2, total_tokens = 13 } },
        -- https://platform.openai.com/docs/guides/error-codes and /guides/rate-limits
        error_body = { error = { message = "Rate limit reached for requests", type = "requests", param = json.null, code = "rate_limit_exceeded" } },
        error_headers = { ["x-request-id"] = "req_wire_01", ["x-ratelimit-remaining-requests"] = "0" },
        rate_limit = "remaining_requests",
    },
    {
        name = "OpenAI-compatible",
        setup = function(url: string)
            configure(compat_client, { api_key = KEY, base_url = url .. "/v1" })
        end,
        call = sse_client(compat_client, "/chat/completions"),
        payload = { model = "gpt-4o-mini", messages = { { role = "user", content = "Hi" } } },
        path = "/v1/chat/completions",
        stream_path = "/v1/chat/completions",
        headers = { authorization = "Bearer " .. KEY, ["content-type"] = "application/json" },
        stream_body = { stream = true, stream_options = { include_usage = true } },
        events = chat_events,
        reply = { id = "chatcmpl-01", object = "chat.completion", created = 1700000000, model = "gpt-4o-mini",
            choices = { { index = 0, message = { role = "assistant", content = "Hello" }, finish_reason = "stop" } },
            usage = { prompt_tokens = 11, completion_tokens = 2, total_tokens = 13 } },
        error_body = { error = { message = "Rate limit reached for requests", type = "requests", param = json.null, code = "rate_limit_exceeded" } },
        error_headers = { ["x-request-id"] = "req_wire_01", ["x-ratelimit-remaining-requests"] = "0" },
        rate_limit = "remaining_requests",
    },
    {
        name = "Google Generative AI",
        setup = function(url: string)
            configure(google_config, { api_key = KEY, base_url = url .. "/v1beta/models" })
        end,
        call = function(_url: string, options)
            local response = generative_ai_client.request({
                model = "gemini-2.5-flash",
                endpoint_path = options.stream and "streamGenerateContent" or "generateContent",
                payload = options.payload,
                options = { stream = options.stream, timeout = options.timeout, retry = options.retry,
                    stream_reply_to = process.pid(), stream_topic = "wire" },
            })
            if response.status_code < 200 or response.status_code >= 300 then return nil, response end
            if not options.stream then return response end
            local content = ""
            for _, part in ipairs(response.candidates[1].content.parts) do content = content .. part.text end
            return { content = content, result = response }
        end,
        payload = { contents = { { role = "user", parts = { { text = "Hi" } } } } },
        path = "/v1beta/models/gemini-2.5-flash:generateContent",
        stream_path = "/v1beta/models/gemini-2.5-flash:streamGenerateContent",
        stream_query = { alt = "sse" },
        headers = { ["x-goog-api-key"] = KEY, ["content-type"] = "application/json" },
        stream_body = {},
        events = google_events,
        reply = { candidates = { { content = { parts = { { text = "Hello" } }, role = "model" }, finishReason = "STOP" } },
            usageMetadata = { promptTokenCount = 11, candidatesTokenCount = 2, totalTokenCount = 13 },
            modelVersion = "gemini-2.5-flash", responseId = "resp-01" },
        -- https://ai.google.dev/gemini-api/docs/troubleshooting
        error_body = { error = { code = 429, message = "Resource has been exhausted", status = "RESOURCE_EXHAUSTED" } },
        error_headers = {},
    },
}

local function options(driver, extra: {[string]: any}?)
    local payload = {}
    for key, value in pairs(driver.payload) do payload[key] = value end
    local out = { payload = payload }
    for key, value in pairs(extra or {}) do out[key] = value end
    return out
end

-- The runtime words an expired client timeout by the moment it fires.
local function assert_timed_out(message)
    local text = tostring(message)
    if not (text:find("Client.Timeout", 1, true) or text:find("context deadline exceeded", 1, true)) then
        test.eq(text, "a client timeout")
    end
end

local function define_tests()
    describe("LLM provider wire", function()
        for _, driver in ipairs(DRIVERS) do
            describe(driver.name, function()
                it("sends the url, headers and body of a request", function()
                    local vendor = wire.serve(wire.json_reply(driver.reply))
                    driver.setup(vendor.url)

                    local _, err = driver.call(vendor.url, options(driver))

                    test.is_nil(err)
                    local requests = vendor.requests()
                    test.eq(#requests, 1)
                    test.eq(requests[1].method, "POST")
                    test.eq(requests[1].path, driver.path)
                    test.is_nil(next(requests[1].query))
                    for name, value in pairs(driver.headers) do
                        test.eq(requests[1].headers[name], value)
                    end
                    local body = json.decode(requests[1].body)
                    for name, value in pairs(driver.payload) do
                        test.eq((json.encode(body[name])), (json.encode(value)))
                    end
                    test.is_nil(body.stream)
                end)

                it("assembles a stream whose reads end inside events and characters", function()
                    local newline = driver.newline
                    local stream = wire.sse(driver.events(), newline)
                    local vendor = wire.serve(wire.stream_reply(wire.cut(stream, 7)))
                    driver.setup(vendor.url)

                    local outcome, err = driver.call(vendor.url, options(driver, { stream = true }))

                    test.is_nil(err)
                    test.eq(outcome.content, ANSWER)
                    local request = vendor.requests()[1]
                    test.eq(request.path, driver.stream_path)
                    if driver.stream_query then
                        test.eq(request.query.alt, driver.stream_query.alt)
                    else
                        test.is_nil(next(request.query))
                    end
                    local body = json.decode(request.body)
                    for name, value in pairs(driver.stream_body) do
                        test.eq((json.encode(body[name])), (json.encode(value)))
                    end
                end)

                it("reads the error body of a refused stream", function()
                    local vendor = wire.serve(wire.json_reply(driver.error_body, 429, driver.error_headers))
                    driver.setup(vendor.url)

                    local outcome, err = driver.call(vendor.url, options(driver, { stream = true }))

                    test.is_nil(outcome)
                    test.eq(err.status_code, 429)
                    test.eq(err.message, driver.error_body.error.message)
                end)

                it("reads an error body that arrives in pieces", function()
                    local reply = wire.json_reply(driver.error_body, 429, driver.error_headers)
                    reply.pieces = wire.cut(reply.body, 40)
                    reply.gap = "20ms"
                    local vendor = wire.serve(reply)
                    driver.setup(vendor.url)

                    local outcome, err = driver.call(vendor.url, options(driver, { stream = true }))

                    test.is_nil(outcome)
                    test.eq(err.status_code, 429)
                    test.eq(err.message, driver.error_body.error.message)
                end)

                if driver.rate_limit then
                    it("reports the request id and rate limits the response headers carry", function()
                        local vendor = wire.serve(wire.json_reply(driver.error_body, 429, driver.error_headers))
                        driver.setup(vendor.url)

                        local _, err = driver.call(vendor.url, options(driver))

                        test.eq(err.request_id, "req_wire_01")
                        test.eq(err.metadata.request_id, "req_wire_01")
                        test.eq(err.metadata.rate_limits[driver.rate_limit], 0)
                    end)
                end

                it("sends the same request again after a retryable reply", function()
                    local vendor = wire.serve(
                        wire.json_reply(driver.error_body, 429, driver.error_headers),
                        wire.stream_reply({ wire.sse(driver.events(), driver.newline) }))
                    driver.setup(vendor.url)

                    local outcome, err = driver.call(vendor.url,
                        options(driver, { stream = true, retry = { attempts = 1, backoff_ms = 1 } }))

                    test.is_nil(err)
                    test.eq(outcome.content, ANSWER)
                    local requests = vendor.requests()
                    test.eq(#requests, 2)
                    test.eq(requests[2].body, requests[1].body)
                end)

                it("gives up on a reply that exceeds the client timeout", function()
                    local reply = wire.json_reply(driver.reply)
                    reply.delay = "2s"
                    local vendor = wire.serve(reply)
                    driver.setup(vendor.url)

                    local outcome, err = driver.call(vendor.url, options(driver, { timeout = "300ms" }))

                    test.is_nil(outcome)
                    test.eq(err.status_code, 0)
                    test.contains(err.message, "Connection failed")
                    assert_timed_out(err.message)
                end)

                it("fails a stream that stalls past the client timeout", function()
                    local stream = wire.sse(driver.events(), driver.newline)
                    local vendor = wire.serve(wire.stream_reply({ stream:sub(1, 120) }, { stall = "2s" }))
                    driver.setup(vendor.url)

                    local outcome, err = driver.call(vendor.url, options(driver, { stream = true, timeout = "500ms" }))

                    test.is_nil(outcome)
                    assert_timed_out(err.message)
                end)
            end)
        end
    end)
end

return test.run_cases(define_tests)
