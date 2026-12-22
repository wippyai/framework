local test = require("test")
local base64 = require("base64")
local crypto = require("crypto")
local json = require("json")
local uuid = require("uuid")
local wire = require("wire")
local key = require("key")
local generate_handler = require("generate_handler")

-- GenerateContentResponse: https://ai.google.dev/api/generate-content
-- Errors: https://ai.google.dev/gemini-api/docs/troubleshooting
-- Vertex resource names: https://cloud.google.com/vertex-ai/generative-ai/docs/model-reference/inference
-- Service account exchange: https://developers.google.com/identity/protocols/oauth2/service-account#httprest
local MODEL = "gemini-2.5-flash"
local USAGE = { promptTokenCount = 30, candidatesTokenCount = 12, totalTokenCount = 46,
    thoughtsTokenCount = 4, cachedContentTokenCount = 10 }

local function connect(context: {[string]: any})
    generate_handler._ctx = { all = function() return context end, get = function(name) return context[name] end }
end

local function generative_ai(url: string, extra: {[string]: any}?)
    local context: {[string]: any} = { client_id = "wippy.llm.google.generative_ai:client_binding",
        api_key = "wire-dummy-key", base_url = url .. "/v1beta/models" }
    for name, value in pairs(extra or {}) do context[name] = value end
    connect(context)
end

-- A service account of its own for each case, so each one starts without a cached token.
local function vertex(url: string, extra: {[string]: any}?)
    local email = uuid.v4() .. "@wire.iam.gserviceaccount.com"
    local context: {[string]: any} = { client_id = "wippy.llm.google.vertex:client_binding", base_url = url .. "/v1",
        location = "us-central1",
        google_credentials = base64.encode(json.encode({ type = "service_account", project_id = "wire-project",
            private_key_id = "wire-key-1", private_key = key.private, client_email = email,
            token_uri = url .. "/token" })) }
    for name, value in pairs(extra or {}) do context[name] = value end
    connect(context)
    return email
end

local function request(extra: {[string]: any}?)
    local args: {[string]: any} = { model = MODEL,
        messages = { { role = "system", content = "Be brief." },
            { role = "user", content = { { type = "text", text = "Weather in Paris?" } } } },
        tools = { { name = "get_weather", description = "Current weather",
            schema = { type = "object", properties = { city = { type = "string" } } } } } }
    for name, value in pairs(extra or {}) do args[name] = value end
    return args
end

local function candidate(parts, finish_reason)
    return { candidates = { { content = { parts = parts, role = "model" }, finishReason = finish_reason, index = 0 } },
        usageMetadata = USAGE, modelVersion = MODEL, responseId = "resp-01" }
end

local CALL = { functionCall = { name = "get_weather", args = { city = "Paris" } } }

local function stream_body()
    return wire.sse({
        { data = candidate({ { text = "Look it up.", thought = true } }) },
        { data = candidate({ { text = "Checking — 東京." } }) },
        { data = candidate({ CALL }, "STOP") },
    }, "\r\n")
end

local function unescape(value: string): string
    local plain = value:gsub("%+", " "):gsub("%%(%x%x)", function(hex: string): string
        return string.char(tonumber(hex, 16) :: integer)
    end)
    return plain
end

local function segment_json(token: string)
    local segment = tostring(token:match("^[^.]+")):gsub("-", "+"):gsub("_", "/")
    local text = tostring(base64.decode(segment .. string.rep("=", -#segment % 4)))
    return json.decode(text)
end

local function parse_form(body: string)
    local fields = {}
    for name, value in body:gmatch("([^&=]+)=([^&]*)") do
        fields[name] = unescape(value)
    end
    return fields
end

local function define_tests()
    describe("Google Generative AI wire", function()
        it("sends a generateContent request and maps the function call", function()
            local vendor = wire.serve(wire.json_reply(candidate({ { text = "Checking." }, CALL }, "STOP")))
            generative_ai(vendor.url)

            local response, err = generate_handler.handler(request({ options = { max_tokens = 100 } }))

            test.is_nil(err)
            local sent = vendor.requests()[1]
            test.eq(sent.path, "/v1beta/models/" .. MODEL .. ":generateContent")
            test.is_nil(next(sent.query))
            test.eq(sent.headers["x-goog-api-key"], "wire-dummy-key")
            local body = json.decode(sent.body)
            test.eq(body.systemInstruction.parts[1].text, "Be brief.")
            test.eq(body.contents[1].role, "user")
            test.eq(body.generationConfig.maxOutputTokens, 100)
            test.eq(body.tools.functionDeclarations[1].name, "get_weather")
            test.eq(body.toolConfig.functionCallingConfig.mode, "AUTO")
            test.eq(response.result.content, "Checking.")
            test.eq(response.result.tool_calls[1].name, "get_weather")
            test.eq(response.result.tool_calls[1].arguments.city, "Paris")
            test.eq(response.finish_reason, "tool_call")
            test.eq(response.tokens.prompt_tokens, 20)
            test.eq(response.tokens.cache_read_tokens, 10)
            test.eq(response.tokens.thinking_tokens, 4)
        end)

        it("streams from {model}:streamGenerateContent?alt=sse", function()
            local vendor = wire.serve(wire.stream_reply(wire.cut(stream_body(), 9)))
            generative_ai(vendor.url)
            local inbox = wire.inbox("wire_google")

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_google" } }))
            local chunks = inbox()

            test.is_nil(err)
            local sent = vendor.requests()[1]
            test.eq(sent.path, "/v1beta/models/" .. MODEL .. ":streamGenerateContent")
            test.eq(sent.query.alt, "sse")
            test.eq(response.result.content, "Checking — 東京.")
            test.eq(response.result.tool_calls[1].arguments.city, "Paris")
            test.eq(response.finish_reason, "tool_call")
            test.eq(response.tokens.completion_tokens, 12)
            test.eq(response.metadata.thinking, "Look it up.")

            local content, thinking, calls = "", "", {}
            for _, chunk in ipairs(chunks) do
                if chunk.type == "chunk" then content = content .. chunk.content end
                if chunk.type == "thinking" then thinking = thinking .. chunk.content end
                if chunk.type == "tool_call" then calls[#calls + 1] = chunk end
            end
            test.eq(content, "Checking — 東京.")
            test.eq(thinking, "Look it up.")
            test.eq(#calls, 1)
            test.eq(json.decode(calls[1].arguments).city, "Paris")
        end)

        it("fails a stream that carries an error after output", function()
            local stream = wire.sse({
                { data = candidate({ { text = "A partial answer." } }) },
                { data = { error = { code = 503, message = "The model is overloaded.", status = "UNAVAILABLE" } } },
            }, "\r\n")
            local vendor = wire.serve(wire.stream_reply(wire.cut(stream, 16)))
            generative_ai(vendor.url)

            local response, err = generate_handler.handler(request({
                stream = { reply_to = process.pid(), topic = "wire_google_failed" } }))

            test.is_nil(response)
            test.contains(err:message(), "The model is overloaded.")
            test.eq(err:details().stream_started, true)
        end)

        it("maps a refused request", function()
            local vendor = wire.serve(wire.json_reply({ error = { code = 400, message = "API key not valid",
                status = "INVALID_ARGUMENT" } }, 400))
            generative_ai(vendor.url)

            local response, err = generate_handler.handler(request())

            test.is_nil(response)
            test.eq(err:message(), "API key not valid")
            test.eq(err:kind(), errors.INVALID)
            test.eq(err:details().status_code, 400)
        end)
    end)

    describe("Vertex AI wire", function()
        it("exchanges a signed assertion for a token and calls the project's model", function()
            local vendor = wire.serve(
                wire.json_reply({ access_token = "wire-access-token", expires_in = 3599, token_type = "Bearer" }),
                wire.json_reply(candidate({ { text = "Checking." } }, "STOP")))
            local email = vertex(vendor.url)

            local response, err = generate_handler.handler(request())

            test.is_nil(err)
            test.eq(response.result.content, "Checking.")
            local requests = vendor.requests()
            test.eq(#requests, 2)

            local exchange = requests[1]
            test.eq(exchange.path, "/token")
            test.eq(exchange.headers["content-type"], "application/x-www-form-urlencoded")
            local form = parse_form(exchange.body)
            test.eq(form.grant_type, "urn:ietf:params:oauth:grant-type:jwt-bearer")
            local claims, verify_err = crypto.jwt.verify(form.assertion, key.public, "RS256")
            test.is_nil(verify_err)
            test.eq(claims.iss, email)
            test.eq(claims.aud, vendor.url .. "/token")
            test.eq(claims.scope, "https://www.googleapis.com/auth/cloud-platform")
            test.eq(claims.exp - claims.iat, 3600)
            local header = segment_json(tostring(form.assertion))
            test.eq(header.kid, "wire-key-1")

            test.eq(requests[2].path, "/v1/projects/wire-project/locations/us-central1/publishers/google/models/"
                .. MODEL .. ":generateContent")
            test.eq(requests[2].headers.authorization, "Bearer wire-access-token")
        end)

        it("calls the configured project instead of the service account project", function()
            local vendor = wire.serve(
                wire.json_reply({ access_token = "wire-access-token", expires_in = 3599, token_type = "Bearer" }),
                wire.json_reply(candidate({ { text = "Checking." } }, "STOP")))
            vertex(vendor.url, { project = "configured-project" })

            local response, err = generate_handler.handler(request())

            test.is_nil(err)
            test.eq(response.result.content, "Checking.")
            local requests = vendor.requests()
            test.eq(#requests, 2)
            test.eq(requests[2].path, "/v1/projects/configured-project/locations/us-central1/publishers/google/models/"
                .. MODEL .. ":generateContent")
        end)

        it("streams with the same token it cached", function()
            local vendor = wire.serve(
                wire.json_reply({ access_token = "wire-access-token", expires_in = 3599, token_type = "Bearer" }),
                wire.stream_reply(wire.cut(stream_body(), 64)))
            vertex(vendor.url)
            local args = request({ stream = { reply_to = process.pid(), topic = "wire_vertex" } })

            local first, first_err = generate_handler.handler(args)
            local second, second_err = generate_handler.handler(args)

            test.is_nil(first_err)
            test.is_nil(second_err)
            test.eq(first.result.content, "Checking — 東京.")
            test.eq(second.result.content, "Checking — 東京.")
            local requests = vendor.requests()
            test.eq(#requests, 3)
            test.eq(requests[2].query.alt, "sse")
            test.contains(requests[3].path, ":streamGenerateContent")
            test.eq(requests[3].headers.authorization, "Bearer wire-access-token")
        end)

        it("reports a refused exchange as an authentication failure", function()
            local vendor = wire.serve(wire.json_reply({ error = "invalid_grant",
                error_description = "Invalid JWT Signature." }, 400))
            vertex(vendor.url)

            local response, err = generate_handler.handler(request())

            test.is_nil(response)
            test.eq(err:kind(), errors.PERMISSION_DENIED)
            test.eq(#vendor.requests(), 1)
        end)
    end)
end

return test.run_cases(define_tests)
