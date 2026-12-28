local test = require("test")
local json = require("json")
local time = require("time")
local transport = require("transport")
local tool_arguments = require("tool_arguments")

local compat_client = require("compat_client")
local compat_generate = require("compat_generate")
local openai_client = require("openai_client")
local claude_client = require("claude_client")
local google_client = require("google_client")
local bedrock_client = require("bedrock_client")

local function now_ms(): number
    return time.now():unix_nano() / 1e6
end

local function stream_of(chunks: {string})
    local idx = 0
    return {
        read = function()
            idx = idx + 1
            return chunks[idx]
        end
    }
end

-- Eventstream frame with zeroed CRCs (client does not verify CRCs).
local function bedrock_event(event_type: string, body: any): string
    local function header(name: string, value: string): string
        return string.char(#name) .. name .. string.char(7) .. string.pack(">I2", #value) .. value
    end
    local headers = header(":event-type", event_type) .. header(":content-type", "application/json")
        .. header(":message-type", "event")
    local payload = json.encode(body)
    return string.pack(">I4I4I4", 12 + #headers + #payload + 4, #headers, 0) .. headers .. payload .. string.pack(">I4", 0)
end

local function define_tests()
    describe("transport.read_sse", function()
        it("parses events across every byte split of LF, CRLF, and lone CR delimiters", function()
            for _, nl in ipairs({ "\n", "\r\n", "\r" }) do
                local wire = ": keepalive" .. nl
                    .. "event: delta" .. nl
                    .. "data: {\"a\":1}" .. nl .. nl
                    .. "event:done" .. nl
                    .. "data:line1" .. nl
                    .. "data: line2" .. nl .. nl
                for split = 1, #wire - 1 do
                    local events: {any} = {}
                    local ok, err = transport.read_sse(stream_of({
                        wire:sub(1, split),
                        wire:sub(split + 1)
                    }), function(ev, data)
                        events[#events + 1] = { event = ev, data = data }
                        return false, nil
                    end)
                    test.is_true(ok)
                    test.is_nil(err)
                    test.eq(#events, 2)
                    test.eq(events[1].event, "delta")
                    test.eq(events[1].data, '{"a":1}')
                    test.eq(events[2].event, "done")
                    test.eq(events[2].data, "line1\nline2")
                end
            end
        end)

        it("stops reading immediately when callback requests stop", function()
            local reads = 0
            local stream = {
                read = function()
                    reads = reads + 1
                    if reads == 1 then
                        return 'data: {"stop":true}\n\n'
                    end
                    error("must not read past stop")
                end
            }
            local seen = 0
            local ok, err = transport.read_sse(stream, function(_ev, _data)
                seen = seen + 1
                return true, nil
            end)
            test.is_true(ok)
            test.is_nil(err)
            test.eq(reads, 1)
            test.eq(seen, 1)
        end)
    end)

    describe("tool_arguments.encode", function()
        it("preserves valid JSON object strings verbatim and safely wraps invalid or non-object values", function()
            test.eq(tool_arguments.encode(nil), "{}")
            test.eq(tool_arguments.encode({}), "{}")
            test.eq(tool_arguments.encode("{}"), "{}")
            test.eq(tool_arguments.encode('{"a":1,"b":null}'), '{"a":1,"b":null}')
            test.eq(tool_arguments.encode('  {"spaced": true}  '), '  {"spaced": true}  ')

            local encoded_table = tool_arguments.encode({ path = "/tmp/a" })
            local decoded_table, err_t = json.decode(encoded_table)
            test.is_nil(err_t)
            test.eq(decoded_table.path, "/tmp/a")

            for _, bad in ipairs({
                '{"path":"/tmp/foo","content":"truncated',
                "",
                "   ",
                "[1, 2, 3]",
                '"scalar string"',
                "123",
                "true",
                "null",
                '{"a":1} trailing',
                '{"a":1} {"b":2}',
                '{"a":1},{"b":2}'
            }) do
                local out = tool_arguments.encode(bad)
                local decoded, parse_err = json.decode(out)
                test.is_nil(parse_err)
                test.is_table(decoded)
                test.eq(decoded._raw_arguments, bad)
            end

            local num_out = tool_arguments.encode(42)
            local num_decoded, num_err = json.decode(num_out)
            test.is_nil(num_err)
            test.eq(num_decoded._raw_arguments, 42)
        end)
    end)

    describe("OpenAI-compatible streaming tool-call correctness", function()
        it("accumulates same-index multi-delta MTP final chunks before emitting on finish_reason", function()
            local prefix = '{"path":"/tmp/app.lua","content":"local x = \\"hello\\"; return x'
            local chunks = {
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_mtp","type":"function","function":{"name":"write_file","arguments":""}}]}}]}\n\n',
                "data: " .. json.encode({
                    choices = {{ delta = { tool_calls = {{ index = 0, ["function"] = { arguments = prefix } }} } }}
                }) .. "\n\n",
                -- Exact vLLM MTP speculative decoding final chunk: two deltas for index 0
                -- (`"` and `}`) in the same SSE chunk with finish_reason="tool_calls".
                "data: " .. json.encode({
                    choices = {{
                        delta = {
                            tool_calls = {
                                { index = 0, ["function"] = { arguments = '"' } },
                                { index = 0, ["function"] = { arguments = '}' } }
                            }
                        },
                        finish_reason = "tool_calls"
                    }}
                }) .. "\n\n",
                "data: [DONE]\n\n"
            }

            local emitted: {any} = {}
            local _, err, result = compat_client.process_stream({ stream = stream_of(chunks), metadata = {} }, {
                on_tool_call = function(tc) emitted[#emitted + 1] = tc end
            })

            test.is_nil(err)
            test.eq(result.finish_reason, "tool_calls")
            test.eq(#emitted, 1)
            test.eq(emitted[1].id, "call_mtp")
            test.eq(emitted[1].name, "write_file")
            test.eq(emitted[1].arguments, prefix .. '"}')
            local parsed, parse_err = json.decode(emitted[1].arguments)
            test.is_nil(parse_err)
            test.eq(parsed.path, "/tmp/app.lua")
            test.eq(parsed.content, 'local x = "hello"; return x')
        end)

        it("end-to-end compat_generate decodes MTP multi-delta tool calls without truncation", function()
            local saved_ctx = compat_generate._client._ctx
            local saved_env = compat_generate._client._env
            local saved_http = compat_generate._client._http_client
            local sent_chunks: {any} = {}
            mock("process.send", function(_pid, _topic, chunk)
                sent_chunks[#sent_chunks + 1] = chunk
                return true
            end)

            local events = {
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_e2e","type":"function","function":{"name":"write_file","arguments":"{\\"file\\":\\"a.lua"}}]}}]}\n\n',
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\""}},{"index":0,"function":{"arguments":"}"}}]},"finish_reason":"tool_calls"}]}\n\n',
                'data: [DONE]\n\n'
            }
            compat_generate._client._ctx = { all = function() return { api_key = "test-key" } end }
            compat_generate._client._env = { get = function() return nil end }
            compat_generate._client._http_client = {
                post = function() return { status_code = 200, headers = {}, stream = stream_of(events) } end
            }

            local response, err = compat_generate.handler({
                model = "test-model",
                messages = {{ role = "user", content = {{ type = "text", text = "write a.lua" }} }},
                tools = {{
                    name = "write_file",
                    description = "Write file",
                    schema = { type = "object", properties = { file = { type = "string" } } }
                }},
                stream = { reply_to = "stream-pid", topic = "stream-topic" }
            })

            compat_generate._client._ctx = saved_ctx
            compat_generate._client._env = saved_env
            compat_generate._client._http_client = saved_http

            test.is_nil(err)
            test.eq(#response.result.tool_calls, 1)
            local tc = response.result.tool_calls[1]
            test.is_nil(tc.arguments_error)
            test.is_nil(tc.raw_arguments)
            test.eq(tc.arguments.file, "a.lua")
        end)

        it("does not emit prematurely when intermediate argument deltas form a valid JSON prefix", function()
            -- Covers cases like a valid JSON scalar/object prefix followed by more deltas.
            local chunks = {
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_pfx","type":"function","function":{"name":"tool","arguments":"\\"hello\\""}}]}}]}\n\n',
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":" trailing"}}]}}]}\n\n',
                'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n',
                'data: [DONE]\n\n'
            }
            local emitted: {any} = {}
            local _, err = compat_client.process_stream({ stream = stream_of(chunks), metadata = {} }, {
                on_tool_call = function(tc) emitted[#emitted + 1] = tc end
            })
            test.is_nil(err)
            test.eq(#emitted, 1)
            test.eq(emitted[1].arguments, '"hello" trailing')

            -- Also verify an initial `{}` followed by additional deltas is not truncated.
            local obj_chunks = {
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_obj","type":"function","function":{"name":"tool","arguments":"{}"}}]}}]}\n\n',
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"/*more*/"}}]}}]}\n\n',
                'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n',
                'data: [DONE]\n\n'
            }
            local obj_emitted: {any} = {}
            local _, err2 = compat_client.process_stream({ stream = stream_of(obj_chunks), metadata = {} }, {
                on_tool_call = function(tc) obj_emitted[#obj_emitted + 1] = tc end
            })
            test.is_nil(err2)
            test.eq(#obj_emitted, 1)
            test.eq(obj_emitted[1].arguments, "{}/*more*/")
        end)

        it("emits parallel tool calls in deterministic index order across finish_reason, [DONE], and EOF", function()
            -- Out-of-order arrival (index 2, index 0, index 1) + empty id/name continuation deltas.
            local base_events = {
                'data: {"choices":[{"delta":{"tool_calls":[{"index":2,"id":"call_2","type":"function","function":{"name":"t2","arguments":"{\\"n\\":2"}}]}}]}\n\n',
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_0","type":"function","function":{"name":"t0","arguments":"{\\"n\\":0"}}]}}]}\n\n',
                'data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_1","type":"function","function":{"name":"t1","arguments":"{\\"n\\":1"}}]}}]}\n\n',
                'data: {"choices":[{"delta":{"tool_calls":[{"index":2,"id":"","function":{"name":"","arguments":"}"}},{"index":0,"function":{"arguments":"}"}},{"index":1,"function":{"arguments":"}"}}]}}]}\n\n'
            }

            local endings = {
                { 'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n', 'data: [DONE]\n\n' },
                { 'data: [DONE]\n\n' },
                { 'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n' } -- EOF without [DONE]
            }

            for _, tail in ipairs(endings) do
                local chunks: {string} = {}
                for _, e in ipairs(base_events) do chunks[#chunks + 1] = e end
                for _, e in ipairs(tail) do chunks[#chunks + 1] = e end

                local emitted: {any} = {}
                local _, err = compat_client.process_stream({ stream = stream_of(chunks), metadata = {} }, {
                    on_tool_call = function(tc) emitted[#emitted + 1] = tc end
                })
                test.is_nil(err)
                test.eq(#emitted, 3)
                test.eq(emitted[1].id, "call_0")
                test.eq(emitted[1].name, "t0")
                test.eq(emitted[1].arguments, '{"n":0}')
                test.eq(emitted[2].id, "call_1")
                test.eq(emitted[2].name, "t1")
                test.eq(emitted[2].arguments, '{"n":1}')
                test.eq(emitted[3].id, "call_2")
                test.eq(emitted[3].name, "t2")
                test.eq(emitted[3].arguments, '{"n":2}')
            end
        end)

        it("distinguishes literal '\"error\":' inside content from real mid-stream error payloads", function()
            local ok_chunks = {
                'data: {"choices":[{"delta":{"content":"Example JSON: {\\"error\\": \\"not a stream error\\"}"}}]}\n\n',
                'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n',
                'data: [DONE]\n\n'
            }
            local content, err = compat_client.process_stream({ stream = stream_of(ok_chunks), metadata = {} }, {})
            test.is_nil(err)
            test.eq(content, 'Example JSON: {"error": "not a stream error"}')

            local err_chunks = {
                'data: {"choices":[{"delta":{"content":"Partial"}}]}\n\n',
                'data: {"error":{"message":"Upstream overloaded","code":"overloaded","type":"server_error"}}\n\n'
            }
            local observed_err: any = nil
            local done_called = false
            local bad_content, bad_err, extra = compat_client.process_stream({ stream = stream_of(err_chunks), metadata = {} }, {
                on_error = function(info) observed_err = info end,
                on_done = function() done_called = true end
            })
            test.is_nil(bad_content)
            test.eq(bad_err, "Upstream overloaded")
            test.is_false(done_called)
            test.eq(observed_err.code, "overloaded")
            test.eq(extra.error.type, "server_error")
        end)

        it("handles split CRLF boundaries and mid-line chunk splits", function()
            local wire = 'data: {"choices":[{"delta":{"content":"Hello "}}]}\r\n\r\n'
                .. 'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"fn","arguments":"{\\"k\\":\\"v\\"}"}}]},"finish_reason":"tool_calls"}]}\r\n\r\n'
                .. 'data: [DONE]\r\n\r\n'
            for _, split in ipairs({ 15, 53, 54, 55, 56, 120, #wire - 3 }) do
                local calls: {any} = {}
                local content, err = compat_client.process_stream({
                    stream = stream_of({ wire:sub(1, split), wire:sub(split + 1) }),
                    metadata = {}
                }, {
                    on_tool_call = function(tc) calls[#calls + 1] = tc end
                })
                test.is_nil(err)
                test.eq(content, "Hello ")
                test.eq(#calls, 1)
                test.eq(calls[1].arguments, '{"k":"v"}')
            end
        end)
    end)

    describe("Cross-driver streaming parser edge cases", function()
        it("openai Responses API emits parallel tool calls in output_index order across split CRLF", function()
            local wire = table.concat({
                'data: {"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc_b","call_id":"call_b","name":"second","arguments":""}}\r\n\r\n',
                'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_a","call_id":"call_a","name":"first","arguments":"{\\"a\\":"}}\r\n\r\n',
                'data: {"type":"response.function_call_arguments.delta","item_id":"fc_b","output_index":1,"delta":"{\\"b\\":2}"}\r\n\r\n',
                'data: {"type":"response.function_call_arguments.delta","item_id":"fc_a","output_index":0,"delta":"1}"}\r\n\r\n',
                'data: {"type":"response.completed","response":{"id":"r_ord","status":"completed","usage":{"input_tokens":2,"output_tokens":3}}}\r\n\r\n'
            })
            local split = math.floor(#wire / 2)
            local emitted: {any} = {}
            local _, err, result = openai_client.process_stream({
                stream = stream_of({ wire:sub(1, split), wire:sub(split + 1) }),
                metadata = {}
            }, {
                on_tool_call = function(tc) emitted[#emitted + 1] = tc end
            })
            test.is_nil(err)
            test.eq(#emitted, 2)
            test.eq(emitted[1].id, "call_a")
            test.eq(emitted[1].arguments, '{"a":1}')
            test.eq(emitted[2].id, "call_b")
            test.eq(emitted[2].arguments, '{"b":2}')
            test.eq(result.tool_calls[1].id, "call_a")
            test.eq(result.tool_calls[2].id, "call_b")
        end)

        it("claude handles split CRLF, comments, no-space event fields, thinking, and tool deltas", function()
            local wire = table.concat({
                ": ping\r\n\r\n",
                'event:message_start\r\ndata: {"type":"message_start","message":{"usage":{"input_tokens":3,"output_tokens":0}}}\r\n\r\n',
                'event: content_block_start\r\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"Init "}}\r\n\r\n',
                'event: content_block_delta\r\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"thought"}}\r\n\r\n',
                'event: content_block_delta\r\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_1"}}\r\n\r\n',
                'event: content_block_delta\r\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"_2"}}\r\n\r\n',
                'event: content_block_stop\r\ndata: {"type":"content_block_stop","index":0}\r\n\r\n',
                'event: content_block_start\r\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"lookup"}}\r\n\r\n',
                'event: content_block_delta\r\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"q\\":\\""}}\r\n\r\n',
                'event: content_block_delta\r\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"ok\\"}"}}\r\n\r\n',
                'event: content_block_stop\r\ndata: {"type":"content_block_stop","index":1}\r\n\r\n',
                'event: message_delta\r\ndata: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}\r\n\r\n',
                'event: message_stop\r\ndata: {"type":"message_stop"}\r\n\r\n'
            })
            local chunks: {string} = {}
            for pos = 1, #wire, 37 do
                chunks[#chunks + 1] = wire:sub(pos, pos + 36)
            end
            local calls: {any} = {}
            local _, err, result = claude_client.process_stream({ stream = stream_of(chunks), metadata = {} }, {
                on_tool_call = function(tc, raw) calls[#calls + 1] = { tc = tc, raw = raw } end
            })
            test.is_nil(err)
            test.eq(result.thinking[1].thinking, "Init thought")
            test.eq(result.thinking[1].signature, "sig_1_2")
            test.eq(#calls, 1)
            test.eq(calls[1].raw, '{"q":"ok"}')
            test.eq(calls[1].tc.arguments.q, "ok")
        end)

        it("bedrock handles split eventstream frames across text, thinking, signature, and tool deltas", function()
            local frames = table.concat({
                bedrock_event("messageStart", { role = "assistant" }),
                bedrock_event("contentBlockDelta", { contentBlockIndex = 0, delta = { reasoningContent = { text = "Step 1. " } } }),
                bedrock_event("contentBlockDelta", { contentBlockIndex = 0, delta = { reasoningContent = { text = "Step 2." } } }),
                bedrock_event("contentBlockDelta", { contentBlockIndex = 0, delta = { reasoningContent = { signature = "sA" } } }),
                bedrock_event("contentBlockDelta", { contentBlockIndex = 0, delta = { reasoningContent = { signature = "sB" } } }),
                bedrock_event("contentBlockStop", { contentBlockIndex = 0 }),
                bedrock_event("contentBlockDelta", { contentBlockIndex = 1, delta = { text = "Hi " } }),
                bedrock_event("contentBlockDelta", { contentBlockIndex = 1, delta = { text = "there" } }),
                bedrock_event("contentBlockStop", { contentBlockIndex = 1 }),
                bedrock_event("contentBlockStart", { contentBlockIndex = 2, start = { toolUse = { toolUseId = "tu_1", name = "run" } } }),
                bedrock_event("contentBlockDelta", { contentBlockIndex = 2, delta = { toolUse = { input = '{"cmd":' } } }),
                bedrock_event("contentBlockDelta", { contentBlockIndex = 2, delta = { toolUse = { input = '"ls"}' } } }),
                bedrock_event("contentBlockStop", { contentBlockIndex = 2 }),
                bedrock_event("messageStop", { stopReason = "tool_use" }),
                bedrock_event("metadata", { usage = { inputTokens = 4, outputTokens = 6 } })
            })
            local chunks: {string} = {}
            for pos = 1, #frames, 29 do
                chunks[#chunks + 1] = frames:sub(pos, pos + 28)
            end
            local calls: {any} = {}
            local content, err, result = bedrock_client.process_converse_stream({ stream = stream_of(chunks), metadata = {} }, {
                on_tool_call = function(tc, raw) calls[#calls + 1] = { tc = tc, raw = raw } end
            })
            test.is_nil(err)
            test.eq(content, "Hi there")
            test.eq(result.thinking[1].thinking, "Step 1. Step 2.")
            test.eq(result.thinking[1].signature, "sAsB")
            test.eq(#calls, 1)
            test.eq(calls[1].raw, '{"cmd":"ls"}')
            test.eq(calls[1].tc.arguments.cmd, "ls")
        end)
    end)

    describe("Linear-time scaling regressions (no O(N^2) blowups)", function()
        -- Threshold is generous enough to avoid CI jitter while still catching
        -- the O(N^2) regex backtracking (>1800ms) and O(N^2) decode/concat blowups.
        local MAX_BUDGET_MS = 500

        local function make_tool_parts(n: number): ({string}, string)
            local parts: {string} = { '{"blob":"' }
            local piece = "abcdefghij0123456789" -- 20 bytes * 2000 ~= 40 KB
            for _ = 1, n do parts[#parts + 1] = piece end
            parts[#parts + 1] = '"}'
            return parts, table.concat(parts)
        end

        it("reconstructs 2000-chunk (~40KB) streaming tool calls in linear time across drivers", function()
            local parts, expected = make_tool_parts(2000)

            -- openai_compat
            local compat_chunks: {string} = {
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"write","arguments":""}}]}}]}\n\n'
            }
            for _, p in ipairs(parts) do
                compat_chunks[#compat_chunks + 1] = "data: " .. json.encode({
                    choices = {{ delta = { tool_calls = {{ index = 0, ["function"] = { arguments = p } }} } }}
                }) .. "\n\n"
            end
            compat_chunks[#compat_chunks + 1] = 'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n'
            compat_chunks[#compat_chunks + 1] = 'data: [DONE]\n\n'

            local got_compat = nil
            local t0 = now_ms()
            local _, err_c = compat_client.process_stream({ stream = stream_of(compat_chunks), metadata = {} }, {
                on_tool_call = function(tc) got_compat = tc.arguments end
            })
            local dt_compat = now_ms() - t0
            test.is_nil(err_c)
            test.eq(got_compat, expected)
            test.is_true(dt_compat < MAX_BUDGET_MS, "openai_compat tool stream took " .. tostring(dt_compat) .. "ms")

            -- openai
            local openai_chunks: {string} = {
                'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"c1","name":"write","arguments":""}}\n\n'
            }
            for _, p in ipairs(parts) do
                openai_chunks[#openai_chunks + 1] = "data: " .. json.encode({
                    type = "response.function_call_arguments.delta", item_id = "fc_1", output_index = 0, delta = p
                }) .. "\n\n"
            end
            openai_chunks[#openai_chunks + 1] = 'data: {"type":"response.completed","response":{"id":"r1","status":"completed","usage":{"input_tokens":1,"output_tokens":1}}}\n\n'

            local got_openai = nil
            t0 = now_ms()
            local _, err_o = openai_client.process_stream({ stream = stream_of(openai_chunks), metadata = {} }, {
                on_tool_call = function(tc) got_openai = tc.arguments end
            })
            local dt_openai = now_ms() - t0
            test.is_nil(err_o)
            test.eq(got_openai, expected)
            test.is_true(dt_openai < MAX_BUDGET_MS, "openai tool stream took " .. tostring(dt_openai) .. "ms")

            -- claude
            local claude_chunks: {string} = {
                'event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":1,"output_tokens":0}}}\n\n',
                'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tu_1","name":"write"}}\n\n'
            }
            for _, p in ipairs(parts) do
                claude_chunks[#claude_chunks + 1] = "event: content_block_delta\ndata: " .. json.encode({
                    type = "content_block_delta", index = 0, delta = { type = "input_json_delta", partial_json = p }
                }) .. "\n\n"
            end
            claude_chunks[#claude_chunks + 1] = 'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n'
            claude_chunks[#claude_chunks + 1] = 'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":1}}\n\n'
            claude_chunks[#claude_chunks + 1] = 'event: message_stop\ndata: {"type":"message_stop"}\n\n'

            local got_claude = nil
            t0 = now_ms()
            local _, err_cl = claude_client.process_stream({ stream = stream_of(claude_chunks), metadata = {} }, {
                on_tool_call = function(_tc, raw) got_claude = raw end
            })
            local dt_claude = now_ms() - t0
            test.is_nil(err_cl)
            test.eq(got_claude, expected)
            test.is_true(dt_claude < MAX_BUDGET_MS, "claude tool stream took " .. tostring(dt_claude) .. "ms")

            -- bedrock
            local bedrock_chunks: {string} = {
                bedrock_event("messageStart", { role = "assistant" }),
                bedrock_event("contentBlockStart", { contentBlockIndex = 0, start = { toolUse = { toolUseId = "tu_1", name = "write" } } })
            }
            for _, p in ipairs(parts) do
                bedrock_chunks[#bedrock_chunks + 1] = bedrock_event("contentBlockDelta", { contentBlockIndex = 0, delta = { toolUse = { input = p } } })
            end
            bedrock_chunks[#bedrock_chunks + 1] = bedrock_event("contentBlockStop", { contentBlockIndex = 0 })
            bedrock_chunks[#bedrock_chunks + 1] = bedrock_event("messageStop", { stopReason = "tool_use" })
            bedrock_chunks[#bedrock_chunks + 1] = bedrock_event("metadata", { usage = { inputTokens = 1, outputTokens = 1 } })

            local got_bedrock = nil
            t0 = now_ms()
            local _, err_b = bedrock_client.process_converse_stream({ stream = stream_of(bedrock_chunks), metadata = {} }, {
                on_tool_call = function(_tc, raw) got_bedrock = raw end
            })
            local dt_bedrock = now_ms() - t0
            test.is_nil(err_b)
            test.eq(got_bedrock, expected)
            test.is_true(dt_bedrock < MAX_BUDGET_MS, "bedrock tool stream took " .. tostring(dt_bedrock) .. "ms")
        end)

        it("parses 1500-event single-read SSE batches in linear time without regex or slice blowup", function()
            local piece = "hello world token! "
            local compat_events: {string} = {}
            local google_events: {string} = {}
            for _ = 1, 1500 do
                compat_events[#compat_events + 1] = 'data: {"choices":[{"delta":{"content":"' .. piece .. '"}}]}\n\n'
                google_events[#google_events + 1] = 'data: {"candidates":[{"content":{"parts":[{"text":"' .. piece .. '"}]}}]}\n\n'
            end
            compat_events[#compat_events + 1] = 'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n'
            google_events[#google_events + 1] = 'data: {"candidates":[{"finishReason":"STOP"}]}\n\n'

            local compat_blob = table.concat(compat_events)
            local google_blob = table.concat(google_events)

            local t0 = now_ms()
            local c_out, c_err = compat_client.process_stream({ stream = stream_of({ compat_blob }), metadata = {} }, {})
            local dt_c = now_ms() - t0
            test.is_nil(c_err)
            test.eq(#c_out, 1500 * #piece)
            test.is_true(dt_c < MAX_BUDGET_MS, "openai_compat batched stream took " .. tostring(dt_c) .. "ms")

            t0 = now_ms()
            local g_out, g_err = google_client.process_stream({ stream = stream_of({ google_blob }), metadata = {} }, {})
            local dt_g = now_ms() - t0
            test.is_nil(g_err)
            test.eq(#g_out, 1500 * #piece)
            test.is_true(dt_g < MAX_BUDGET_MS, "google batched stream took " .. tostring(dt_g) .. "ms")
        end)
    end)
end

return test.run_cases(define_tests)
