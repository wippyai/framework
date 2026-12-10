local test = require("test")
local attention_context_tool = require("attention_context_tool")

local function define_tests()
    test.describe("Attention context refusal", function()
        local reply
        local unlistened

        test.before_each(function()
            reply = {
                schema = "wippy.attention.session-control.v1",
                request_id = "context-call-1",
                session_id = "session-1",
                error = "ATTENTION_CONTEXT_UNAVAILABLE",
                reason = "unavailable",
                forced_reason = "config_off",
            }
            unlistened = false
            attention_context_tool._ctx = { all = function()
                return {
                    call_id = "context-call-1",
                    attention_context_runtime = {
                        session_id = "session-1",
                        controller_pid = "controller-1",
                        agent_id = "agent-1",
                        capability = "test-capability",
                    },
                }
            end }
            local result_channel = channel.new(1)
            local reply_topic
            test.mock("process.listen", function(topic)
                reply_topic = topic
                return result_channel
            end)
            test.mock("process.send", function(pid, topic, request)
                test.eq(pid, "controller-1")
                test.eq(topic, "session_attention_context_request")
                test.eq(request.reply_topic, reply_topic)
                result_channel:send({
                    topic = function() return reply_topic end,
                    from = function() return "controller-1" end,
                    payload = function()
                        return { data = function() return reply end }
                    end,
                })
                return true
            end)
            test.mock("process.unlisten", function(listener)
                test.eq(listener, result_channel)
                unlistened = true
            end)
        end)

        test.after_each(function()
            attention_context_tool._ctx = nil
        end)

        local function expect_rejection(detail)
            local result, err = attention_context_tool.set({ enabled = true })
            test.is_nil(result)
            test.eq(err, "Attention context update rejected: ATTENTION_CONTEXT_UNAVAILABLE" .. detail)
            test.is_true(unlistened)
        end

        for _, reason in ipairs({ "disconnected", "config_off", "actions_off", "capture_off" }) do
            test.it("preserves unavailable and " .. reason .. " after forced loss", function()
                reply.forced_reason = reason
                expect_rejection(": unavailable (" .. reason .. ")")
            end)
        end

        test.it("does not echo an unknown reason", function()
            reply.reason = "untrusted reason text"
            expect_rejection("")
        end)

        test.it("does not echo an unknown forced reason", function()
            reply.forced_reason = "untrusted forced reason text"
            expect_rejection(": unavailable")
        end)

        test.it("does not echo a non-string forced reason", function()
            reply.forced_reason = { "config_off" }
            expect_rejection(": unavailable")
        end)

        test.it("keeps errors without reason fields unchanged", function()
            reply.reason = nil
            reply.forced_reason = nil
            expect_rejection("")
        end)

        test.it("uses fallback text for an empty rejection error", function()
            reply.error = ""
            local result, err = attention_context_tool.set({ enabled = true })
            test.is_nil(result)
            test.eq(err, "Attention context update rejected: the user interface did not say why: unavailable (config_off)")
            test.is_true(unlistened)
        end)

        test.it("uses fallback text for a non-string rejection error", function()
            for _, value in ipairs({ 42, false, { "unavailable" } }) do
                reply.error = value
                local result, err = attention_context_tool.set({ enabled = true })
                test.is_nil(result)
                test.eq(err, "Attention context update rejected: the user interface did not say why: unavailable (config_off)")
                test.is_true(unlistened)
            end
        end)
    end)
end

return { run_tests = test.run_cases(define_tests) }
