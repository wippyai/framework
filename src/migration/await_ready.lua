local runner = require("runner")
local migration_registry = require("migration_registry")

-- Entry owned by the migration module: it reads the migration entries and the
-- tracking table under the module's own policies on behalf of any caller. The
-- caller names a namespace; the databases are the target_db of that
-- namespace's migration entries.
local function run(args: any): (boolean?, any?)
    if type(args) ~= "table" or type(args.namespace) ~= "string" then
        return nil, errors.new({ kind = errors.INVALID, message = "namespace is required" })
    end
    local entries, find_err = migration_registry.find()
    if find_err then
        return nil, errors.new({ kind = errors.INTERNAL, retryable = true,
            message = "migrations cannot be read: " .. tostring(find_err) })
    end
    local prefix = args.namespace .. ":"
    local databases: { [string]: boolean } = {}
    for _, entry in ipairs(entries or {}) do
        local target = entry.meta and entry.meta.target_db
        if string.sub(tostring(entry.id), 1, #prefix) == prefix and type(target) == "string" then
            databases[target] = true
        end
    end
    for database_id in pairs(databases) do
        local ok, err = runner.setup(database_id):await({
            namespace = args.namespace,
            timeout_ms = args.timeout_ms,
        })
        if err then return nil, err end
    end
    return true, nil
end

return { run = run }
