local structured_output_handler = require("structured_output_handler")
local json = require("json")
local test = require("test")

local function define_tests()
    describe("OpenAI Structured Output Handler", function()

        after_each(function()
            -- Clean up injected dependencies
            structured_output_handler._client._ctx = nil
            structured_output_handler._client._env = nil
            structured_output_handler._client._http_client = nil
        end)

        describe("Contract Argument Validation", function()
            it("should require model parameter", function()
                local contract_args = {
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { name = { type = "string" } },
                        required = { "name" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "Model is required")
            end)

            it("should require messages parameter", function()
                local contract_args = {
                    model = "gpt-4o",
                    schema = {
                        type = "object",
                        properties = { name = { type = "string" } },
                        required = { "name" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "Messages are required")
            end)

            it("should require schema parameter", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "Schema is required")
            end)

            it("should reject empty messages array", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {},
                    schema = {
                        type = "object",
                        properties = { test = { type = "boolean" } },
                        required = { "test" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "Messages are required")
            end)
        end)

        describe("Schema Validation", function()
            it("should validate schema structure requirements", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "array", -- Should be object
                        items = { type = "string" }
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "Root schema must be an object")
            end)

            it("should require additionalProperties: false", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = {
                            name = { type = "string" }
                        },
                        required = { "name" }
                        -- Missing additionalProperties: false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "additionalProperties: false")
            end)

            it("should require all properties in required array", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = {
                            name = { type = "string" },
                            age = { type = "number" }
                        },
                        required = { "name" }, -- Missing "age"
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "Properties must be marked as required")
            end)

            it("should require required array when properties exist", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = {
                            name = { type = "string" }
                        },
                        additionalProperties = false
                        -- Missing required array
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "Schema must have a required array")
            end)

            it("should handle non-table schema", function()
                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = "not a table"
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "Schema must be a table")
            end)

            it("should accept valid schema", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {
                                    {
                                        message = {
                                            content = '{"name":"John","age":30}'
                                        },
                                        finish_reason = "stop"
                                    }
                                },
                                usage = { prompt_tokens = 15, completion_tokens = 10, total_tokens = 25 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = {
                            name = { type = "string" },
                            age = { type = "number" }
                        },
                        required = { "name", "age" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_true(response.success)
            end)
        end)

        describe("Successful Structured Output", function()
            it("should handle successful structured response", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        test.contains(tostring(url), "chat/completions")

                        local payload = json.decode(tostring(options.body))
                        test.eq(payload.model, "gpt-4o")
                        test.not_nil(payload.response_format)
                        test.eq(payload.response_format.type, "json_schema")
                        test.is_true(payload.response_format.json_schema.strict)
                        test.not_nil(payload.response_format.json_schema.schema)

                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {
                                    {
                                        message = {
                                            content = '{"name":"Alice","age":25,"city":"New York"}'
                                        },
                                        finish_reason = "stop"
                                    }
                                },
                                usage = {
                                    prompt_tokens = 20,
                                    completion_tokens = 15,
                                    total_tokens = 35
                                }
                            }),
                            headers = { ["X-Request-Id"] = "req_struct123" }
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate person data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = {
                            name = { type = "string" },
                            age = { type = "number" },
                            city = { type = "string" }
                        },
                        required = { "name", "age", "city" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_true(response.success)
                assert(response.result)
                local data = assert(response.result.data)
                test.eq(data.name, "Alice")
                test.eq(data.age, 25)
                test.eq(data.city, "New York")
                test.eq(response.tokens.prompt_tokens, 20)
                test.eq(response.tokens.completion_tokens, 15)
                test.eq(response.tokens.total_tokens, 35)
                test.eq(response.finish_reason, "stop")
            end)

            it("should handle nested object schemas", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        local payload = json.decode(tostring(options.body))
                        test.not_nil(payload.response_format.json_schema.schema.properties.address)
                        test.eq(payload.response_format.json_schema.schema.properties.address.type, "object")

                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {
                                    {
                                        message = {
                                            content = '{"name":"Bob","address":{"street":"123 Main St","city":"Boston"}}'
                                        },
                                        finish_reason = "stop"
                                    }
                                },
                                usage = { prompt_tokens = 25, completion_tokens = 20, total_tokens = 45 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate person with address" }} }
                    },
                    schema = {
                        type = "object",
                        properties = {
                            name = { type = "string" },
                            address = {
                                type = "object",
                                properties = {
                                    street = { type = "string" },
                                    city = { type = "string" }
                                },
                                required = { "street", "city" },
                                additionalProperties = false
                            }
                        },
                        required = { "name", "address" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_true(response.success)
                assert(response.result)
                local data = assert(response.result.data)
                test.eq(data.name, "Bob")
                test.eq(data.address.street, "123 Main St")
                test.eq(data.address.city, "Boston")
            end)

            it("should handle arrays in schemas", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {
                                    {
                                        message = {
                                            content = '{"name":"Carol","skills":["JavaScript","Python","Go"]}'
                                        },
                                        finish_reason = "stop"
                                    }
                                },
                                usage = { prompt_tokens = 18, completion_tokens = 12, total_tokens = 30 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate person with skills" }} }
                    },
                    schema = {
                        type = "object",
                        properties = {
                            name = { type = "string" },
                            skills = {
                                type = "array",
                                items = { type = "string" }
                            }
                        },
                        required = { "name", "skills" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_true(response.success)
                assert(response.result)
                local data = assert(response.result.data)
                test.eq(data.name, "Carol")
                test.eq(type(data.skills), "table")
                test.eq(#data.skills, 3)
                test.eq(data.skills[1], "JavaScript")
                test.eq(data.skills[2], "Python")
                test.eq(data.skills[3], "Go")
            end)

            it("should generate schema name automatically", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        local payload = json.decode(tostring(options.body))
                        test.contains(tostring(payload.response_format.json_schema.name), "schema_")
                        test.gt(string.len(payload.response_format.json_schema.name), 7)

                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {{ message = { content = '{"test":true}' }, finish_reason = "stop" }},
                                usage = { prompt_tokens = 10, completion_tokens = 5, total_tokens = 15 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { test = { type = "boolean" } },
                        required = { "test" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_true(response.success)
            end)

            it("should handle custom schema name", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        local payload = json.decode(tostring(options.body))
                        test.eq(payload.response_format.json_schema.name, "custom_schema_name")

                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {{ message = { content = '{"value":42}' }, finish_reason = "stop" }},
                                usage = { prompt_tokens = 10, completion_tokens = 5, total_tokens = 15 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { value = { type = "number" } },
                        required = { "value" },
                        additionalProperties = false
                    },
                    schema_name = "custom_schema_name"
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_true(response.success)
            end)
        end)

        describe("Options Handling", function()
            it("should handle standard model options", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        local payload = json.decode(tostring(options.body))
                        test.eq(payload.temperature, 0.2)
                        test.eq(payload.max_tokens, 200)
                        test.eq(payload.top_p, 0.8)

                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {{ message = { content = '{"test":true}' }, finish_reason = "stop" }},
                                usage = { prompt_tokens = 10, completion_tokens = 5, total_tokens = 15 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { test = { type = "boolean" } },
                        required = { "test" },
                        additionalProperties = false
                    },
                    options = {
                        temperature = 0.2,
                        max_tokens = 200,
                        top_p = 0.8
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_true(response.success)
            end)

            it("should handle reasoning model options", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        local payload = json.decode(tostring(options.body))
                        test.eq(payload.model, "o1-mini")
                        test.eq(payload.reasoning_effort, "high")
                        test.eq(payload.max_completion_tokens, 150)
                        test.is_nil(payload.max_tokens)
                        test.eq(payload.temperature, 0.5)

                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {
                                    {
                                        message = { content = '{"result":"structured thinking"}' },
                                        finish_reason = "stop"
                                    }
                                },
                                usage = {
                                    prompt_tokens = 25,
                                    completion_tokens = 30,
                                    completion_tokens_details = { reasoning_tokens = 15 },
                                    total_tokens = 70
                                }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "o1-mini",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate structured data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { result = { type = "string" } },
                        required = { "result" },
                        additionalProperties = false
                    },
                    accepts = { thinking = "adaptive" },
                    options = {
                        thinking_effort = 80,
                        max_tokens = 150,
                        temperature = 0.5
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_true(response.success)
                assert(response.result)
                local data = assert(response.result.data)
                test.eq(data.result, "structured thinking")
                test.eq(response.tokens.thinking_tokens, 15)
            end)
        end)

        describe("Error Handling", function()
            it("should handle refusal responses", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {
                                    {
                                        message = {
                                            refusal = "I cannot generate that type of content."
                                        },
                                        finish_reason = "stop"
                                    }
                                },
                                usage = { prompt_tokens = 15, completion_tokens = 8, total_tokens = 23 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate inappropriate content" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { content = { type = "string" } },
                        required = { "content" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "I cannot generate that type of content.")
            end)

            it("should handle invalid JSON in response", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {
                                    {
                                        message = {
                                            content = 'invalid json {'
                                        },
                                        finish_reason = "stop"
                                    }
                                },
                                usage = { prompt_tokens = 15, completion_tokens = 10, total_tokens = 25 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { test = { type = "string" } },
                        required = { "test" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "NotFound")
                test.contains(tostring(err:message()), "Model failed to return valid JSON")
            end)

            it("should handle missing content in response", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {
                                    {
                                        message = {},
                                        finish_reason = "stop"
                                    }
                                },
                                usage = { prompt_tokens = 15, completion_tokens = 0, total_tokens = 15 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { test = { type = "string" } },
                        required = { "test" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Unavailable")
                test.contains(tostring(err:message()), "No content")
            end)

            it("should handle API authentication errors", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 401,
                            body = json.encode({
                                error = {
                                    message = "Invalid API key provided",
                                    type = "invalid_request_error"
                                }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { test = { type = "string" } },
                        required = { "test" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "PermissionDenied")
                test.contains(tostring(err:message()), "Invalid API key")
            end)

            it("should handle model not found errors", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 404,
                            body = json.encode({
                                error = {
                                    message = "The model 'nonexistent-model' does not exist",
                                    type = "invalid_request_error"
                                }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "nonexistent-model",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { test = { type = "string" } },
                        required = { "test" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "NotFound")
                test.contains(tostring(err:message()), "does not exist")
            end)

            it("should handle invalid response structure", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        return {
                            status_code = 200,
                            body = json.encode({}), -- Empty response
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { test = { type = "string" } },
                        required = { "test" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_nil(response)
                test.not_nil(err)
                test.eq(err:kind(), "Unavailable")
                test.contains(tostring(err:message()), "Invalid response structure")
            end)
        end)

        describe("Message mapping", function()
            it("sends image parts as image_url content parts", function()
                local sent: any = nil
                structured_output_handler._client._ctx = { all = function() return { api_key = "test-api-key" } end }
                structured_output_handler._client._env = { get = function() return nil end }
                structured_output_handler._client._http_client = {
                    post = function(_, options)
                        sent = json.decode(tostring(options.body))
                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {{ message = { content = '{"color":"white"}' }, finish_reason = "stop" }},
                                usage = { prompt_tokens = 10, completion_tokens = 3, total_tokens = 13 }
                            }),
                            headers = {}
                        }
                    end
                }

                local response = structured_output_handler.handler({
                    model = "gemma-4-26b",
                    messages = {
                        { role = "user", content = {
                            { type = "text", text = "[Page 1]" },
                            { type = "image", source = { type = "base64", mime_type = "image/png", data = "iVBORw0KGgo=" } },
                            { type = "image", source = { type = "url", url = "https://example.com/page-2.png" } }
                        } }
                    },
                    schema = {
                        type = "object",
                        properties = { color = { type = "string" } },
                        required = { "color" },
                        additionalProperties = false
                    }
                })

                test.is_true(response.success)
                local parts = sent.messages[1].content
                test.eq(#parts, 3)
                test.eq(parts[1].type, "text")
                test.eq(parts[2].type, "image_url")
                test.eq(parts[2].image_url.url, "data:image/png;base64,iVBORw0KGgo=")
                test.is_nil(parts[2].source)
                test.eq(parts[3].type, "image_url")
                test.eq(parts[3].image_url.url, "https://example.com/page-2.png")
            end)

            it("sends developer messages as system messages", function()
                local sent: any = nil
                structured_output_handler._client._ctx = { all = function() return { api_key = "test-api-key" } end }
                structured_output_handler._client._env = { get = function() return nil end }
                structured_output_handler._client._http_client = {
                    post = function(_, options)
                        sent = json.decode(tostring(options.body))
                        return {
                            status_code = 200,
                            body = json.encode({ choices = {{ message = { content = '{"value":"x"}' }, finish_reason = "stop" }} }),
                            headers = {}
                        }
                    end
                }

                structured_output_handler.handler({
                    model = "gpt-4o",
                    messages = {
                        { role = "developer", content = {{ type = "text", text = "Answer briefly" }} },
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { value = { type = "string" } },
                        required = { "value" },
                        additionalProperties = false
                    }
                })

                test.eq(sent.messages[1].role, "system")
                test.eq(sent.messages[1].content[1].text, "Answer briefly")
            end)
        end)

        describe("Text content form", function()
            local handler_ctx = structured_output_handler._ctx
            after_each(function() structured_output_handler._ctx = handler_ctx end)

            it("sends string content when the context declares text_content string", function()
                local sent: any = nil
                local values = { api_key = "test-api-key", text_content = "string" }
                structured_output_handler._ctx = {
                    all = function() return values end,
                    get = function(key) return values[key] end
                }
                structured_output_handler._client._ctx = structured_output_handler._ctx
                structured_output_handler._client._env = { get = function() return nil end }
                structured_output_handler._client._http_client = {
                    post = function(_, options)
                        sent = json.decode(tostring(options.body))
                        return {
                            status_code = 200,
                            body = json.encode({ choices = {{ message = { content = '{"value":"x"}' }, finish_reason = "stop" }} }),
                            headers = {}
                        }
                    end
                }

                local response = structured_output_handler.handler({
                    model = "llama-3",
                    messages = {
                        { role = "developer", content = {{ type = "text", text = "Answer briefly" }} },
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { value = { type = "string" } },
                        required = { "value" },
                        additionalProperties = false
                    }
                })

                test.is_true(response.success)
                test.eq(sent.messages[1].role, "system")
                test.eq(sent.messages[1].content, "Answer briefly")
                test.eq(sent.messages[2].content, "Generate data")
            end)

            it("refuses a request whose context declares an unknown text_content", function()
                local posted = false
                local values = { api_key = "test-api-key", text_content = "plain" }
                structured_output_handler._ctx = {
                    all = function() return values end,
                    get = function(key) return values[key] end
                }
                structured_output_handler._client._ctx = structured_output_handler._ctx
                structured_output_handler._client._env = { get = function() return nil end }
                structured_output_handler._client._http_client = {
                    post = function() posted = true end
                }

                local response, err = structured_output_handler.handler({
                    model = "llama-3",
                    messages = {{ role = "user", content = "Generate data" }},
                    schema = {
                        type = "object",
                        properties = { value = { type = "string" } },
                        required = { "value" },
                        additionalProperties = false
                    }
                })

                test.is_nil(response)
                test.eq(err:kind(), "Invalid")
                test.contains(tostring(err:message()), "text_content")
                test.is_false(posted)
            end)

            it("applies system_placement leading and rejects unknown system_placement or reasoning_replay", function()
                local sent: any = nil
                local values: any = { api_key = "test-api-key", text_content = "string", system_placement = "leading", reasoning_replay = "reasoning" }
                structured_output_handler._ctx = {
                    all = function() return values end,
                    get = function(key) return values[key] end
                }
                structured_output_handler._client._ctx = structured_output_handler._ctx
                structured_output_handler._client._env = { get = function() return nil end }
                structured_output_handler._client._http_client = {
                    post = function(_, options)
                        sent = json.decode(tostring(options.body))
                        return {
                            status_code = 200,
                            body = json.encode({ choices = {{ message = { content = '{"value":"x"}' }, finish_reason = "stop" }} }),
                            headers = {}
                        }
                    end
                }

                local schema = {
                    type = "object",
                    properties = { value = { type = "string" } },
                    required = { "value" },
                    additionalProperties = false
                }

                local response = structured_output_handler.handler({
                    model = "gemma-4-26b",
                    messages = {
                        { role = "system", content = "System A" },
                        { role = "cache_marker" },
                        { role = "system", content = "System B" },
                        { role = "user", content = "Generate data" },
                        { role = "function_call", function_call = { id = "t", name = "lookup", arguments = {} },
                            metadata = { thinking = "Checking", thinking_kind = "text" } },
                        { role = "function_result", function_call_id = "t", name = "lookup", content = "ok" }
                    },
                    schema = schema
                })
                test.is_true(response.success)
                test.eq(#sent.messages, 4)
                test.eq(sent.messages[3].reasoning, "Checking")
                test.is_nil(sent.messages[3].reasoning_content)
                test.eq(sent.messages[1].content, "System A\n\nSystem B")

                sent = nil
                values = { api_key = "test-api-key", system_placement = "bad" }
                local bad_sp, sp_err = structured_output_handler.handler({
                    model = "gemma-4-26b",
                    messages = {{ role = "user", content = "Generate data" }},
                    schema = schema
                })
                test.is_nil(bad_sp)
                test.eq(sp_err:kind(), "Invalid")
                test.contains(tostring(sp_err:message()), "system_placement")
                test.is_nil(sent)

                values = { api_key = "test-api-key", reasoning_replay = "bad" }
                local bad_rr, rr_err = structured_output_handler.handler({
                    model = "gemma-4-26b",
                    messages = {{ role = "user", content = "Generate data" }},
                    schema = schema
                })
                test.is_nil(bad_rr)
                test.eq(rr_err:kind(), "Invalid")
                test.contains(tostring(rr_err:message()), "reasoning_replay")
                test.is_nil(sent)
            end)
        end)

        describe("Response-level failures", function()
            local schema = {
                type = "object",
                properties = { value = { type = "string" } },
                required = { "value" },
                additionalProperties = false
            }

            local function respond(status_code, body)
                structured_output_handler._client._ctx = { all = function() return { api_key = "test-api-key" } end }
                structured_output_handler._client._env = { get = function() return nil end }
                structured_output_handler._client._http_client = {
                    post = function()
                        return { status_code = status_code, body = json.encode(body), headers = {} }
                    end
                }
                return structured_output_handler.handler({
                    model = "gpt-4o",
                    messages = { { role = "user", content = {{ type = "text", text = "Generate data" }} } },
                    schema = schema
                })
            end

            local function reply(message, finish_reason)
                return {
                    choices = { { message = message, finish_reason = finish_reason } },
                    usage = { prompt_tokens = 120, completion_tokens = 64, total_tokens = 184 }
                }
            end

            it("preserves JSON decoding errors and usage on a reply cut by the output limit", function()
                local response, err = respond(200, reply({ content = '{"value": "partial' }, "length"))

                test.is_nil(response)
                test.eq(err:kind(), "NotFound")
                test.contains(tostring(err:message()), "Model failed to return valid JSON")
                test.eq(err:details().error_type, "model_error")
                test.eq(err:details().finish_reason, "length")
                test.eq(err:details().tokens.prompt_tokens, 120)
                test.eq(err:details().tokens.completion_tokens, 64)
            end)

            it("carries finish_reason and usage on a reply that is not JSON", function()
                local response, err = respond(200, reply({ content = "not json {" }, "stop"))

                test.is_nil(response)
                test.contains(tostring(err:message()), "Model failed to return valid JSON")
                test.eq(err:details().finish_reason, "stop")
                test.eq(err:details().tokens.completion_tokens, 64)
            end)

            it("carries finish_reason and usage on a refusal", function()
                local response, err = respond(200, reply({ refusal = "Declined." }, "stop"))

                test.is_nil(response)
                test.eq(err:details().error_type, "content_filtered")
                test.eq(err:details().finish_reason, "stop")
                test.eq(err:details().tokens.prompt_tokens, 120)
            end)

            it("carries usage on a reply without content", function()
                local response, err = respond(200, reply({}, "stop"))

                test.is_nil(response)
                test.eq(err:details().finish_reason, "stop")
                test.eq(err:details().tokens.prompt_tokens, 120)
            end)

            it("reports no usage for a failure without a model response", function()
                local response, err = respond(503, { error = { message = "Service unavailable", type = "server_error" } })

                test.is_nil(response)
                test.is_nil(err:details().tokens)
                test.is_nil(err:details().finish_reason)
            end)
        end)

        describe("Context Resolution", function()
            it("should resolve API configuration from context", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return {
                            api_key_env = "CUSTOM_OPENAI_KEY",
                            base_url = "https://custom.structured.api/v1",
                            timeout = 45
                        }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        if key == "CUSTOM_OPENAI_KEY" then return "custom-structured-key" end
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        test.contains(tostring(url), "https://custom.structured.api/v1/chat/completions")
                        test.eq(options.headers["Authorization"], "Bearer custom-structured-key")
                        test.eq(options.timeout, "45000ms")

                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {{ message = { content = '{"success":true}' }, finish_reason = "stop" }},
                                usage = { prompt_tokens = 10, completion_tokens = 5, total_tokens = 15 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { success = { type = "boolean" } },
                        required = { "success" },
                        additionalProperties = false
                    }
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_true(response.success)
                assert(response.result)
                local data = assert(response.result.data)
                test.is_true(data.success)
            end)

            it("should handle custom timeout", function()
                structured_output_handler._client._ctx = {
                    all = function()
                        return { api_key = "test-api-key" }
                    end
                }

                structured_output_handler._client._env = {
                    get = function(key)
                        return nil
                    end
                }

                structured_output_handler._client._http_client = {
                    post = function(url, options)
                        test.eq(options.timeout, "60000ms")

                        return {
                            status_code = 200,
                            body = json.encode({
                                choices = {{ message = { content = '{"value":123}' }, finish_reason = "stop" }},
                                usage = { prompt_tokens = 8, completion_tokens = 4, total_tokens = 12 }
                            }),
                            headers = {}
                        }
                    end
                }

                local contract_args = {
                    model = "gpt-4o",
                    messages = {
                        { role = "user", content = {{ type = "text", text = "Generate data" }} }
                    },
                    schema = {
                        type = "object",
                        properties = { value = { type = "number" } },
                        required = { "value" },
                        additionalProperties = false
                    },
                    timeout = 60
                }

                local response, err = structured_output_handler.handler(contract_args)

                test.is_true(response.success)
            end)
        end)
    end)
end

return require("test").run_cases(define_tests)
