local test = require("test")
local json = require("json")
local google = require("google_mapper")
local openai = require("openai_mapper")
local bedrock = require("bedrock_mapper")
local compat = require("compat_mapper")
local compat_client = require("compat_client")
local compat_generate = require("compat_generate")
local compat_structured = require("compat_structured")

local function define_tests()
    describe("Thinking display regressions", function()
        local saved_client, saved_ctx, saved_generate_client
        before_each(function()
            saved_client, saved_ctx = compat_structured._client, compat_structured._ctx
            saved_generate_client = compat_generate._client
        end)
        after_each(function()
            compat_structured._client, compat_structured._ctx = saved_client, saved_ctx
            compat_generate._client = saved_generate_client
        end)

        it("returns structured JSON and thinking when an unsolicited tool call is present", function()
            compat_structured._ctx = { get = function() return nil end }
            compat_structured._client = { request = function(_, payload)
                test.is_nil(payload.tools)
                return { choices = {{ message = {
                    content = '{"ok":true}', reasoning_content = "Checking JSON",
                    tool_calls = {{ id = "unexpected", type = "function",
                        ["function"] = { name = "unrequested", arguments = "{}" } }}
                }, finish_reason = "stop" }} }
            end }
            local ok, response, err = pcall(compat_structured.handler, {
                model = "fixture", messages = {{ role = "user", content = "Return JSON" }},
                schema_name = "fixture", schema = { type = "object", additionalProperties = false,
                    properties = { ok = { type = "boolean" } }, required = { "ok" } }
            })
            test.is_true(ok)
            test.is_nil(err)
            test.is_true(response.success)
            test.is_true(response.result.data.ok)
            test.eq(response.metadata.thinking, "Checking JSON")
            test.eq(response.metadata.thinking_kind, "text")
        end)

        it("uses the same summary text and kind for compatible stream and non-stream replies", function()
            local message = { content = "Answer", reasoning = "Raw reasoning",
                reasoning_details = {{ type = "reasoning.summary", summary = "Summary" }} }
            local direct = compat.map_success_response({ choices = {{ message = message, finish_reason = "stop" }} }, {})
            local chunks = {}
            mock("process.send", function(_, _, chunk)
                if chunk.type == "thinking" then chunks[#chunks + 1] = chunk end
                return true
            end)
            local events = {
                "data: " .. json.encode({ choices = {{ delta = { reasoning = message.reasoning,
                    reasoning_details = message.reasoning_details } }} }) .. "\n\n",
                'data: {"choices":[{"delta":{"content":"Answer"},"finish_reason":"stop"}]}\n\n',
                "data: [DONE]\n\n"
            }
            local index = 0
            compat_generate._client = { ENDPOINTS = { CHAT = "chat" },
                process_stream = compat_client.process_stream,
                request = function() return { stream = { read = function()
                    index = index + 1
                    return events[index]
                end } } end }
            local streamed, err = compat_generate.handler({ model = "fixture",
                messages = {{ role = "user", content = "Hi" }},
                stream = { reply_to = "fixture", topic = "fixture" } })
            test.is_nil(err)
            test.eq(direct.metadata.thinking, "Summary")
            test.eq(direct.metadata.thinking_kind, "summary")
            test.eq(streamed.metadata.thinking, direct.metadata.thinking)
            test.eq(streamed.metadata.thinking_kind, direct.metadata.thinking_kind)
            test.eq(#chunks, 1)
            test.eq(chunks[1].content, direct.metadata.thinking)
            test.eq(chunks[1].kind, direct.metadata.thinking_kind)
        end)

        it("requires a declared Google thinking capability", function()
            for _, accepts in ipairs({ {}, { thinking = "adaptive" } }) do
                local options, err = google.map_options({ thinking_display = "summarized" }, accepts)
                test.is_nil(err)
                if accepts.thinking then
                    test.is_true(options.thinkingConfig.includeThoughts)
                else
                    test.is_nil(options.thinkingConfig)
                end
            end
        end)

        it("omits Google includeThoughts when thinking is explicitly none", function()
            for _, display in ipairs({ "summarized", "omitted" }) do
                local options, err = google.map_options({ thinking_display = display }, { thinking = "none" })
                test.is_nil(err)
                test.is_nil(options.thinkingConfig)
            end
        end)

        it("omits OpenAI reasoning options for a non-reasoning route", function()
            for _, display in ipairs({ "summarized", "omitted" }) do
                local options, err = openai.map_options({ thinking_display = display, thinking_effort = 50 },
                    { thinking = "none" })
                test.is_nil(err)
                test.is_nil(options.reasoning)
            end
        end)

        it("removes Bedrock display from thinking that cannot carry it", function()
            for _, mode in ipairs({ "disabled", "between_tools" }) do
                for _, display in ipairs({ "summarized", "omitted", "updates" }) do
                    local payload = { additionalModelRequestFields = { thinking = { type = mode, display = display } } }
                    test.is_nil(bedrock.bind_thinking(payload))
                    test.is_nil(payload.additionalModelRequestFields.thinking.display)
                    test.is_nil(payload.additionalModelRequestFields.anthropic_beta)
                end
            end
        end)

        it("returns a controlled Bedrock error when updates beta names are not a list", function()
            local payload = { additionalModelRequestFields = {
                thinking = { type = "adaptive", display = "updates" }, anthropic_beta = "existing"
            } }
            local ok, err = pcall(bedrock.bind_thinking, payload)
            test.is_true(ok)
            test.eq(err, "additionalModelRequestFields.anthropic_beta must be a list of beta names")
            test.eq(payload.additionalModelRequestFields.anthropic_beta, "existing")
        end)
    end)
end

return test.run_cases(define_tests)
