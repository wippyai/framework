local test = require("test")
local base64 = require("base64")
local json = require("json")
local uuid = require("uuid")
local wire = require("wire")
local key = require("key")
local llm = require("llm")

local KEY = "wire-dummy-key"

-- A catalog of one model routed to one provider, with the connection in the route context.
local function catalog(provider_id: string, provider_model: string, context: {[string]: any}, capabilities: {string}?)
    local card = { id = "wire:model", name = "wire-model", capabilities = capabilities,
        providers = { { id = provider_id, provider_model = provider_model, context = context } } }
    llm._models = {
        get_by_name = function(name) if name == card.name then return card end return nil end,
        get_by_class = function() return {} end,
    }
end

local function service_account(url: string)
    return base64.encode(json.encode({ type = "service_account", project_id = "wire-project",
        private_key_id = "wire-key-1", private_key = key.private,
        client_email = uuid.v4() .. "@wire.iam.gserviceaccount.com", token_uri = url .. "/token" }))
end

local GOOGLE_REPLY = { candidates = { { content = { parts = { { text = "Hello" } }, role = "model" },
    finishReason = "STOP", index = 0 } },
    usageMetadata = { promptTokenCount = 11, candidatesTokenCount = 2, totalTokenCount = 13 } }

-- Reply shapes: the API references named beside the cases of each provider in this directory.
local PROVIDERS = {
    {
        name = "Claude", id = "wippy.llm.claude:provider", model = "claude-sonnet-4-5",
        context = function(url) return { api_key = KEY, base_url = url } end,
        path = "/v1/messages",
        reply = { id = "msg_01", type = "message", role = "assistant", model = "claude-sonnet-4-5",
            content = { { type = "text", text = "Hello" } }, stop_reason = "end_turn",
            usage = { input_tokens = 11, output_tokens = 2 } },
        refusal = { type = "error", error = { type = "authentication_error", message = "invalid x-api-key" } },
        refused_message = "invalid x-api-key",
    },
    {
        name = "OpenAI", id = "wippy.llm.openai:provider", model = "gpt-4o-mini",
        context = function(url) return { api_key = KEY, base_url = url .. "/v1" } end,
        path = "/v1/responses",
        reply = { id = "resp_01", object = "response", status = "completed", model = "gpt-4o-mini",
            output = { { type = "message", id = "msg_01", role = "assistant", status = "completed",
                content = { { type = "output_text", text = "Hello", annotations = {} } } } },
            usage = { input_tokens = 11, output_tokens = 2, total_tokens = 13 } },
        refusal = { error = { message = "Incorrect API key provided", type = "invalid_request_error",
            code = "invalid_api_key" } },
        refused_message = "Incorrect API key provided",
    },
    {
        name = "OpenAI-compatible", id = "wippy.llm.openai_compat:provider", model = "local-model",
        context = function(url) return { api_key = KEY, base_url = url .. "/v1" } end,
        path = "/v1/chat/completions",
        reply = { id = "chatcmpl-01", object = "chat.completion", model = "local-model",
            choices = { { index = 0, message = { role = "assistant", content = "Hello" }, finish_reason = "stop" } },
            usage = { prompt_tokens = 11, completion_tokens = 2, total_tokens = 13 } },
        refusal = { error = { message = "Incorrect API key provided", type = "invalid_request_error" } },
        refused_message = "Incorrect API key provided",
    },
    {
        name = "Google Generative AI", id = "wippy.llm.google.generative_ai:provider", model = "gemini-2.5-flash",
        context = function(url) return { api_key = KEY, base_url = url .. "/v1beta/models" } end,
        path = "/v1beta/models/gemini-2.5-flash:generateContent",
        reply = GOOGLE_REPLY,
        refusal = { error = { code = 403, message = "Permission denied", status = "PERMISSION_DENIED" } },
        refusal_status = 403,
        refused_message = "Permission denied",
    },
    {
        name = "Vertex AI", id = "wippy.llm.google.vertex:provider", model = "gemini-2.5-flash",
        context = function(url)
            return { base_url = url .. "/v1", location = "us-central1", google_credentials = service_account(url) }
        end,
        path = "/v1/projects/wire-project/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent",
        before = { { access_token = "wire-access-token", expires_in = 3599, token_type = "Bearer" } },
        reply = GOOGLE_REPLY,
        refusal = { error = { code = 403, message = "Permission denied", status = "PERMISSION_DENIED" } },
        refusal_status = 403,
        refused_message = "Permission denied",
    },
    {
        name = "Bedrock", id = "wippy.llm.bedrock:provider", model = "us.anthropic.claude-haiku-4-5-20251001-v1:0",
        context = function(url)
            return { base_url = url, region = "us-east-1", access_key = "AKIDEXAMPLE",
                secret_key = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY" }
        end,
        path = "/model/{model}/converse",
        reply = { output = { message = { role = "assistant", content = { { text = "Hello" } } } },
            stopReason = "end_turn", usage = { inputTokens = 11, outputTokens = 2, totalTokens = 13 } },
        refusal = { message = "The security token included in the request is invalid." },
        refusal_status = 403,
        refused_message = "The security token included in the request is invalid.",
    },
}

local EMBEDDERS = {
    {
        name = "OpenAI", id = "wippy.llm.openai:provider", model = "text-embedding-3-small",
        context = function(url) return { api_key = KEY, base_url = url .. "/v1" } end,
        path = "/v1/embeddings",
        reply = { object = "list", model = "text-embedding-3-small",
            data = { { object = "embedding", index = 0, embedding = { 0.25, -0.5 } } },
            usage = { prompt_tokens = 3, total_tokens = 3 } },
    },
    {
        name = "OpenAI-compatible", id = "wippy.llm.openai_compat:provider", model = "local-embedder",
        context = function(url) return { api_key = KEY, base_url = url .. "/v1" } end,
        path = "/v1/embeddings",
        reply = { object = "list", model = "local-embedder",
            data = { { object = "embedding", index = 0, embedding = { 0.25, -0.5 } } },
            usage = { prompt_tokens = 3, total_tokens = 3 } },
    },
    {
        name = "Bedrock", id = "wippy.llm.bedrock:provider", model = "amazon.titan-embed-text-v2:0",
        context = function(url)
            return { base_url = url, region = "us-east-1", access_key = "AKIDEXAMPLE",
                secret_key = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY" }
        end,
        path = "/model/{model}/invoke",
        reply = { embedding = { 0.25, -0.5 }, inputTextTokenCount = 3 },
    },
}

local function serve(provider, final_reply)
    local replies = {}
    for _, body in ipairs(provider.before or {}) do replies[#replies + 1] = wire.json_reply(body) end
    replies[#replies + 1] = final_reply
    return wire.serve(table.unpack(replies))
end

local function define_tests()
    describe("llm.generate over the wire", function()
        after_each(function() llm._models = nil end)

        for _, provider in ipairs(PROVIDERS) do
            it("returns the reply of " .. provider.name, function()
                local vendor = serve(provider, wire.json_reply(provider.reply))
                catalog(provider.id, provider.model, provider.context(vendor.url))

                local response, err = llm.generate("Hi", { model = "wire-model" })

                test.is_nil(err)
                test.eq(response.result, "Hello")
                test.eq(response.finish_reason, "stop")
                test.eq(response.tokens.prompt_tokens, 11)
                test.eq(response.tokens.completion_tokens, 2)
                local requests = vendor.requests()
                test.eq(requests[#requests].path, provider.path)
            end)

            it("returns the refusal of " .. provider.name, function()
                local vendor = serve(provider, wire.json_reply(provider.refusal, provider.refusal_status or 401))
                catalog(provider.id, provider.model, provider.context(vendor.url))

                local response, err = llm.generate("Hi", { model = "wire-model" })

                test.is_nil(response)
                test.eq(err:kind(), errors.PERMISSION_DENIED)
                test.contains(err:message(), provider.refused_message)
            end)
        end
    end)

    describe("llm.embed over the wire", function()
        after_each(function() llm._models = nil end)

        for _, provider in ipairs(EMBEDDERS) do
            it("returns the vectors of " .. provider.name, function()
                local vendor = serve(provider, wire.json_reply(provider.reply))
                catalog(provider.id, provider.model, provider.context(vendor.url))

                local response, err = llm.embed("first", { model = "wire-model" })

                test.is_nil(err)
                test.eq((response :: any).result[1][2], -0.5)
                test.eq(response.tokens.prompt_tokens, 3)
                test.eq(vendor.requests()[1].path, provider.path)
            end)
        end
    end)

    describe("llm.evaluate over the wire", function()
        after_each(function() llm._models = nil end)

        it("returns the readings of TypeSafe", function()
            local vendor = wire.serve(wire.json_reply({ model = "jev-latest",
                answers = { billing = { type = "noul", noul = 0.98 } },
                usage = { input_tokens = 120, output_tokens = 12 } }))
            catalog("wippy.llm.typesafe:provider", "jev-latest", { api_key = KEY, base_url = vendor.url .. "/v1" },
                { "evaluate" })

            local response, err = llm.evaluate("I was charged twice.",
                { billing = { type = "predicate", instructions = "Is this about billing?" } },
                { model = "wire-model" })

            test.is_nil(err)
            local reply: any = response
            test.eq(reply.result["billing"].probability, 0.98)
            test.eq(vendor.requests()[1].path, "/v1/systemone")
        end)
    end)
end

return test.run_cases(define_tests)
