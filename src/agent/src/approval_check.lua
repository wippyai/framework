local approval_guard = require("approval_guard")

local function check(request: { registry_id: string, args: any }): (any, any)
    local refused = approval_guard.check({ [approval_guard.CONTEXT_KEY] = true }, request.registry_id, request.args)
    if refused then return nil, refused end
    return true, nil
end

return { check = check }
