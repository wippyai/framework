local test = require("test")
local json = require("json")
local display = require("thinking_display")
local claude = require("claude_mapper")
local bedrock = require("bedrock_mapper")
local openai = require("openai_mapper")
local compat = require("compat_mapper")
local google = require("google_mapper")
local google_client = require("google_client")
local openai_client = require("openai_client")
local claude_client = require("claude_client")
local bedrock_client = require("bedrock_client")
local compat_client = require("compat_client")
local handlers = {
    claude = require("claude_generate"), bedrock = require("bedrock_generate"),
    openai = require("openai_generate"), openai_compat = require("compat_generate"),
    google = require("google_generate")
}

local BETA = "thinking-display-updates-2026-08-18"
local SIGNED = { type = "thinking", thinking = "Checking. ", signature = "signed" }
local OPAQUE = { type = "thinking", thinking = "", signature = "encrypted" }
local REDACTED = { type = "redacted_thinking", data = "opaque" }
local function google_reply()
    return json.decode([[{"status_code":200,"candidates":[{"content":{"parts":[
        {"thought":true,"text":"Checking. "},{"text":"Answer"}]},"finishReason":"STOP"}]}]])
end
local function openai_reply()
    return json.decode([[{"status":"completed","output":[
        {"type":"reasoning","summary":[{"type":"summary_text","text":"Checking. "}]},
        {"type":"message","role":"assistant","content":[{"type":"output_text","text":"Answer"}]}]}]])
end
local function compat_reply()
    return json.decode([[{"choices":[{"message":{"content":"Answer","reasoning_content":"Checking. "},"finish_reason":"stop"}]}]])
end
local function fake_stream(chunks)
    local index = 0
    return { read = function() index = index + 1; return chunks[index] end }
end

-- Converse eventstream frames use zero CRCs, as in the Bedrock client fixtures.
local function bedrock_event(name, body)
    local headers = ""
    for _, pair in ipairs({ { ":event-type", name }, { ":content-type", "application/json" }, { ":message-type", "event" } }) do
        headers = headers .. string.char(#pair[1]) .. pair[1] .. string.char(7) .. string.pack(">I2", #pair[2]) .. pair[2]
    end
    local payload = json.encode(body)
    return string.pack(">I4I4I4", 16 + #headers + #payload, #headers, 0) .. headers .. payload .. string.pack(">I4", 0)
end

local function define_tests()
    describe("Thinking display contract", function()
        local saved_logger, warnings, saved_handlers, saved_google_http
        before_each(function()
            saved_handlers = {}
            for name, handler in pairs(handlers) do
                saved_handlers[name] = { client = handler._client, output = handler._output,
                    contract = handler._contract, ctx = handler._ctx }
            end
            saved_google_http = google_client._http_client
            warnings = {}
            saved_logger = display._logger
            display._logger = { named = function() return { warn = function(_, message)
                warnings[#warnings + 1] = message
            end } end }
        end)
        after_each(function()
            display._logger = saved_logger
            google_client._http_client = saved_google_http
            for name, saved in pairs(saved_handlers) do
                handlers[name]._client, handlers[name]._output = saved.client, saved.output
                handlers[name]._contract, handlers[name]._ctx = saved.contract, saved.ctx
            end
        end)

        for _, provider in ipairs({ "claude", "bedrock" }) do
            for _, mode in ipairs({ "unset", "summarized", "omitted", "updates" }) do
                it("streams " .. provider .. " chunk kinds with " .. mode .. " display", function()
                    local chunks, source = {}, {}
                    mock("process.send", function(_, _, chunk)
                        if chunk.type == "thinking" then chunks[#chunks + 1] = chunk end
                        return true
                    end)
                    if provider == "claude" then
                        source = {
                            'event: content_block_start\ndata: {"index":0,"content_block":{"type":"thinking","thinking":""}}\n\n',
                            'event: content_block_delta\ndata: {"index":0,"delta":{"type":"thinking_delta","thinking":""}}\n\n',
                            'event: content_block_delta\ndata: {"index":0,"delta":{"type":"thinking_delta","thinking":"Checking. "}}\n\n',
                            'event: content_block_delta\ndata: {"index":0,"delta":{"type":"signature_delta","signature":"signed"}}\n\n',
                            'event: content_block_start\ndata: {"index":1,"content_block":{"type":"redacted_thinking","data":"opaque"}}\n\n',
                            'event: content_block_delta\ndata: {"index":2,"delta":{"type":"text_delta","text":"Answer"}}\n\n',
                            'event: message_stop\ndata: {}\n\n'
                        }
                    else
                        for _, text in ipairs({ "", "Checking. " }) do
                            source[#source + 1] = bedrock_event("contentBlockDelta", {
                                contentBlockIndex = 0, delta = { reasoningContent = { text = text } }
                            })
                        end
                        source[#source + 1] = bedrock_event("contentBlockDelta", {
                            contentBlockIndex = 0, delta = { reasoningContent = { signature = "signed" } }
                        })
                        source[#source + 1] = bedrock_event("contentBlockDelta", {
                            contentBlockIndex = 1, delta = { reasoningContent = { redactedContent = "b3BhcXVl" } }
                        })
                        source[#source + 1] = bedrock_event("contentBlockStop", { contentBlockIndex = 1 })
                        source[#source + 1] = bedrock_event("contentBlockDelta", {
                            contentBlockIndex = 2, delta = { text = "Answer" }
                        })
                        source[#source + 1] = bedrock_event("messageStop", { stopReason = "end_turn" })
                    end
                    local handler = handlers[provider]
                    local function request() return { stream = fake_stream(source) } end
                    handler._client = {
                        ENDPOINTS = { MESSAGES = "messages" }, request = request, converse_stream = request,
                        process_stream = claude_client.process_stream,
                        process_converse_stream = bedrock_client.process_converse_stream
                    }
                    local response, err = handler.handler({ model = "fixture", messages = {{ role = "user", content = "Hi" }},
                        accepts = { thinking = "adaptive" }, options = {
                            thinking_effort = 50, thinking_display = mode ~= "unset" and mode or nil
                        },
                        stream = { reply_to = "fixture", topic = "fixture" } })
                    test.is_nil(err)
                    test.eq(response.result.content, "Answer")
                    test.eq(#chunks, 2)
                    test.eq(chunks[1].content, "")
                    test.eq(chunks[1].kind, mode ~= "updates" and "summary" or nil)
                    test.eq(chunks[2].content, "Checking. ")
                    test.eq(chunks[2].kind, mode == "updates" and "progress" or "summary")
                    test.eq(response.metadata.thinking_kind, mode == "updates" and "progress" or "summary")
                    test.is_nil(chunks[2].signature)
                    test.is_nil(chunks[2].state)
                end)
            end
        end

        for _, field in ipairs({ "reasoning", "reasoning_content" }) do
            it("streams compatible " .. field .. " chunk kind as text", function()
                local chunks = {}
                mock("process.send", function(_, _, chunk)
                    if chunk.type == "thinking" then chunks[#chunks + 1] = chunk end
                    return true
                end)
                handlers.openai_compat._client = { ENDPOINTS = { CHAT = "chat" },
                    process_stream = compat_client.process_stream,
                    request = function() return { stream = fake_stream({
                        'data: {"choices":[{"delta":{"' .. field .. '":"Checking. "}}]}\n\n',
                        'data: {"choices":[{"delta":{"content":"Answer"},"finish_reason":"stop"}]}\n\n',
                        'data: [DONE]\n\n'
                    }) } end }
                local response, err = handlers.openai_compat.handler({ model = "fixture",
                    messages = {{ role = "user", content = "Hi" }}, stream = { reply_to = "fixture", topic = "fixture" } })
                test.is_nil(err)
                test.eq(response.result.content, "Answer")
                test.eq(#chunks, 1)
                test.eq(chunks[1].content, "Checking. ")
                test.eq(chunks[1].kind, "text")
            end)
        end

        it("streams compatible reasoning_details summary as summary and stores the same kind", function()
            local chunks = {}
            mock("process.send", function(_, _, chunk)
                if chunk.type == "thinking" then chunks[#chunks + 1] = chunk end
                return true
            end)
            handlers.openai_compat._client = { ENDPOINTS = { CHAT = "chat" },
                process_stream = compat_client.process_stream,
                request = function() return { stream = fake_stream({
                    'data: {"choices":[{"delta":{"reasoning":"Checking. ","reasoning_details":[{"type":"reasoning.summary","summary":"Checking. "}]}}]}\n\n',
                    'data: {"choices":[{"delta":{"content":"Answer"},"finish_reason":"stop"}]}\n\n',
                    'data: [DONE]\n\n'
                }) } end }
            local response, err = handlers.openai_compat.handler({ model = "fixture",
                messages = {{ role = "user", content = "Hi" }}, stream = { reply_to = "fixture", topic = "fixture" } })
            test.is_nil(err)
            test.eq(response.result.content, "Answer")
            test.eq(#chunks, 1)
            test.eq(chunks[1].content, "Checking. ")
            test.eq(chunks[1].kind, "summary")
            test.eq(response.metadata.thinking, "Checking. ")
            test.eq(response.metadata.thinking_kind, "summary")
        end)

        -- Request captures use the same recorded replies for every requested display.
        -- A display request alone must never create readable output.
        for _, provider in ipairs({ "claude", "bedrock", "openai", "openai_compat", "google" }) do
            for _, streaming in ipairs({ false, true }) do
                for _, value in ipairs({ "unset", "summarized", "omitted", "updates", "unknown" }) do
                    it("maps " .. provider .. " " .. value .. (streaming and " stream" or " non-stream"), function()
                        local handler = handlers[provider]
                        local saved = { client = handler._client, output = handler._output,
                            contract = handler._contract, ctx = handler._ctx }
                        local sent, chunks = {}, {}
                        handler._output = { streamer = function() return {
                            buffer_content = function() end, flush = function() end,
                            send_thinking = function(_, text) chunks[#chunks + 1] = { type = "thinking", content = text } end
                        } end }
                        local function request(_, payload, options)
                            sent.payload, sent.options = payload, options
                            if streaming then return { metadata = {} } end
                            if provider == "claude" then
                                return { content = { SIGNED, { type = "text", text = "Answer" } }, stop_reason = "end_turn" }
                            elseif provider == "bedrock" then
                                return { output = { message = { content = {
                                    { reasoningContent = { reasoningText = { text = SIGNED.thinking, signature = SIGNED.signature } } },
                                    { text = "Answer" }
                                } } }, stopReason = "end_turn" }
                            elseif provider == "openai" then return openai_reply()
                            else return compat_reply() end
                        end
                        local function stream(_, callbacks)
                            callbacks.on_content("Answer")
                            local result = { content = "Answer", tool_calls = {}, thinking = { SIGNED },
                                reasoning = "Checking. ", response = openai_reply(), finish_reason = "end_turn", status = "completed" }
                            if callbacks.on_thinking then callbacks.on_thinking(SIGNED.thinking) end
                            if callbacks.on_reasoning then callbacks.on_reasoning(SIGNED.thinking) end
                            callbacks.on_done(result)
                            return "Answer", nil, result
                        end
                        handler._client = { ENDPOINTS = { MESSAGES = "messages", RESPONSES = "responses", CHAT = "chat" },
                            request = request, converse = request, converse_stream = request,
                            process_stream = stream, process_converse_stream = stream }
                        if provider == "google" then
                            local binding = { request = function(_, args)
                                sent.payload, sent.options = args.payload, args.options
                                sent.endpoint = args.endpoint_path
                                return google_reply()
                            end }
                            handler._ctx = { all = function() return {} end, get = function() return "fixture" end }
                            handler._contract = { get = function() return {
                                with_context = function(self) return self end, open = function() return binding end
                            } end }
                        end
                        local response, err = handler.handler({ model = "fixture", messages = {{ role = "user", content = "Hi" }},
                            accepts = { thinking = "adaptive" }, options = {
                                thinking_effort = 50, thinking_display = value ~= "unset" and value or nil
                            }, stream = streaming and { reply_to = "fixture", topic = "fixture" } or nil })
                        handler._client, handler._output = saved.client, saved.output
                        handler._contract, handler._ctx = saved.contract, saved.ctx
                        test.is_nil(err)
                        test.not_nil(response)
                        local valid = value == "summarized" or value == "omitted" or value == "updates"
                        local warns = value == "unknown" or valid and provider == "openai_compat"
                            or value == "updates" and (provider == "openai" or provider == "google")
                        test.eq(#warnings, warns and 1 or 0)
                        if provider == "claude" then
                            test.eq(sent.payload.thinking.display, valid and value or nil)
                            test.eq(sent.options.beta_features and sent.options.beta_features[1], value == "updates" and BETA or nil)
                        elseif provider == "bedrock" then
                            local fields = sent.payload.additionalModelRequestFields
                            test.eq(fields.thinking.display, valid and value or nil)
                            test.eq(fields.anthropic_beta and fields.anthropic_beta[1], value == "updates" and BETA or nil)
                        elseif provider == "openai" then
                            test.eq(sent.payload.reasoning.summary, (value == "summarized" or value == "updates") and "auto" or nil)
                            test.not_nil(sent.payload.reasoning.effort)
                        elseif provider == "google" then
                            local config = sent.payload.generationConfig and sent.payload.generationConfig.thinkingConfig
                            if valid then test.eq(config.includeThoughts, value ~= "omitted") else test.is_nil(config) end
                            test.eq(sent.endpoint, streaming and "streamGenerateContent" or "generateContent")
                        else
                            test.is_nil(sent.payload.thinking_display)
                            test.is_nil(sent.payload.reasoning)
                        end
                        test.eq(response.result.content, "Answer")
                        test.eq(response.metadata.thinking, "Checking. ")
                        local kind = provider == "openai_compat" and "text" or "summary"
                        if (provider == "claude" or provider == "bedrock") and value == "updates" then kind = "progress" end
                        test.eq(response.metadata.thinking_kind, kind)
                        for _, chunk in ipairs(chunks) do
                            test.eq(chunk.type, "thinking")
                            test.eq(chunk.content, "Checking. ")
                            test.is_nil(chunk.state)
                        end
                    end)
                end
            end
        end

        it("never adds display or its beta to disabled thinking", function()
            for _, value in ipairs({ "summarized", "omitted", "updates" }) do
                local options = claude.map_options({ thinking_display = value }, { thinking = "none" })
                test.is_nil(options.thinking)
                for _, mode in ipairs({ "disabled", "between_tools" }) do
                    local payload = { thinking = { type = mode, display = value } }
                    test.is_nil(claude.bind_thinking(payload))
                    test.is_nil(payload.thinking.display)
                end
                local _, fields = bedrock.map_options({ thinking_display = value }, { thinking = "none" })
                test.is_nil(fields.thinking)
            end
        end)

        it("normalizes signed Claude and Bedrock capture without changing replay blocks", function()
            for _, mode in ipairs({ "summarized", "omitted", "updates" }) do
                for _, case in ipairs({
                    { blocks = {}, kind = "none", text = "" },
                    { blocks = {{ type = "thinking", thinking = "" }}, kind = "none", text = "" },
                    { blocks = { OPAQUE, REDACTED }, kind = "withheld", text = "" },
                    { blocks = { SIGNED, REDACTED }, kind = mode == "updates" and "progress" or "summary", text = SIGNED.thinking }
                }) do
                    local encoded = json.encode(case.blocks)
                    for _, mapper in ipairs({ claude, bedrock }) do
                        local response = mapper.format_streaming_response({ thinking = case.blocks }, {}, nil, "end_turn", nil, mode)
                        test.eq(response.metadata.thinking, case.text)
                        test.eq(response.metadata.thinking_kind, case.kind)
                        test.eq(json.encode(case.blocks), encoded)
                        test.eq(response.metadata.thinking_blocks, case.blocks)
                    end
                    local response = claude.format_success_response({ content = case.blocks }, "fixture", {}, mode)
                    test.eq(response.metadata.thinking_kind, case.kind)
                    local content = {}
                    for _, block in ipairs(case.blocks) do
                        if block.type == "thinking" then
                            content[#content + 1] = { reasoningContent = { reasoningText = {
                                text = block.thinking, signature = block.signature
                            } } }
                        else
                            content[#content + 1] = { reasoningContent = { redactedContent = block.data } }
                        end
                    end
                    local converse = bedrock.format_success_response({ output = { message = { content = content } } }, {}, mode)
                    test.eq(converse.metadata.thinking, case.text)
                    test.eq(converse.metadata.thinking_kind, case.kind)
                end
            end
        end)

        it("normalizes mixed Responses text before summary and preserves encrypted evidence", function()
            for _, case in ipairs({
                { items = {}, text = "", kind = "none" },
                { items = {{ type = "reasoning", summary = {} }}, text = "", kind = "none" },
                { items = {{ type = "reasoning", encrypted_content = "opaque" }}, text = "", kind = "withheld" },
                { items = {{ type = "reasoning", encrypted_content = "opaque", summary = {{type = "summary_text", text = "S"}} }}, text = "S", kind = "summary" },
                { items = {{ type = "reasoning", summary = {{type = "summary_text", text = "S"}}, content = {{type = "reasoning_text", text = "T"}} }}, text = "ST", kind = "text" }
            }) do
                local response = openai.map_success_response({ output = case.items, status = "completed" })
                test.eq(response.metadata.thinking, case.text)
                test.eq(response.metadata.thinking_kind, case.kind)
            end
        end)

        it("normalizes compatible reasoning aliases and encrypted details", function()
            for _, field in ipairs({ "reasoning", "reasoning_content" }) do
                local reply = compat_reply()
                reply.choices[1].message.reasoning_content = nil
                reply.choices[1].message[field] = "Reasoning"
                local response = compat.map_success_response(reply, {})
                test.eq(response.metadata.thinking, "Reasoning")
                test.eq(response.metadata.thinking_kind, "text")
            end
            for _, case in ipairs({
                { details = {}, text = "", kind = "none" },
                { details = {{ type = "reasoning.encrypted", data = "opaque" }}, text = "", kind = "withheld" },
                { details = {{ type = "reasoning.summary", summary = "Summary" }}, text = "Summary", kind = "summary" }
            }) do
                local metadata = {}
                compat.map_thinking(metadata, case.details)
                test.eq(metadata.thinking, case.text)
                test.eq(metadata.thinking_kind, case.kind)
                test.eq(metadata.reasoning_details, case.details)
            end
            local metadata = { thinking = "Unverified metadata" }
            compat.map_thinking(metadata, nil, nil)
            test.eq(metadata.thinking, "")
            test.eq(metadata.thinking_kind, "none")
            local mixed = compat_reply()
            mixed.choices[1].message.reasoning_details = {{ type = "reasoning.summary", summary = "Summary" }}
            test.eq(compat.map_success_response(mixed, {}).metadata.thinking_kind, "summary")
        end)

        it("filters Google thought parts from the non-stream answer", function()
            local response = google.map_success_response(google_reply())
            test.eq(response.result.content, "Answer")
            test.eq(response.metadata.thinking, "Checking. ")
            test.eq(response.metadata.thinking_kind, "summary")
        end)

        it("retains Google thinking through HTTP stream reconstruction", function()
            local chunks = {}
            mock("process.send", function(_, _, chunk) chunks[#chunks + 1] = chunk; return true end)
            google_client._http_client = { post = function()
                return { status_code = 200, stream = fake_stream({
                    'data: {"candidates":[{"content":{"parts":[{"thought":true,"text":"Checking. "},{"text":"Answer"}]},"finishReason":"STOP"}]}\n\n'
                }) }
            end }
            local raw, err = google_client.request("POST", "https://fixture.invalid", {
                headers = {}, body = "{}", stream = true, stream_reply_to = "fixture", stream_topic = "fixture"
            })
            test.is_nil(err)
            local response = google.map_success_response(raw)
            test.eq(response.result.content, "Answer")
            test.eq(response.metadata.thinking, "Checking. ")
            test.eq(response.metadata.thinking_kind, "summary")
            test.eq(chunks[1].type, "thinking")
            test.eq(chunks[1].content, "Checking. ")
            test.eq(chunks[1].kind, "summary")
            test.is_nil(chunks[1].state)
        end)

        it("retains Responses reasoning deltas when terminal output omits reasoning", function()
            for _, kind in ipairs({ "summary", "text" }) do
                local name = kind == "summary" and "reasoning_summary_text" or "reasoning_text"
                local chunks = {}
                local handler = handlers.openai
                mock("process.send", function(_, _, chunk)
                    if chunk.type == "thinking" then chunks[#chunks + 1] = chunk end
                    return true
                end)
                handler._client = { ENDPOINTS = { RESPONSES = "responses" },
                    process_stream = openai_client.process_stream,
                    request = function() return { stream = fake_stream({
                        'data: {"type":"response.' .. name .. '.delta","delta":"Checking. "}\n\n',
                        'data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Answer"}]}]}}\n\n'
                    }) } end }
                local response, err = handler.handler({ model = "fixture", messages = {{ role = "user", content = "Hi" }},
                    stream = { reply_to = "fixture", topic = "fixture" } })
                test.is_nil(err)
                test.eq(response.result.content, "Answer")
                test.eq(response.metadata.thinking, "Checking. ")
                test.eq(response.metadata.thinking_kind, kind)
                test.eq(#chunks, 1)
                test.eq(chunks[1].content, "Checking. ")
                test.eq(chunks[1].kind, kind)
            end
        end)

        it("filters and retains Google thoughts at every stream transport split", function()
            local data = 'data: {"candidates":[{"content":{"parts":[{"thought":true,"text":"Checking. "},{"text":"Answer"}]},"finishReason":"STOP"}]}\n\n'
            for split = 1, #data - 1 do
                local thoughts, answer = {}, {}
                local content, err, result = google_client.process_stream({ stream = fake_stream({ data:sub(1, split), data:sub(split + 1) }) }, {
                    on_thinking = function(text: string): nil thoughts[#thoughts + 1] = text; return nil end,
                    on_content = function(text: string): nil answer[#answer + 1] = text; return nil end
                })
                test.is_nil(err)
                test.eq(content, "Answer")
                test.eq(table.concat(answer), "Answer")
                test.eq(table.concat(thoughts), "Checking. ")
                test.eq(result.metadata.thinking, "Checking. ")
                test.eq(result.metadata.thinking_kind, "summary")
            end
        end)

        it("maps budget thinking display and merges Bedrock updates betas once", function()
            for _, value in ipairs({ "summarized", "omitted", "updates" }) do
                local options = { thinking_display = value, thinking_effort = 50 }
                local mapped = claude.map_options(options, { thinking = "budget" })
                test.eq(mapped.thinking.type, "enabled")
                test.eq(mapped.thinking.display, value)
                local _, fields = bedrock.map_options(options, { thinking = "budget" })
                test.eq(fields.thinking.type, "enabled")
                test.eq(fields.thinking.display, value)
                fields.anthropic_beta = { "existing", BETA }
                local payload = { additionalModelRequestFields = fields }
                test.is_nil(bedrock.bind_thinking(payload))
                test.is_nil(bedrock.bind_thinking(payload))
                test.eq(#fields.anthropic_beta, 2)
                test.eq(fields.anthropic_beta[1], "existing")
                test.eq(fields.anthropic_beta[2], BETA)
            end
        end)

        it("uses text for invalid readable kinds and requires withholding evidence", function()
            local metadata = {}
            display.capture(metadata, "Readable", "unknown", true)
            test.eq(metadata.thinking_kind, "text")
            display.capture(metadata, "", "progress", false)
            test.eq(metadata.thinking_kind, "none")
            display.capture(metadata, "", nil, true)
            test.eq(metadata.thinking_kind, "withheld")
        end)
    end)
end

return test.run_cases(define_tests)
