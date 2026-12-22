local function typed(kind)
    return function()
        return nil, errors.new({ kind = kind, message = "the resolver answers " .. kind })
    end
end

local answers = {
    ["resolver-internal"] = typed(errors.INTERNAL),
    ["resolver-permission-denied"] = typed(errors.PERMISSION_DENIED),
    ["resolver-timeout"] = typed(errors.TIMEOUT),
    ["resolver-invalid"] = typed(errors.INVALID),
    ["resolver-unavailable"] = function()
        return nil, errors.new({ kind = errors.UNAVAILABLE, message = "The provider behind the class is unavailable" })
    end,
    ["resolver-not-found"] = function()
        return nil, errors.new({ kind = errors.NOT_FOUND, message = "No model is set up for the class" })
    end,
    ["resolver-text"] = function()
        return nil, "the resolver answers with text"
    end,
    ["resolver-raises"] = function()
        error("the resolver raises")
    end,
}

local function decline(args)
    local answer = answers[(args.model:gsub("^class:", ""))]
    if answer then return answer() end
    return nil
end

return { decline = decline }
