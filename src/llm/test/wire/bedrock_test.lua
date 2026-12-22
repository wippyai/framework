local test = require("test")
local base64 = require("base64")
local json = require("json")
local time = require("time")
local wire = require("wire")
local sigv4 = require("sigv4")
local bedrock_client = require("bedrock_client")
local generate_handler = require("generate_handler")
local embed_handler = require("embed_handler")

-- Converse, ConverseStream and InvokeModel: https://docs.aws.amazon.com/bedrock/latest/APIReference/
-- Event stream framing: https://smithy.io/2.0/aws/amazon-eventstream.html
local MODEL = "us.anthropic.claude-haiku-4-5-20251001-v1:0"
local PROFILE = "arn:aws:bedrock:us-east-1:123456789012:inference-profile/" .. MODEL
local ACCESS_KEY = "AKIDEXAMPLE"
local SECRET_KEY = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"

local function connect(url: string)
    local context = { base_url = url, region = "us-east-1", access_key = ACCESS_KEY, secret_key = SECRET_KEY,
        session_token = "wire-session-token" }
    local ctx = { all = function() return context end, get = function(key) return context[key] end }
    local env = { get = function() return nil end }
    bedrock_client._ctx = ctx
    bedrock_client._env = env
    bedrock_client._credentials._ctx = ctx
    bedrock_client._credentials._env = env
end

local function request(extra: {[string]: any}?)
    local args: {[string]: any} = { model = MODEL,
        messages = { { role = "system", content = "Be brief." },
            { role = "user", content = { { type = "text", text = "Weather in Paris?" } } } },
        tools = { { name = "get_weather", description = "Current weather", id = "app.tools:weather",
            schema = { type = "object", properties = { city = { type = "string" } } } } } }
    for key, value in pairs(extra or {}) do args[key] = value end
    return args
end

local USAGE = { inputTokens = 30, outputTokens = 12, totalTokens = 42 }

local function converse_reply(content, stop_reason)
    return { output = { message = { role = "assistant", content = content } }, stopReason = stop_reason,
        usage = USAGE, metrics = { latencyMs = 100 } }
end

-- One event stream message; the reader takes the lengths and leaves the checksums, sent as zero.
local function frame(headers: {[integer]: {string}}, body: any): string
    local block = ""
    for _, header in ipairs(headers) do
        block = block .. string.char(#header[1]) .. header[1] .. string.char(7)
            .. string.pack(">I2", #header[2]) .. header[2]
    end
    local payload = json.encode(body)
    return string.pack(">I4I4I4", 16 + #block + #payload, #block, 0) .. block .. payload .. string.pack(">I4", 0)
end

local function event(kind: string, body: any): string
    return frame({ { ":event-type", kind }, { ":content-type", "application/json" }, { ":message-type", "event" } }, body)
end

local function stream_reply(body: string, size: integer)
    return { headers = { ["Content-Type"] = "application/vnd.amazon.eventstream", ["x-amzn-RequestId"] = "req-wire-05" },
        pieces = wire.cut(body, size), gap = "3ms" }
end

local function sign_get_vanilla(params)
    local at, parse_err = time.parse(time.RFC3339, "2015-08-30T12:36:00Z")
    if parse_err then error(tostring(parse_err)) end
    local all = { host = "example.amazonaws.com", region = "us-east-1", service = "service",
        access_key = ACCESS_KEY, secret_key = SECRET_KEY, timestamp = at, method = "GET", uri = "/" }
    for key, value in pairs(params) do all[key] = value end
    local headers, err = sigv4.sign_request(all)
    test.is_nil(err)
    return headers.Authorization
end

-- The headers that arrived, signed again at their own time, reproduce the signature that arrived.
local function assert_signed(sent, path: string)
    local signed = sent.headers.authorization:match("SignedHeaders=([^,]+)")
    test.eq(signed, "accept;content-type;host;x-amz-date;x-amz-security-token")
    local headers = {}
    for name in signed:gmatch("[^;]+") do
        headers[name] = name == "host" and sent.host or sent.headers[name]
    end
    local y, mo, d, h, mi, s = sent.headers["x-amz-date"]:match("^(%d%d%d%d)(%d%d)(%d%d)T(%d%d)(%d%d)(%d%d)Z$")
    local at = time.parse(time.RFC3339, string.format("%s-%s-%sT%s:%s:%sZ", y, mo, d, h, mi, s))
    local again, err = sigv4.sign_request({ method = "POST", host = sent.host, uri = path, headers = headers,
        body = sent.body, region = "us-east-1", service = "bedrock", access_key = ACCESS_KEY,
        secret_key = SECRET_KEY, session_token = "wire-session-token", timestamp = at })
    test.is_nil(err)
    test.eq(sent.headers.authorization, again.Authorization)
end

local function define_tests()
    describe("SigV4 known answers", function()
        -- get-vanilla and post-vanilla of the AWS Signature Version 4 test suite
        -- https://docs.aws.amazon.com/general/latest/gr/signature-v4-test-suite.html
        it("signs get-vanilla", function()
            test.eq(sign_get_vanilla({}), "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request"
                .. ", SignedHeaders=host;x-amz-date, Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31")
        end)

        it("signs post-vanilla", function()
            test.contains(sign_get_vanilla({ method = "POST" }),
                "Signature=5da7c1a2acd57cee7505fc6676e4e544621c30862966e37dddb68e92efbe5d6b")
        end)

        -- https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv-create-signed-request.html
        it("signs the IAM ListUsers example", function()
            test.contains(sign_get_vanilla({ host = "iam.amazonaws.com", service = "iam",
                query_params = { Action = "ListUsers", Version = "2010-05-08" },
                headers = { ["content-type"] = "application/x-www-form-urlencoded; charset=utf-8" } }),
                "Signature=5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7")
        end)
    end)

    describe("Bedrock wire", function()
        it("signs a converse request and maps the tool use", function()
            local vendor = wire.serve(wire.json_reply(converse_reply({
                { text = "Checking." },
                { toolUse = { toolUseId = "tooluse_01", name = "get_weather", input = { city = "Paris" } } },
            }, "tool_use"), 200, { ["x-amzn-RequestId"] = "req-wire-05" }))
            connect(vendor.url)

            local response, err = generate_handler.handler(request({ options = { max_tokens = 100 } }))

            test.is_nil(err)
            local sent = vendor.requests()[1]
            test.eq(sent.model, MODEL)
            test.eq(sent.path, "/model/{model}/converse")
            test.eq(sent.headers["content-type"], "application/json")
            test.eq(sent.headers["x-amz-security-token"], "wire-session-token")
            assert_signed(sent, "/model/" .. sigv4.uri_encode(MODEL) .. "/converse")
            local body = json.decode(sent.body)
            test.eq(body.system[1].text, "Be brief.")
            test.eq(body.messages[1].content[1].text, "Weather in Paris?")
            test.eq(body.inferenceConfig.maxTokens, 100)
            test.eq(body.toolConfig.tools[1].toolSpec.name, "get_weather")
            test.eq(response.result.content, "Checking.")
            test.eq(response.result.tool_calls[1].id, "tooluse_01")
            test.eq(response.result.tool_calls[1].arguments.city, "Paris")
            test.eq(response.finish_reason, "tool_call")
            test.eq(response.tokens.prompt_tokens, 30)
            test.eq(response.metadata.request_id, "req-wire-05")
        end)

        it("sends an inference profile ARN as one path segment", function()
            local vendor = wire.serve(wire.json_reply(converse_reply({ { text = "Hello" } }, "end_turn")))
            connect(vendor.url)

            local response, err = generate_handler.handler(request({ model = PROFILE }))

            test.is_nil(err)
            test.eq(response.result.content, "Hello")
            local sent = vendor.requests()[1]
            test.eq(sent.path, "/model/{model}/converse")
            test.eq(sent.model, PROFILE)
            assert_signed(sent, "/model/" .. sigv4.uri_encode(PROFILE) .. "/converse")
        end)

        it("reads a binary event stream cut across messages", function()
            local body = event("messageStart", { role = "assistant" })
                .. event("contentBlockDelta", { contentBlockIndex = 0, delta = { text = "Checking — 東京." } })
                .. event("contentBlockStop", { contentBlockIndex = 0 })
                .. event("contentBlockStart", { contentBlockIndex = 1,
                    start = { toolUse = { toolUseId = "tooluse_02", name = "get_weather" } } })
                .. event("contentBlockDelta", { contentBlockIndex = 1, delta = { toolUse = { input = "{\"city\":" } } })
                .. event("contentBlockDelta", { contentBlockIndex = 1, delta = { toolUse = { input = "\"Paris\"}" } } })
                .. event("contentBlockStop", { contentBlockIndex = 1 })
                .. event("messageStop", { stopReason = "tool_use" })
                .. event("metadata", { usage = USAGE, metrics = { latencyMs = 100 } })
            local vendor = wire.serve(stream_reply(body, 7))
            connect(vendor.url)
            local inbox = wire.inbox("wire_bedrock")

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_bedrock" } }))
            local chunks = inbox()

            test.is_nil(err)
            test.eq(vendor.requests()[1].path, "/model/{model}/converse-stream")
            test.eq(response.result.content, "Checking — 東京.")
            test.eq(response.result.tool_calls[1].arguments.city, "Paris")
            test.eq(response.finish_reason, "tool_call")
            test.eq(response.tokens.completion_tokens, 12)
            test.eq(response.metadata.request_id, "req-wire-05")

            local content, calls = "", {}
            for _, chunk in ipairs(chunks) do
                if chunk.type == "chunk" then content = content .. chunk.content end
                if chunk.type == "tool_call" then calls[#calls + 1] = chunk end
            end
            test.eq(content, "Checking — 東京.")
            test.eq(#calls, 1)
            test.eq(json.decode(calls[1].arguments).city, "Paris")
        end)

        it("fails a stream that carries an exception message", function()
            local body = event("contentBlockDelta", { contentBlockIndex = 0, delta = { text = "A partial answer." } })
                .. frame({ { ":exception-type", "throttlingException" }, { ":message-type", "exception" } },
                    { message = "Too many requests" })
            local vendor = wire.serve(stream_reply(body, 11))
            connect(vendor.url)

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_bedrock_failed" } }))

            test.is_nil(response)
            test.contains(err:message(), "Too many requests")
            test.eq(err:details().stream_started, true)
        end)

        it("reads the message of a refused stream", function()
            local reply = wire.json_reply({ message = "Too many requests, please wait before trying again." }, 429,
                { ["x-amzn-RequestId"] = "req-wire-06", ["x-amzn-ErrorType"] = "ThrottlingException" })
            reply.pieces = wire.cut(reply.body, 20)
            reply.gap = "10ms"
            local vendor = wire.serve(reply)
            connect(vendor.url)

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_bedrock_refused" } }))

            test.is_nil(response)
            test.eq(err:message(), "Too many requests, please wait before trying again.")
            test.eq(err:kind(), errors.RATE_LIMITED)
            test.eq(err:details().request_id, "req-wire-06")
        end)

        it("embeds through InvokeModel", function()
            local vendor = wire.serve(wire.json_reply({ embedding = { 0.25, -0.5 }, inputTextTokenCount = 3 }))
            connect(vendor.url)

            local response, err = embed_handler.handler({ model = "amazon.titan-embed-text-v2:0",
                input = { "first" }, options = { dimensions = 256 } })

            test.is_nil(err)
            local sent = vendor.requests()[1]
            test.eq(sent.path, "/model/{model}/invoke")
            test.eq(sent.model, "amazon.titan-embed-text-v2:0")
            local body = json.decode(sent.body)
            test.eq(body.inputText, "first")
            test.eq(body.dimensions, 256)
            local vectors = (response :: any).result.embeddings
            test.eq(vectors[1][2], -0.5)
            test.eq(response.tokens.prompt_tokens, 3)
        end)
    end)
end

return test.run_cases(define_tests)
