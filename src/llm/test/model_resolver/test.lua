local test = require("test")
local security = require("security")
local funcs = require("funcs")

local function resolve_under(policies: { string }, model: string)
    local scope = security.new_scope()
    for _, id in ipairs(policies) do
        scope = scope:with(assert(security.policy(id)))
    end
    local actor = security.new_actor("app.model_resolver:test", {})
    local result, err = funcs.new():with_actor(actor):with_scope(scope):call("app.model_resolver:worker", model)
    test.is_nil(err)
    return result
end

local function define_tests()
    describe("LLM model resolver contract", function()
        it("falls back to discovery when the bound resolver declines", function()
            local result = resolve_under({ "app.model_resolver:allow_all" }, "unconfigured")
            test.eq(result.kind, errors.NOT_FOUND)
            test.eq(result.message, "Model or class not found: unconfigured")
            test.is_nil(result.resolver_kind)
        end)

        it("passes on the message and the kind of the resolver's typed error", function()
            for name, answer in pairs({
                ["resolver-unavailable"] = { errors.UNAVAILABLE, "The provider behind the class is unavailable" },
                ["resolver-not-found"] = { errors.NOT_FOUND, "No model is set up for the class" },
            }) do
                for _, model in ipairs({ name, "class:" .. name }) do
                    local result = resolve_under({ "app.model_resolver:allow_all" }, model)
                    test.eq(result.kind, errors.NOT_FOUND)
                    test.is_false(result.retryable)
                    test.eq(result.message, answer[2])
                    test.eq(result.error_type, "model_error")
                    test.eq(result.model, model)
                    test.eq(result.resolver_kind, answer[1])
                end
            end
        end)

        it("keeps its own message and names the kind for every other error of the resolver", function()
            for name, kind in pairs({
                ["resolver-internal"] = errors.INTERNAL,
                ["resolver-permission-denied"] = errors.PERMISSION_DENIED,
                ["resolver-timeout"] = errors.TIMEOUT,
                ["resolver-invalid"] = errors.INVALID,
                ["resolver-text"] = errors.INTERNAL,
                ["resolver-raises"] = errors.INTERNAL,
            }) do
                for model, message in pairs({
                    [name] = "Model or class not found: " .. name,
                    ["class:" .. name] = "No models found for class: " .. name,
                }) do
                    local result = resolve_under({ "app.model_resolver:allow_all" }, model)
                    test.eq(result.kind, errors.NOT_FOUND)
                    test.is_false(result.retryable)
                    test.eq(result.message, message)
                    test.eq(result.error_type, "model_error")
                    test.eq(result.model, model)
                    test.eq(result.resolver_kind, kind, model)
                end
            end
        end)

        it("names the kind when the caller may not call the resolver", function()
            local result = resolve_under({ "app.model_resolver:allow_all", "app.model_resolver:deny_call" }, "unconfigured")
            test.eq(result.kind, errors.NOT_FOUND)
            test.eq(result.message, "Model or class not found: unconfigured")
            test.eq(result.resolver_kind, errors.PERMISSION_DENIED)
        end)

        it("returns a refused resolver binding open as its native error", function()
            local result = resolve_under({ "app.model_resolver:allow_all", "app.model_resolver:deny_open" }, "unconfigured")
            test.eq(result.kind, errors.PERMISSION_DENIED)
            test.is_false(result.retryable)
            test.eq(result.message, "not allowed to open binding: app.model_resolver:resolver")
        end)

        it("returns a refused resolver contract read as its native error", function()
            local result = resolve_under({ "app.model_resolver:allow_all", "app.model_resolver:deny_get" }, "unconfigured")
            test.eq(result.kind, errors.PERMISSION_DENIED)
            test.is_false(result.retryable)
            test.eq(result.message, "not allowed to access contract: wippy.llm:model_resolver")
        end)
    end)
end

return { run_tests = test.run_cases(define_tests) }
