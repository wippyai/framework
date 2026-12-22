local generate_handler = require("generate_handler")
local embed_handler = require("embed_handler")
local structured_output_handler = require("structured_output_handler")
local status_handler = require("status_handler")
local json = require("json")
local env = require("env")
local ctx = require("ctx")
local test = require("test")

local function define_tests()
    local api_key = env.get("OPENAI_API_KEY")
    local RUN_INTEGRATION_TESTS = env.get("ENABLE_INTEGRATION_TESTS") == "true"
    local live = RUN_INTEGRATION_TESTS and api_key ~= nil and #api_key > 10
    local skip_reason = live and "" or " (skipped: set ENABLE_INTEGRATION_TESTS=true and OPENAI_API_KEY)"
    local it = live and _G.it or _G.it_skip

    describe("OpenAI Integration Tests" .. skip_reason, function()
        local actual_api_key = api_key

        before_each(function()
            -- Set up context with API key for each test
            if actual_api_key then
                generate_handler._client._ctx = {
                    all = function()
                        return { api_key = actual_api_key }
                    end
                }

                embed_handler._client._ctx = {
                    all = function()
                        return { api_key = actual_api_key }
                    end
                }

                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = actual_api_key }
                    end
                }

                -- Mock env dependency (return nil for environment lookups)
                generate_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                embed_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }
            end
        end)

        after_each(function()
            -- Clean up mocked dependencies
            generate_handler._client._ctx = nil
            generate_handler._client._env = nil
            generate_handler._output = nil

            embed_handler._client._ctx = nil
            embed_handler._client._env = nil

            structured_output_handler._client._ctx = nil
            structured_output_handler._client._env = nil
        end)

        describe("Text Generation Integration", function()
            it("should generate text with gpt-4o-mini", function()
                local contract_args = {
                    model = "gpt-4o-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{ type = "text", text = "Reply with exactly 'Integration test successful'" }}
                        }
                    },
                    options = {
                        temperature = 0,
                        max_tokens = 16
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "API request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.contains(tostring(response.result.content), "Integration test successful")
                test.is_true(response.tokens.prompt_tokens > 0, "No prompt tokens reported")
                test.is_true(response.tokens.completion_tokens > 0, "No completion tokens reported")
                test.is_true(response.tokens.total_tokens > 0, "No total tokens reported")
                test.eq(response.finish_reason, "stop")
            end)

            it("should handle system messages in text generation", function()
                local contract_args = {
                    model = "gpt-4o-mini",
                    messages = {
                        {
                            role = "system",
                            content = {{ type = "text", text = "You are a helpful assistant who responds with enthusiasm. Always start with 'Absolutely!'" }}
                        },
                        {
                            role = "user",
                            content = {{ type = "text", text = "Can you help me?" }}
                        }
                    },
                    options = {
                        temperature = 0,
                        max_tokens = 20
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "API request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.contains(tostring(response.result.content), "Absolutely")
            end)

            it("should generate text with tool calling", function()
                local contract_args = {
                    model = "gpt-4o-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{ type = "text", text = "Calculate 15 * 7 using the calculator" }}
                        }
                    },
                    tools = {
                        {
                            name = "calculate",
                            description = "Perform mathematical calculations",
                            schema = {
                                type = "object",
                                properties = {
                                    expression = { type = "string", description = "Mathematical expression" }
                                },
                                required = { "expression" }
                            }
                        }
                    },
                    tool_choice = "calculate",
                    options = {
                        temperature = 0
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "API request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.tool_calls, "No tool calls in response")
                test.is_true(#response.result.tool_calls > 0, "Expected at least one tool call")
                assert(response.result.tool_calls[1])
                test.eq(response.result.tool_calls[1].name, "calculate")
                local arguments = test.is_table(response.result.tool_calls[1].arguments)
                test.contains(tostring(arguments.expression), "15")
                test.contains(tostring(arguments.expression), "7")
                -- Forced tool_choice returns "stop" from OpenAI API
                test.is_true(
                    response.finish_reason == "tool_call" or response.finish_reason == "stop",
                    "finish_reason should be tool_call or stop, got: " .. tostring(response.finish_reason)
                )
            end)

            it("should handle multiple tool calls", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        {
                            role = "user",
                            content = {{ type = "text", text = "What's the weather in London and calculate 20 * 30?" }}
                        }
                    },
                    tools = {
                        {
                            name = "get_weather",
                            description = "Get weather information",
                            schema = {
                                type = "object",
                                properties = {
                                    location = { type = "string" }
                                },
                                required = { "location" }
                            }
                        },
                        {
                            name = "calculate",
                            description = "Perform calculations",
                            schema = {
                                type = "object",
                                properties = {
                                    expression = { type = "string" }
                                },
                                required = { "expression" }
                            }
                        }
                    },
                    options = {
                        temperature = 0
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "Multiple tool calls failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.tool_calls, "No tool calls in response")
                test.is_true(#response.result.tool_calls > 0, "Expected at least one tool call")
            end)

            it("should generate text with gpt-5-mini reasoning model", function()
                local contract_args = {
                    model = "gpt-5-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{
                                type = "text",
                                text = "Think step by step: If a train travels 60 mph for 2 hours, then 40 mph for 1 hour, what's the total distance?"
                            }}
                        }
                    },
                    accepts = { thinking = "adaptive", sampling = false },
                    options = {
                        thinking_effort = 25,
                        max_tokens = 2000
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "API request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.contains(tostring(response.result.content), "160")  -- 120 + 40 = 160 miles
                test.not_nil(response.tokens.thinking_tokens, "No thinking tokens reported")
                test.is_true(response.tokens.thinking_tokens > 0, "Expected non-zero thinking tokens")
                test.eq(response.finish_reason, "stop")
            end)

            it("should handle gpt-5-mini with thinking effort", function()
                local contract_args = {
                    model = "gpt-5-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{
                                type = "text",
                                text = "Calculate the compound interest: Principal $1000, Rate 5% annual, Time 3 years. Show your work."
                            }}
                        }
                    },
                    accepts = { thinking = "adaptive", sampling = false },
                    options = {
                        thinking_effort = 30,
                        max_tokens = 2000
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "gpt-5-mini request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.content, "No content in response")
                test.not_nil(response.tokens.thinking_tokens, "No thinking tokens")
                test.is_true(response.tokens.thinking_tokens > 0, "Expected thinking tokens")
            end)

            it("should handle streaming generation", function()
                -- Mock the output module for streaming since we can't test real streaming easily
                local mock_streamer = {
                    buffer_content = function(self, chunk) end,
                    send_tool_call = function(self, name, args, id) end,
                    send_error = function(self, error, message) end,
                    flush = function(self) end
                }

                generate_handler._output = {
                    streamer = function(reply_to, topic, buffer_size)
                        return mock_streamer
                    end
                }

                local contract_args = {
                    model = "gpt-4o-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{ type = "text", text = "Count from 1 to 5 separated by spaces" }}
                        }
                    },
                    options = {
                        temperature = 0,
                        max_tokens = 20
                    },
                    stream = {
                        reply_to = "integration-test-pid",
                        topic = "integration_stream"
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "API request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.contains(tostring(response.result.content), "1")
                test.contains(tostring(response.result.content), "5")
                test.is_true(response.tokens.prompt_tokens > 0, "No prompt tokens reported")
                test.eq(response.finish_reason, "stop")
            end)
        end)

        describe("Streaming Integration Tests", function()
            it("should stream simple text generation", function()
                local streaming_events = {}
                local mock_streamer = {
                    buffer_content = function(self, chunk)
                        table.insert(streaming_events, {type = "content", data = chunk})
                    end,
                    send_tool_call = function(self, name, args, id) end,
                    send_error = function(self, error, message) end,
                    flush = function(self) end
                }

                generate_handler._output = {
                    streamer = function(reply_to, topic, buffer_size)
                        return mock_streamer
                    end
                }

                local contract_args = {
                    model = "gpt-4o-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{type = "text", text = "Count from 1 to 5, separated by commas"}}
                        }
                    },
                    options = {
                        temperature = 0,
                        max_tokens = 50
                    },
                    stream = {
                        reply_to = "test-streaming-pid",
                        topic = "test_basic_stream"
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "Streaming request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.content, "No content in streaming response")
                test.contains(tostring(response.result.content), "1")
                test.contains(tostring(response.result.content), "5")

                -- Verify streaming events occurred
                local content_events = 0
                for _, event in ipairs(streaming_events) do
                    if event.type == "content" then
                        content_events = content_events + 1
                    end
                end
                test.is_true(content_events > 0, "No content streaming events occurred")

                test.is_true(response.tokens.prompt_tokens > 0, "No prompt tokens")
                test.is_true(response.tokens.completion_tokens > 0, "No completion tokens")
                test.eq(response.finish_reason, "stop")
            end)

            it("should handle streaming with system prompts", function()
                local mock_streamer = {
                    buffer_content = function(self, chunk) end,
                    send_tool_call = function(self, name, args, id) end,
                    send_error = function(self, error, message) end,
                    flush = function(self) end
                }

                generate_handler._output = {
                    streamer = function(reply_to, topic, buffer_size)
                        return mock_streamer
                    end
                }

                local contract_args = {
                    model = "gpt-4o-mini",
                    messages = {
                        {
                            role = "system",
                            content = {{type = "text", text = "You are a robot. Start every response with 'BEEP BOOP:'"}}
                        },
                        {
                            role = "user",
                            content = {{type = "text", text = "Say hello"}}
                        }
                    },
                    options = {
                        temperature = 0,
                        max_tokens = 30
                    },
                    stream = {
                        reply_to = "test-system-streaming-pid",
                        topic = "test_system_stream"
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_true(response.success, "Streaming with system prompt failed")
                assert(response.success)
                test.not_nil(response.result.content:upper():find("BEEP"), "Response doesn't follow system prompt: " .. response.result.content)
            end)

            it("should stream tool calls", function()
                local streaming_events = {}
                local mock_streamer = {
                    buffer_content = function(self, chunk)
                        table.insert(streaming_events, {type = "content", data = chunk})
                    end,
                    send_tool_call = function(self, name, args, id)
                        table.insert(streaming_events, {type = "tool_call", name = name, args = args, id = id})
                    end,
                    send_error = function(self, error, message) end,
                    flush = function(self) end
                }

                generate_handler._output = {
                    streamer = function(reply_to, topic, buffer_size)
                        return mock_streamer
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        {
                            role = "user",
                            content = {{type = "text", text = "Calculate the area of a circle with radius 10cm"}}
                        }
                    },
                    tools = {
                        {
                            name = "calculate",
                            description = "Perform mathematical calculations",
                            schema = {
                                type = "object",
                                properties = {
                                    expression = {type = "string", description = "Mathematical expression"}
                                },
                                required = {"expression"}
                            }
                        }
                    },
                    options = {
                        temperature = 0
                    },
                    stream = {
                        reply_to = "test-tool-streaming-pid",
                        topic = "test_tool_stream"
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "Streaming tool call failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.tool_calls, "No tool calls in response")
                test.is_true(#response.result.tool_calls > 0, "Expected at least one tool call")

                local tool_call = response.result.tool_calls[1]
                assert(tool_call)
                test.eq(tool_call.name, "calculate")
                local arguments = test.is_table(tool_call.arguments)
                test.not_nil(arguments.expression, "No expression in tool call")

                -- Verify streaming events
                local tool_call_events = 0
                for _, event in ipairs(streaming_events) do
                    if event.type == "tool_call" then
                        tool_call_events = tool_call_events + 1
                    end
                end
                test.is_true(tool_call_events > 0, "No tool call streaming events occurred")

                test.eq(response.finish_reason, "tool_call")
            end)

            it("should handle streaming conversation with tool results", function()
                local mock_streamer = {
                    buffer_content = function(self, chunk) end,
                    send_tool_call = function(self, name, args, id) end,
                    send_error = function(self, error, message) end,
                    flush = function(self) end
                }

                generate_handler._output = {
                    streamer = function(reply_to, topic, buffer_size)
                        return mock_streamer
                    end
                }

                -- Step 1: Get tool call response
                local initial_args = {
                    model = "gpt-4o",
                    messages = {
                        {
                            role = "user",
                            content = {{type = "text", text = "What is the square root of 144?"}}
                        }
                    },
                    tools = {
                        {
                            name = "calculate",
                            description = "Perform mathematical calculations",
                            schema = {
                                type = "object",
                                properties = {
                                    expression = {type = "string"}
                                },
                                required = {"expression"}
                            }
                        }
                    },
                    options = {
                        temperature = 0
                    },
                    stream = {
                        reply_to = "test-conversation-streaming-pid",
                        topic = "test_conversation_stream"
                    }
                }

                local initial_response, initial_err = generate_handler.handler(initial_args)

                test.is_nil(initial_err, "Initial streaming request failed: " .. tostring(initial_err))

                assert(initial_response)
                assert(initial_response.success)
                test.not_nil(initial_response.result.tool_calls, "No tool calls in initial response")
                test.is_true(#initial_response.result.tool_calls > 0, "Expected tool call")

                local tool_call = initial_response.result.tool_calls[1]
                assert(tool_call)

                -- Step 2: Continue conversation with tool result - using proper contract format
                local continuation_args = {
                    model = "gpt-4o",
                    messages = {
                        {
                            role = "user",
                            content = {{type = "text", text = "What is the square root of 144?"}}
                        },
                        {
                            role = "function_call",
                            function_call = {
                                id = tool_call.id,
                                name = tool_call.name,
                                arguments = tool_call.arguments
                            }
                        },
                        {
                            role = "function_result",
                            function_call_id = tool_call.id,
                            name = tool_call.name,
                            content = {{type = "text", text = "The square root of 144 is 12"}}
                        }
                    },
                    options = {
                        temperature = 0
                    },
                    stream = {
                        reply_to = "test-conversation-streaming-pid",
                        topic = "test_conversation_stream"
                    }
                }

                local continuation_response, continuation_err = generate_handler.handler(continuation_args)

                test.is_nil(continuation_err, "Continuation streaming failed: " .. tostring(continuation_err))

                assert(continuation_response)
                assert(continuation_response.success)
                test.contains(tostring(continuation_response.result.content), "12")
                test.eq(continuation_response.finish_reason, "stop")
            end)

            it("should handle streaming with gpt-5-mini reasoning", function()
                local mock_streamer = {
                    buffer_content = function(self, chunk) end,
                    send_tool_call = function(self, name, args, id) end,
                    send_error = function(self, error, message) end,
                    flush = function(self) end
                }

                generate_handler._output = {
                    streamer = function(reply_to, topic, buffer_size)
                        return mock_streamer
                    end
                }

                local contract_args = {
                    model = "gpt-5-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{type = "text", text = "Think step by step: If I have 3 apples and buy 5 more, then give away 2, how many do I have left?"}}
                        }
                    },
                    accepts = { thinking = "adaptive", sampling = false },
                    options = {
                        thinking_effort = 30,
                        max_tokens = 2000
                    },
                    stream = {
                        reply_to = "test-reasoning-streaming-pid",
                        topic = "test_reasoning_stream"
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "gpt-5-mini streaming failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.content, "No content in response")
                test.is_true(#response.result.content > 0, "Response should have content")

                -- Verify reasoning tokens
                test.not_nil(response.tokens.thinking_tokens, "No thinking tokens")
                test.is_true(response.tokens.thinking_tokens > 0, "Thinking tokens should be non-zero")
                test.eq(response.finish_reason, "stop")
            end)

            it("should handle streaming with gpt-5-mini percentage calculation", function()
                local mock_streamer = {
                    buffer_content = function(self, chunk) end,
                    send_tool_call = function(self, name, args, id) end,
                    send_error = function(self, error, message) end,
                    flush = function(self) end
                }

                generate_handler._output = {
                    streamer = function(reply_to, topic, buffer_size)
                        return mock_streamer
                    end
                }

                local contract_args = {
                    model = "gpt-5-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{type = "text", text = "Calculate step by step: What is 25% of 240?"}}
                        }
                    },
                    accepts = { thinking = "adaptive", sampling = false },
                    options = {
                        thinking_effort = 25,
                        max_tokens = 2000
                    },
                    stream = {
                        reply_to = "test-gpt5-streaming-pid",
                        topic = "test_gpt5_stream"
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "gpt-5-mini percentage streaming failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.content, "No content in response")
                test.is_true(#response.result.content > 0, "Response should have content")

                -- Verify reasoning tokens
                test.not_nil(response.tokens.thinking_tokens, "No thinking tokens")
                test.is_true(response.tokens.thinking_tokens > 0, "Thinking tokens should be non-zero")
                test.eq(response.finish_reason, "stop")
            end)
        end)

        describe("Embeddings Integration", function()
            it("should generate embeddings with text-embedding-3-small", function()
                local contract_args = {
                    model = "text-embedding-3-small",
                    input = "This is a test sentence for embedding generation"
                }

                local response, err = embed_handler.handler(contract_args)

                test.is_nil(err, "API request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.embeddings, "No embeddings in response")
                test.eq(#response.result.embeddings, 1, "Expected 1 embedding")
                test.eq(type(response.result.embeddings[1]), "table", "Embedding should be array")
                test.is_true(#response.result.embeddings[1] > 100, "Embedding should have many dimensions")
                test.is_true(response.tokens.prompt_tokens > 0, "No prompt tokens reported")
                test.is_true(response.tokens.total_tokens > 0, "No total tokens reported")
            end)

            it("should generate multiple embeddings", function()
                local contract_args = {
                    model = "text-embedding-3-small",
                    input = {
                        "First test sentence for embedding",
                        "Second different sentence for comparison"
                    }
                }

                local response, err = embed_handler.handler(contract_args)

                test.is_nil(err, "API request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.embeddings, "No embeddings in response")
                test.eq(#response.result.embeddings, 2, "Expected 2 embeddings")
                test.eq(type(response.result.embeddings[1]), "table", "First embedding should be array")
                test.eq(type(response.result.embeddings[2]), "table", "Second embedding should be array")
                test.eq(#response.result.embeddings[1], #response.result.embeddings[2], "Embeddings should have same dimensions")
                test.is_true(response.tokens.prompt_tokens > 0, "No prompt tokens reported")
            end)

            it("should respect dimensions parameter", function()
                local contract_args = {
                    model = "text-embedding-3-small",
                    input = "Test sentence with custom dimensions",
                    options = {
                        dimensions = 512
                    }
                }

                local response, err = embed_handler.handler(contract_args)

                test.is_nil(err, "API request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.embeddings, "No embeddings in response")
                test.eq(#response.result.embeddings[1], 512, "Expected 512 dimensions")
            end)
        end)

        describe("Structured Output Integration", function()
            it("should generate structured output with gpt-4o", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        {
                            role = "user",
                            content = {{
                                type = "text",
                                text = "Create a fictional person profile with name, age, and occupation"
                            }}
                        }
                    },
                    schema = {
                        type = "object",
                        properties = {
                            name = { type = "string" },
                            age = { type = "number" },
                            occupation = { type = "string" }
                        },
                        required = { "name", "age", "occupation" },
                        additionalProperties = false
                    },
                    options = {
                        temperature = 0
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(err, "API request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.data, "No structured data in response")
                assert(response.result.data)
                test.not_nil(response.result.data.name, "Missing name in structured output")
                test.eq(type(response.result.data.name), "string", "Name should be string")
                test.not_nil(response.result.data.age, "Missing age in structured output")
                test.eq(type(response.result.data.age), "number", "Age should be number")
                test.not_nil(response.result.data.occupation, "Missing occupation in structured output")
                assert(response.result.data)
                test.eq(type(response.result.data.occupation), "string", "Occupation should be string")
                test.is_true(response.tokens.prompt_tokens > 0, "No prompt tokens reported")
                test.eq(response.finish_reason, "stop")
            end)

            it("should generate complex nested structured output", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        {
                            role = "user",
                            content = {{
                                type = "text",
                                text = "Create a company profile with basic info and a list of departments"
                            }}
                        }
                    },
                    schema = {
                        type = "object",
                        properties = {
                            company_name = { type = "string" },
                            founded_year = { type = "number" },
                            headquarters = { type = "string" },
                            departments = {
                                type = "array",
                                items = {
                                    type = "object",
                                    properties = {
                                        name = { type = "string" },
                                        employees = { type = "number" }
                                    },
                                    required = { "name", "employees" },
                                    additionalProperties = false
                                }
                            }
                        },
                        required = { "company_name", "founded_year", "headquarters", "departments" },
                        additionalProperties = false
                    },
                    options = {
                        temperature = 0
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(err, "API request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.data, "No structured data in response")
                assert(response.result.data)
                test.not_nil(response.result.data.company_name, "Missing company_name")
                test.not_nil(response.result.data.departments, "Missing departments")
                test.eq(type(response.result.data.departments), "table", "Departments should be array")
                test.is_true(#response.result.data.departments > 0, "Should have at least one department")

                assert(response.result.data)
                local first_dept = response.result.data.departments[1]
                test.not_nil(first_dept.name, "First department missing name")
                test.not_nil(first_dept.employees, "First department missing employees")
                test.eq(type(first_dept.employees), "number", "Employee count should be number")
            end)

            it("should generate structured output with gpt-5-mini reasoning", function()
                local contract_args = {
                    model = "gpt-5-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{
                                type = "text",
                                text = "Analyze this problem: 'If 5 apples cost $3, how much do 8 apples cost?' Provide a structured solution."
                            }}
                        }
                    },
                    schema = {
                        type = "object",
                        properties = {
                            problem_type = { type = "string" },
                            given_values = {
                                type = "object",
                                properties = {
                                    apples = { type = "number" },
                                    cost = { type = "number" }
                                },
                                required = { "apples", "cost" },
                                additionalProperties = false
                            },
                            solution_steps = {
                                type = "array",
                                items = { type = "string" }
                            },
                            final_answer = { type = "number" }
                        },
                        required = { "problem_type", "given_values", "solution_steps", "final_answer" },
                        additionalProperties = false
                    },
                    schema_name = "math_solution",
                    accepts = { thinking = "adaptive", sampling = false },
                    options = {
                        thinking_effort = 30,
                        max_tokens = 2000
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(err, "gpt-5-mini structured output failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.data, "No structured data in response")
                assert(response.result.data)
                test.not_nil(response.result.data.problem_type, "Missing problem_type")
                test.eq(response.result.data.given_values.apples, 5)
                test.eq(response.result.data.given_values.cost, 3)
                test.eq(response.result.data.final_answer, 4.8) -- 8 * 3/5 = 4.8
                test.not_nil(response.tokens.thinking_tokens, "No thinking tokens reported")
                test.is_true(response.tokens.thinking_tokens > 0, "Expected non-zero thinking tokens")
            end)
        end)

        describe("Error Handling Integration", function()
            it("should handle model not found errors", function()
                local contract_args = {
                    model = "nonexistent-model-123",
                    messages = {
                        {
                            role = "user",
                            content = {{ type = "text", text = "Test message" }}
                        }
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "NotFound")
                test.contains(tostring(err:message()), "does not exist")
            end)

            it("should handle authentication errors", function()
                -- Temporarily override with invalid key
                generate_handler._client._ctx = {
                    all = function()
                        return { api_key = "invalid-key-12345" }
                    end
                }

                local contract_args = {
                    model = "gpt-4o-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{ type = "text", text = "Test message" }}
                        }
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "PermissionDenied")

                -- Restore valid key
                generate_handler._client._ctx = {
                    all = function()
                        return { api_key = actual_api_key }
                    end
                }
            end)

            it("should handle invalid schema errors", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        {
                            role = "user",
                            content = {{ type = "text", text = "Generate data" }}
                        }
                    },
                    schema = {
                        type = "array",  -- Should be object for root schema
                        items = { type = "string" }
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "Root schema must be an object")
            end)

            it_skip("should handle rate limit errors gracefully (skipped: needs a way to trigger a rate limit)", function()
                -- Note: This test is hard to trigger reliably in normal circumstances
                print("Rate limit test placeholder - would need specific setup to trigger")
            end)
        end)

        describe("Performance and Edge Cases", function()
            it("should handle large context with proper limits", function()
                -- Create moderately large but valid content
                local large_content = string.rep("This is test content. ", 1000) -- ~20k characters

                local contract_args = {
                    model = "gpt-4o-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{ type = "text", text = large_content .. " Summarize this in one sentence." }}
                        }
                    },
                    options = {
                        temperature = 0,
                        max_tokens = 50
                    }
                }

                local response, err = generate_handler.handler(contract_args)

                test.is_nil(err, "Large context request failed: " .. tostring(err))

                assert(response)
                assert(response.success)
                test.not_nil(response.result.content, "No content in response")
                -- Cached prompt tokens are reported apart from prompt_tokens
                local input_tokens = (response.tokens.prompt_tokens or 0) + (response.tokens.cache_read_tokens or 0)
                test.is_true(input_tokens > 1000, "Expected many input tokens, got " .. tostring(input_tokens))
            end)

            it("should report cached input as cache reads without cache writes", function()
                local cached_prefix = string.rep("Prompt caching fixture sentence. ", 400)
                local contract_args = {
                    model = "gpt-4o-mini",
                    messages = {
                        {
                            role = "user",
                            content = {{ type = "text", text = cached_prefix .. " Reply with the single word ok." }}
                        }
                    },
                    options = {
                        temperature = 0,
                        max_tokens = 16
                    }
                }

                local first, first_err = generate_handler.handler(contract_args)
                test.is_nil(first_err, "First request failed: " .. tostring(first_err))
                local second, second_err = generate_handler.handler(contract_args)
                test.is_nil(second_err, "Second request failed: " .. tostring(second_err))

                assert(first and first.success)
                assert(second and second.success)
                for _, response in ipairs({ first, second }) do
                    test.eq(response.tokens.cache_write_tokens, 0)
                    test.eq(response.tokens.cache_creation_input_tokens, 0)
                end

                local first_prompt, first_cached = first.tokens.prompt_tokens, first.tokens.cache_read_tokens
                local second_prompt, second_cached = second.tokens.prompt_tokens, second.tokens.cache_read_tokens
                assert(first_prompt and first_cached and second_prompt and second_cached)
                local first_input = first_prompt + first_cached
                local second_input = second_prompt + second_cached
                test.eq(first_input, second_input)
                test.is_true(first_input > 1024, "Expected a cacheable prompt, got " .. tostring(first_input))
            end)

            it("should preserve metadata across all handler types", function()
                -- Test metadata in text generation
                local gen_response, gen_err = generate_handler.handler({
                    model = "gpt-4o-mini",
                    messages = {{ role = "user", content = {{ type = "text", text = "Hello" }} }},
                    options = { temperature = 0, max_tokens = 16 }
                })

                test.is_nil(gen_err, "Text generation failed: " .. tostring(gen_err))

                assert(gen_response)
                assert(gen_response.success)
                test.not_nil(gen_response.metadata, "No metadata in text generation")

                -- Test metadata in embeddings
                local embed_response, embed_err = embed_handler.handler({
                    model = "text-embedding-3-small",
                    input = "Test metadata"
                })

                test.is_nil(embed_err, "Embeddings failed: " .. tostring(embed_err))

                assert(embed_response)
                assert(embed_response.success)
                test.not_nil(embed_response.metadata, "No metadata in embeddings")

                -- Test metadata in structured output
                local struct_response, struct_err = structured_output_handler.handler({
                    model = "gpt-4o",
                    messages = {{ role = "user", content = {{ type = "text", text = "Generate test data" }} }},
                    schema = {
                        type = "object",
                        properties = { test = { type = "boolean" } },
                        required = { "test" },
                        additionalProperties = false
                    }
                })

                test.is_nil(struct_err, "Structured output failed: " .. tostring(struct_err))

                assert(struct_response)
                assert(struct_response.success)
                test.not_nil(struct_response.metadata, "No metadata in structured output")
            end)
        end)

        describe("Status Handler Integration Tests", function()
            before_each(function()
                if actual_api_key then
                    status_handler._client._ctx = {
                        all = function()
                            return { api_key = actual_api_key }
                        end
                    }
                    status_handler._client._env = {
                        get = function(key)
                            return nil
                        end
                    }
                end
            end)

            after_each(function()
                status_handler._client._ctx = nil
                status_handler._client._env = nil
            end)

            it("should return healthy status with real API", function()
                local response = status_handler.handler()

                test.is_true(response.success, "API status check failed")
                assert(response.success)
                test.eq(response.status, "healthy")
                test.eq(response.message, "OpenAI API is responding normally")
            end)

            it("should handle invalid API key", function()
                status_handler._client._ctx = {
                    all = function()
                        return { api_key = "sk-invalid12345" }
                    end
                }

                local response = status_handler.handler()

                test.is_false(response.success, "Expected auth failure")
                test.eq(response.status, "unhealthy")
                test.contains(tostring(response.message), "Incorrect API")
            end)

            it("should work with custom base URL", function()
                status_handler._client._ctx = {
                    all = function()
                        return {
                            api_key = actual_api_key,
                            base_url = "https://api.openai.com/v1"
                        }
                    end
                }

                local response = status_handler.handler()

                test.is_true(response.success, "Custom base URL failed")
                assert(response.success)
                test.eq(response.status, "healthy")
            end)

            local organization = env.get("OPENAI_ORGANIZATION")
            local org_it = live and organization ~= nil and _G.it or _G.it_skip
            local org_reason = organization and "" or " (skipped: set OPENAI_ORGANIZATION)"

            org_it("should handle organization context" .. org_reason, function()
                status_handler._client._ctx = {
                    all = function()
                        return {
                            api_key = actual_api_key,
                            organization = organization
                        }
                    end
                }

                local response = status_handler.handler()

                test.is_true(response.success, "Organization context failed")
                assert(response.success)
                test.eq(response.status, "healthy")
            end)

            it("should handle connection timeout", function()
                status_handler._client._ctx = {
                    all = function()
                        return {
                            api_key = actual_api_key,
                            -- Non-routable address: the connection attempt hangs until the client timeout
                            base_url = "http://10.255.255.1",
                            timeout = 1
                        }
                    end
                }

                local response = status_handler.handler()

                test.is_false(response.success, "Expected timeout")
                test.eq(response.status, "unhealthy")
                test.contains(tostring(response.message), "Connection failed", "status message was: " .. tostring(response.message))
            end)

            it("should resolve API key from environment", function()
                status_handler._client._ctx = {
                    all = function()
                        return { api_key_env = "OPENAI_API_KEY" }
                    end
                }

                status_handler._client._env = {
                    get = function(key)
                        if key == "OPENAI_API_KEY" then
                            return actual_api_key
                        end
                        return nil
                    end
                }

                local response = status_handler.handler()

                test.is_true(response.success, "Env API key resolution failed")
                assert(response.success)
                test.eq(response.status, "healthy")
            end)
        end)
    end)
end

return require("test").run_cases(define_tests)
