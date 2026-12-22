local test = require("test")
local contract = require("contract")
local json = require("json")
local wire = require("wire")

-- System One: https://docs.typesafe.ai/api/system-one
-- Models: https://docs.typesafe.ai/api/list-models
-- Errors: https://docs.typesafe.ai/api/errors and https://api.typesafe.ai/openapi.json
local function open(contract_id: string, url: string, extra: {[string]: any}?): any
    local definition, definition_err = contract.get(contract_id)
    if definition_err then error(tostring(definition_err)) end
    local context: {[string]: any} = { api_key = "wire-dummy-key", base_url = url .. "/v1" }
    for name, value in pairs(extra or {}) do context[name] = value end
    local instance, open_err = (definition :: any):with_context(context):open("wippy.llm.typesafe:driver")
    if open_err then error(tostring(open_err)) end
    return instance
end

local ANSWERS = {
    model = "jev-latest",
    answers = {
        billing = { type = "noul", noul = 0.98 },
        tone = { type = "choice", choice = "calm", confidence = 0.7,
            probabilities = { angry = 0.15, calm = 0.8, excited = 0.05 } },
        urgency = { type = "score", score = 1.7, confidence = 0.55,
            legend = { ["0"] = "Can wait", ["1"] = "This week", ["2"] = "Today" },
            probabilities = { ["0"] = 0.1, ["1"] = 0.1, ["2"] = 0.8 } },
    },
    usage = { input_tokens = 120, output_tokens = 12 },
}

local function arguments()
    return {
        model = "jev-latest",
        state = "I was charged twice for my subscription this month.",
        questions = {
            billing = { type = "predicate", instructions = "Is this message about billing?" },
            tone = { type = "choice", instructions = "What is the tone?",
                domain = { angry = "Upset", calm = "Neutral", excited = "Eager" } },
            urgency = { type = "score", instructions = "How urgent is it?",
                domain = { "Can wait", "This week", "Today" } },
        },
    }
end

local function define_tests()
    describe("TypeSafe wire", function()
        it("evaluates through the bound driver", function()
            local vendor = wire.serve(wire.json_reply(ANSWERS, 200, { ["x-typesafe-request-id"] = "req-wire-07" }))

            local response, err = open("wippy.llm:evaluator", vendor.url):evaluate(arguments())

            test.is_nil(err)
            local sent = vendor.requests()[1]
            test.eq(sent.method, "POST")
            test.eq(sent.path, "/v1/systemone")
            test.eq(sent.headers.authorization, "Bearer wire-dummy-key")
            test.eq(sent.headers["content-type"], "application/json")
            local body = json.decode(sent.body)
            test.eq(body.model, "jev-latest")
            test.eq(body.questions.billing.type, "noul")
            test.eq(body.questions.tone.criteria.calm, "Neutral")
            test.eq(body.questions.urgency.criteria[3], "Today")
            local readings = response.result.readings
            test.eq(readings.billing.probability, 0.98)
            test.eq(readings.tone.choice, "calm")
            test.eq(readings.urgency.level, 3)
            test.eq(response.tokens.total_tokens, 132)
            test.eq(response.metadata.request_id, "req-wire-07")
        end)

        it("names the field a validation error points at", function()
            local vendor = wire.serve(wire.json_reply({ detail = {
                { loc = { "body", "state" }, msg = "Field required", type = "missing" } } }, 422))

            local response, err = open("wippy.llm:evaluator", vendor.url):evaluate(arguments())

            test.is_nil(response)
            test.contains(err:message(), "body.state: Field required")
            test.eq(err:kind(), errors.INVALID)
            test.eq(err:details().status_code, 422)
        end)

        it("retries an overloaded reply with the same body", function()
            local vendor = wire.serve(wire.json_reply({ detail = "Overloaded" }, 529), wire.json_reply(ANSWERS))
            local driver = open("wippy.llm:evaluator", vendor.url,
                { retry = { attempts = 1, backoff_ms = 1 } })

            local response, err = driver:evaluate(arguments())

            test.is_nil(err)
            test.eq(response.result.readings.tone.choice, "calm")
            local requests = vendor.requests()
            test.eq(#requests, 2)
            test.eq(requests[2].body, requests[1].body)
        end)

        it("checks status on the models list", function()
            local vendor = wire.serve(wire.json_reply({ models = { { name = "jev-latest",
                description = "General-purpose system one model.", release_date = "2026-09-15" } } }))

            local response, err = open("wippy.llm:provider", vendor.url):status()

            test.is_nil(err)
            test.eq(response.status, "healthy")
            local sent = vendor.requests()[1]
            test.eq(sent.method, "GET")
            test.eq(sent.path, "/v1/models")
            test.eq(sent.headers.authorization, "Bearer wire-dummy-key")
        end)
    end)
end

return test.run_cases(define_tests)
