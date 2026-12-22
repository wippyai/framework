local openai_client = require("openai_client")
local json = require("json")
local test = require("test")

local function define_tests()
    describe("OpenAI Client", function()

        it("bounds every retry by the remaining deadline", function()
            local transport = require("transport")
            local original_now = transport.now_ms
            local now, timeouts = 0, {}
            transport.now_ms = function() return now end
            openai_client._ctx = { all = function()
                return { api_key = "test-key", timeout = 10, deadline_at = 10000,
                    retry = { attempts = 1, backoff_ms = 0 } }
            end }
            openai_client._env = { get = function() return nil end }
            openai_client._http_client = { post = function(_, options)
                timeouts[#timeouts + 1] = options.timeout
                if #timeouts == 1 then
                    now = 6000
                    return { status_code = 503, body = '{}', headers = {} }
                end
                return { status_code = 200, body = '{}', headers = {} }
            end }
            local result, err = openai_client.request("/test", {})
            transport.now_ms = original_now
            test.is_nil(err)
            test.not_nil(result)
            test.eq(#timeouts, 2)
            test.eq(timeouts[1], "10000ms")
            test.eq(timeouts[2], "4000ms", "the second request only has four seconds of budget left")
        end)

        after_each(function()
            -- Clean up injected dependencies
            openai_client._ctx = nil
            openai_client._env = nil
            openai_client._http_client = nil
        end)

        it("returns an error for scalar or null JSON before attaching metadata", function()
            openai_client._ctx = { all = function() return { api_key = "test-key" } end }
            openai_client._env = { get = function() return nil end }
            for _, body in ipairs({ "null", "false", "42", '"unexpected"' }) do
                openai_client._http_client = {
                    post = function()
                        return { status_code = 200, body = body, headers = { ["X-Request-Id"] = "malformed-response" } }
                    end
                }
                local response, err = openai_client.request("/decisions", {})
                test.is_nil(response)
                test.not_nil(err)
                test.contains(err.message, "expected a JSON object")
                test.eq(err.metadata.request_id, "malformed-response")
            end
        end)

        describe("HTTP Method Support", function()
            it("should default to POST method", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                local called_method = nil
                openai_client._http_client = {
                    post = function(url, options)
                        called_method = "POST"
                        test.eq(options.headers["Content-Type"], "application/json")
                        test.not_nil(options.body)
                        return { status_code = 200, body = '{}', headers = {} }
                    end
                }

                local response, err = openai_client.request("/test", {})
                test.is_nil(err)
                test.eq(called_method, "POST")
            end)

            it("should support GET method", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                local called_method = nil
                openai_client._http_client = {
                    get = function(url, options)
                        called_method = "GET"
                        test.is_nil(options.headers["Content-Type"])
                        test.is_nil(options.body)
                        return { status_code = 200, body = '{}', headers = {} }
                    end
                }

                local response, err = openai_client.request("/models", nil, { method = "GET" })
                test.is_nil(err)
                test.eq(called_method, "GET")
            end)

            it("should support DELETE method", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                local called_method = nil
                openai_client._http_client = {
                    delete = function(url, options)
                        called_method = "DELETE"
                        test.is_nil(options.headers["Content-Type"])
                        test.is_nil(options.body)
                        return { status_code = 200, body = '{}', headers = {} }
                    end
                }

                local response, err = openai_client.request("/files/123", nil, { method = "DELETE" })
                test.is_nil(err)
                test.eq(called_method, "DELETE")
            end)

            it("should support PUT method with body", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                local called_method = nil
                openai_client._http_client = {
                    put = function(url, options)
                        called_method = "PUT"
                        test.eq(options.headers["Content-Type"], "application/json")
                        test.not_nil(options.body)
                        return { status_code = 200, body = '{}', headers = {} }
                    end
                }

                local response, err = openai_client.request("/test", { data = "value" }, { method = "PUT" })
                test.is_nil(err)
                test.eq(called_method, "PUT")
            end)

            it("should support PATCH method with body", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                local called_method = nil
                openai_client._http_client = {
                    patch = function(url, options)
                        called_method = "PATCH"
                        test.eq(options.headers["Content-Type"], "application/json")
                        test.not_nil(options.body)
                        return { status_code = 200, body = '{}', headers = {} }
                    end
                }

                local response, err = openai_client.request("/test", { update = "value" }, { method = "PATCH" })
                test.is_nil(err)
                test.eq(called_method, "PATCH")
            end)
        end)

        describe("Nil Response Handling", function()
            it("should handle nil HTTP response", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    post = function(url, options)
                        return nil
                    end
                }

                local response, err = openai_client.request("/test", {})

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err.status_code, 0)
                test.eq(err.message, "Connection failed")
            end)

            it("should handle nil response for GET requests", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    get = function(url, options)
                        return nil
                    end
                }

                local response, err = openai_client.request("/models", nil, { method = "GET" })

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err.status_code, 0)
                test.eq(err.message, "Connection failed")
            end)
        end)

        describe("Context Resolution", function()
            it("should resolve API key from direct context", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "context-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    post = function(url, options)
                        test.eq(options.headers["Authorization"], "Bearer context-key")
                        return { status_code = 200, body = '{"test": true}', headers = {} }
                    end
                }

                local response, err = openai_client.request("/test", {})
                test.is_nil(err)
                test.is_true(response.test)
            end)

            it("should resolve API key from environment variable", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key_env = "CUSTOM_KEY" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        if key == "CUSTOM_KEY" then return "env-key" end
                        return nil
                    end
                }

                openai_client._http_client = {
                    post = function(url, options)
                        test.eq(options.headers["Authorization"], "Bearer env-key")
                        return { status_code = 200, body = '{"test": true}', headers = {} }
                    end
                }

                local response, err = openai_client.request("/test", {})
                test.is_nil(err)
            end)

            it("should use custom base URL from context", function()
                openai_client._ctx = {
                    all = function()
                        return {
                            api_key = "test-key",
                            base_url = "https://custom.api/v1"
                        }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    post = function(url, options)
                        test.eq(url, "https://custom.api/v1/test")
                        return { status_code = 200, body = '{}', headers = {} }
                    end
                }

                local response, err = openai_client.request("/test", {})
                test.is_nil(err)
            end)

            it("should use timeout from context", function()
                openai_client._ctx = {
                    all = function()
                        return {
                            api_key = "test-key",
                            timeout = 60
                        }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    post = function(url, options)
                        test.eq(options.timeout, "60000ms")
                        return { status_code = 200, body = '{}', headers = {} }
                    end
                }

                local response, err = openai_client.request("/test", {})
                test.is_nil(err)
            end)
        end)

        describe("Error Handling", function()
            it("should return error for missing API key", function()
                openai_client._ctx = {
                    all = function()
                        return {}
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = nil

                local response, err = openai_client.request("/test", {})

                test.is_nil(response)
                test.eq(err.status_code, 401)
                test.contains(err.message, "API key is required")
            end)

            it("names the variable an api_key_env reference names when it does not resolve", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key_env = "UNBOUND_KEY" }
                    end
                }
                openai_client._env = {
                    get = function(key)
                        if key == "UNBOUND_KEY" then return nil, "environment variable not found" end
                        return nil
                    end
                }
                openai_client._http_client = nil

                local response, err = openai_client.request("/test", {})

                test.is_nil(response)
                assert(err)
                test.eq(err.status_code, 401)
                test.contains(err.message, "API key is required: api_key_env names environment variable UNBOUND_KEY, which does not resolve")
            end)

            it("should parse HTTP error responses", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 404,
                            body = json.encode({
                                error = {
                                    message = "Model not found",
                                    code = "model_not_found",
                                    type = "invalid_request_error"
                                }
                            }),
                            headers = { ["x-request-id"] = "req_123" }
                        }
                    end
                }

                local response, err = openai_client.request("/test", {})

                test.is_nil(response)
                test.eq(err.status_code, 404)
                test.eq(err.message, "Model not found")
                test.eq(err.code, "model_not_found")
                test.eq(err.type, "invalid_request_error")
            end)

            it("should handle error responses with nil HTTP response", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    get = function(url, options)
                        return nil
                    end
                }

                local response, err = openai_client.request("/models", nil, { method = "GET" })

                test.is_nil(response)
                test.eq(err.status_code, 0)
                test.eq(err.message, "Connection failed")
            end)

            it("should extract metadata from error responses", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 500,
                            body = json.encode({ error = { message = "Server error" } }),
                            headers = {
                                ["X-Request-Id"] = "req_error123",
                                ["Openai-Processing-Ms"] = "250"
                            }
                        }
                    end
                }

                local response, err = openai_client.request("/test", {})

                test.is_nil(response)
                test.not_nil(err.metadata)
                local err_meta = assert(err.metadata)
                test.eq(err_meta.request_id, "req_error123")
                test.eq(err_meta.processing_ms, 250)
            end)
        end)

        describe("Streaming Support", function()
            local function build_mock_stream(chunks)
                local s = { chunks = chunks, current = 0 }
                setmetatable(s, {
                    __index = {
                        read = function(self)
                            self.current = self.current + 1
                            if self.current <= #self.chunks then
                                return self.chunks[self.current]
                            end
                            return nil
                        end
                    }
                })
                return s
            end

            it("should handle streaming request setup", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                -- Responses API stream: named SSE events with embedded `type` field
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.completed","response":{"id":"r","status":"completed","usage":{"input_tokens":1,"output_tokens":1}}}\n\n'
                })

                openai_client._http_client = {
                    post = function(url, http_options)
                        test.is_true(http_options.stream)
                        local payload = json.decode(tostring(http_options.body))
                        test.is_true(payload.stream)
                        -- Responses API does not require stream_options.include_usage:
                        -- usage is delivered inside the response.completed event.
                        test.is_nil(payload.stream_options)

                        return {
                            status_code = 200,
                            stream = mock_stream,
                            headers = {}
                        }
                    end
                }

                local response, err = openai_client.request("/responses", {}, { stream = true })

                test.is_nil(err)
                test.not_nil(response.stream)
            end)

            it("should process streaming content correctly", function()
                -- Responses API content deltas: response.output_text.delta events
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.created","response":{"id":"r1","status":"in_progress"}}\n\n',
                    'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","content":[]}}\n\n',
                    'data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"sequence_number":1,"delta":"Hello"}\n\n',
                    'data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"sequence_number":2,"delta":" world"}\n\n',
                    'data: {"type":"response.output_text.done","item_id":"msg_1","output_index":0,"content_index":0,"sequence_number":3,"text":"Hello world"}\n\n',
                    'data: {"type":"response.completed","response":{"id":"r1","status":"completed","usage":{"input_tokens":3,"output_tokens":2,"total_tokens":5}}}\n\n'
                })

                local stream_response = {
                    stream = mock_stream,
                    metadata = { request_id = "req_stream123" }
                }

                local content_chunks = {}
                local done_result = nil

                local full_content, err, _ = openai_client.process_stream(stream_response, {
                    on_content = function(chunk)
                        table.insert(content_chunks, chunk)
                    end,
                    on_done = function(r)
                        done_result = r
                    end
                })

                test.is_nil(err)
                test.eq(full_content, "Hello world")
                test.eq(#content_chunks, 2)
                test.eq(content_chunks[1], "Hello")
                test.eq(content_chunks[2], " world")

                local r = assert(done_result) :: any
                test.eq(r.status, "completed")
                test.eq(r.response_id, "r1")
                test.eq(r.usage.input_tokens, 3)
                test.eq(r.usage.output_tokens, 2)
            end)


            it("keeps a large Responses terminal event", function()
                local terminal = 'data: {"type":"response.completed","response":{"id":"r-large","status":"completed","instructions":"'
                    .. string.rep("x", 50000)
                    .. '","usage":{"input_tokens":3,"output_tokens":2}}}\n\n'
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.output_text.delta","delta":"hello"}\n\n',
                    terminal:sub(1, 17000),
                    terminal:sub(17001),
                })

                local content, err, result = openai_client.process_stream({ stream = mock_stream })

                test.is_nil(err)
                test.eq(content, "hello")
                test.not_nil(result.response)
                test.eq(result.response_id, "r-large")
            end)

            it("should stop reading when response.completed arrives", function()
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.completed","response":{"id":"r-terminal","status":"completed","usage":{"input_tokens":1,"output_tokens":1}}}\n\n',
                    'data: {"type":"error","error":{"message":"read past terminal event"}}\n\n'
                })

                local _, err, result = openai_client.process_stream({
                    stream = mock_stream,
                    metadata = {}
                }, {})

                test.is_nil(err)
                test.eq(mock_stream.current, 1)
                test.eq(result.response_id, "r-terminal")
            end)

            it("should process a terminal event at EOF without a blank delimiter", function()
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.completed","response":{"id":"r-eof","status":"completed","usage":{"input_tokens":1,"output_tokens":1}}}'
                })

                local done_result: any = nil
                local _, err, result = openai_client.process_stream({
                    stream = mock_stream,
                    metadata = {}
                }, {
                    on_done = function(value) done_result = value end
                })

                test.is_nil(err)
                test.eq(done_result.response_id, "r-eof")
                test.eq(result.response_id, "r-eof")
                test.not_nil(result.response)
            end)

            it("should process a failed event at EOF without a blank delimiter", function()
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.failed","response":{"id":"r-eof-failed","status":"failed","error":{"message":"eof failure","type":"server_error"}}}'
                })

                local seen_error = nil
                local _, err, result = openai_client.process_stream({
                    stream = mock_stream,
                    metadata = {}
                }, {
                    on_error = function(value) seen_error = value end
                })

                test.eq(err, "eof failure")
                test.not_nil(seen_error)
                test.eq(result.error.message, "eof failure")
            end)

            it("should process CRLF framing split across stream reads", function()
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.output_text.delta","delta":"Hello"}\r\n\r',
                    '\ndata: {"type":"response.completed","response":{"id":"r-crlf","status":"completed","usage":{"input_tokens":1,"output_tokens":1}}}\r\n\r\n'
                })

                local content, err, result = openai_client.process_stream({
                    stream = mock_stream,
                    metadata = {}
                }, {})

                test.is_nil(err)
                test.eq(content, "Hello")
                test.eq(result.response_id, "r-crlf")
            end)

            it("should process streaming tool calls", function()
                -- Responses API tool call streaming:
                --  output_item.added announces the function_call (id, call_id, name)
                --  function_call_arguments.delta accumulates argument JSON chunks
                --  function_call_arguments.done finalizes the call
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_123","name":"test_tool","arguments":""}}\n\n',
                    'data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,"sequence_number":1,"delta":"{\\"param\\""}\n\n',
                    'data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,"sequence_number":2,"delta":": \\"value\\"}"}\n\n',
                    'data: {"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":0,"sequence_number":3,"name":"test_tool","arguments":"{\\"param\\": \\"value\\"}"}\n\n',
                    'data: {"type":"response.completed","response":{"id":"r2","status":"completed","usage":{"input_tokens":1,"output_tokens":1}}}\n\n'
                })

                local stream_response = {
                    stream = mock_stream,
                    metadata = {}
                }

                local tool_calls = {}

                local _, err, _ = openai_client.process_stream(stream_response, {
                    on_tool_call = function(tool_call)
                        table.insert(tool_calls, tool_call)
                    end
                })

                test.is_nil(err)
                test.eq(#tool_calls, 1)
                local tc = assert(tool_calls[1])
                test.eq(tc.id, "call_123")
                test.eq(tc.name, "test_tool")
                test.eq(tc.arguments, '{"param": "value"}')
            end)

            it("should recover message text from the terminal response when no text deltas arrive", function()
                -- Responses-compatible backends may stream the message item
                -- structure only and deliver the text in the terminal
                -- response.completed output array.
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.created","response":{"id":"r-nodelta","status":"in_progress"}}\n\n',
                    'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","content":[]}}\n\n',
                    'data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Terminal only answer"}]}}\n\n',
                    'data: {"type":"response.completed","response":{"id":"r-nodelta","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Terminal only answer"}]}],"usage":{"input_tokens":4,"output_tokens":3,"total_tokens":7}}}\n\n'
                })

                local content_chunks = {}
                local content, err, result = openai_client.process_stream({
                    stream = mock_stream,
                    metadata = {}
                }, {
                    on_content = function(chunk)
                        table.insert(content_chunks, chunk)
                    end
                })

                test.is_nil(err)
                test.eq(content, "Terminal only answer")
                test.eq(result.content, "Terminal only answer")
                test.eq(#content_chunks, 1)
                test.eq(content_chunks[1], "Terminal only answer")
                test.eq(result.usage.output_tokens, 3)
            end)

            it("should concatenate every terminal message item when deltas are absent", function()
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.completed","response":{"id":"r-multi","status":"completed","output":[{"type":"reasoning","id":"rs_1","summary":[]},{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"first "}]},{"type":"message","id":"msg_2","role":"assistant","content":[{"type":"output_text","text":"second"}]}],"usage":{"input_tokens":1,"output_tokens":2}}}\n\n'
                })

                local content, err, result = openai_client.process_stream({
                    stream = mock_stream,
                    metadata = {}
                }, {})

                test.is_nil(err)
                test.eq(content, "first second")
                test.eq(result.content, "first second")
            end)

            it("should not duplicate content when deltas and a terminal message both arrive", function()
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","content":[]}}\n\n',
                    'data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"sequence_number":1,"delta":"Hello"}\n\n',
                    'data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"sequence_number":2,"delta":" world"}\n\n',
                    'data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Hello world"}]}}\n\n',
                    'data: {"type":"response.completed","response":{"id":"r-both","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Hello world"}]}],"usage":{"input_tokens":3,"output_tokens":2}}}\n\n'
                })

                local content_chunks = {}
                local content, err, result = openai_client.process_stream({
                    stream = mock_stream,
                    metadata = {}
                }, {
                    on_content = function(chunk)
                        table.insert(content_chunks, chunk)
                    end
                })

                test.is_nil(err)
                test.eq(content, "Hello world")
                test.eq(result.content, "Hello world")
                test.eq(#content_chunks, 2)
            end)

            it("should keep content empty when the terminal response carries only a function call", function()
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_9","name":"lookup","arguments":""}}\n\n',
                    'data: {"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":0,"sequence_number":1,"name":"lookup","arguments":"{\\"q\\": \\"x\\"}"}\n\n',
                    'data: {"type":"response.completed","response":{"id":"r-tool","status":"completed","output":[{"type":"function_call","id":"fc_1","call_id":"call_9","name":"lookup","arguments":"{\\"q\\": \\"x\\"}"}],"usage":{"input_tokens":2,"output_tokens":4}}}\n\n'
                })

                local content, err, result = openai_client.process_stream({
                    stream = mock_stream,
                    metadata = {}
                }, {})

                test.is_nil(err)
                test.eq(content, "")
                test.eq(result.content, "")
                test.eq(#result.tool_calls, 1)
                local tc = assert(result.tool_calls[1])
                test.eq(tc.id, "call_9")
                test.eq(tc.name, "lookup")
                test.eq(tc.arguments, '{"q": "x"}')
            end)

            it("should forward reasoning summary deltas via on_reasoning", function()
                -- Reasoning summary streaming event: response.reasoning_summary_text.delta
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[]}}\n\n',
                    'data: {"type":"response.reasoning_summary_text.delta","item_id":"rs_1","output_index":0,"summary_index":0,"sequence_number":1,"delta":"step1"}\n\n',
                    'data: {"type":"response.reasoning_summary_text.delta","item_id":"rs_1","output_index":0,"summary_index":0,"sequence_number":2,"delta":" step2"}\n\n',
                    'data: {"type":"response.completed","response":{"id":"r3","status":"completed","usage":{"input_tokens":1,"output_tokens":1}}}\n\n'
                })

                local reasoning_chunks = {}
                local _, err, _ = openai_client.process_stream({ stream = mock_stream, metadata = {} }, {
                    on_reasoning = function(chunk) table.insert(reasoning_chunks, chunk) end
                })

                test.is_nil(err)
                test.eq(#reasoning_chunks, 2)
                test.eq(reasoning_chunks[1], "step1")
                test.eq(reasoning_chunks[2], " step2")
            end)

            it("should propagate response.failed events to on_error", function()
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.failed","response":{"id":"r4","status":"failed","error":{"message":"boom","type":"server_error","code":"err_500"}}}\n\n'
                })

                local seen_error = nil
                local _, err, _ = openai_client.process_stream({ stream = mock_stream, metadata = {} }, {
                    on_error = function(e) seen_error = e end
                })

                test.not_nil(err)
                test.not_nil(seen_error)
                local se = assert(seen_error) :: any
                test.eq(se.message, "boom")
                test.eq(se.type, "server_error")
                test.eq(se.code, "err_500")
            end)

            it("should fail when stream closes before a terminal event", function()
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.created","response":{"id":"r5","status":"in_progress"}}\n\n',
                    'data: {"type":"response.output_text.delta","delta":"Partial"}\n\n'
                })

                local seen_error = nil
                local done_called = false
                local content, err = openai_client.process_stream({ stream = mock_stream, metadata = {} }, {
                    on_error = function(e) seen_error = e end,
                    on_done = function() done_called = true end
                })

                test.is_nil(content)
                test.contains(tostring(err), "before a terminal event")
                test.is_false(done_called)
                local se = assert(seen_error) :: any
                test.contains(tostring(se.message), "before a terminal event")
            end)

            it("should fail when stream ends with only [DONE] and no terminal event", function()
                local mock_stream = build_mock_stream({
                    'data: {"type":"response.output_text.delta","delta":"Partial"}\n\n',
                    'data: [DONE]\n\n'
                })

                local content, err = openai_client.process_stream({ stream = mock_stream, metadata = {} }, {})

                test.is_nil(content)
                test.contains(tostring(err), "before a terminal event")
            end)
        end)

        describe("Response Metadata Extraction", function()
            it("should extract standard response metadata", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 200,
                            body = '{"test": true}',
                            headers = {
                                ["X-Request-Id"] = "req_metadata123",
                                ["Openai-Organization"] = "org-test",
                                ["Openai-Processing-Ms"] = "150",
                                ["Openai-Version"] = "2023-12-01"
                            }
                        }
                    end
                }

                local response, err = openai_client.request("/test", {})

                test.is_nil(err)
                test.not_nil(response.metadata)
                local meta = assert(response.metadata)
                test.eq(meta.request_id, "req_metadata123")
                test.eq(meta.organization, "org-test")
                test.eq(meta.processing_ms, 150)
                test.eq(meta.version, "2023-12-01")
            end)

            it("should extract rate limit information", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 200,
                            body = '{"test": true}',
                            headers = {
                                ["x-ratelimit-limit-requests"] = "5000",
                                ["x-ratelimit-remaining-requests"] = "4999",
                                ["x-ratelimit-limit-tokens"] = "200000",
                                ["x-ratelimit-remaining-tokens"] = "199500"
                            }
                        }
                    end
                }

                local response, err = openai_client.request("/test", {})

                test.is_nil(err)
                test.not_nil(response.metadata.rate_limits)
                test.eq(response.metadata.rate_limits.limit_requests, 5000)
                test.eq(response.metadata.rate_limits.remaining_requests, 4999)
                test.eq(response.metadata.rate_limits.limit_tokens, 200000)
                test.eq(response.metadata.rate_limits.remaining_tokens, 199500)
            end)
        end)

        describe("POST Request Shape", function()
            it("should POST JSON with auth + content-type to base_url + endpoint_path", function()
                openai_client._ctx = {
                    all = function()
                        return { api_key = "test-key" }
                    end
                }

                openai_client._env = {
                    get = function(key)
                        return nil
                    end
                }

                openai_client._http_client = {
                    post = function(url, options)
                        test.eq(url, "https://api.openai.com/v1/responses")
                        test.eq(options.headers["Content-Type"], "application/json")
                        test.eq(options.headers["Authorization"], "Bearer test-key")
                        test.not_nil(options.body)
                        local payload = json.decode(tostring(options.body))
                        test.eq(payload.model, "gpt-5.4")
                        return { status_code = 200, body = '{"test": "success"}', headers = {} }
                    end
                }

                local response, err = openai_client.request("/responses", { model = "gpt-5.4" })
                test.is_nil(err)
                test.eq(response.test, "success")
            end)
        end)

        describe("Retry deadline", function()
            local function use_context(context)
                openai_client._ctx = { all = function() return context end }
                openai_client._env = { get = function() return nil end }
            end

            local function flaky_http(statuses: {number})
                local state = { calls = 0 }
                openai_client._http_client = {
                    post = function()
                        state.calls = state.calls + 1
                        local status = statuses[state.calls]
                        if status == 200 then
                            return { status_code = 200, body = '{"id":"ok"}', headers = {} }
                        end
                        return { status_code = status, body = '{"error":{"message":"Unavailable"}}', headers = {} }
                    end
                }
                return state
            end

            it("should retry with the context policy while the deadline allows it", function()
                use_context({ api_key = "test-key", retry = { attempts = 2, backoff_ms = 0 }, deadline_at = 32503680000000 })
                local http = flaky_http({ 503, 200 })

                local response, err = openai_client.request("/responses", {})

                test.is_nil(err)
                test.eq(response.id, "ok")
                test.eq(http.calls, 2)
            end)

            it("should not dispatch past the call deadline from the context", function()
                use_context({ api_key = "test-key", retry = { attempts = 3, backoff_ms = 0 }, deadline_at = 1 })
                local http = flaky_http({ 503, 503, 200 })

                local response, err = openai_client.request("/responses", {})

                test.is_nil(response)
                test.eq(err.status_code, 0)
                test.contains(err.message, "deadline")
                test.eq(http.calls, 0)
            end)
        end)
    end)
end

return require("test").run_cases(define_tests)
