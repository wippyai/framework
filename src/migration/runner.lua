local sql = require("sql")
local time = require("time")
local funcs = require("funcs")
local repository = require("repository")
local registry_finder = require("migration_registry")

type RunnerResult = {
    status: string,
    migrations_found: number,
    migrations_applied: number,
    migrations_skipped: number,
    migrations_failed: number,
    migrations: {any},
    duration: number?,
}

type RunnerOptions = {
    tags: {string}?,
    allowed_ids: {string}?,
    count: number?,
}

type RollbackMigration = {
    id: string,
    applied_at: string,
    description: string?,
    registry_entry: table?,
}

local runner = {}

local function create_error(message: string): any
    return {
        status = "error",
        error = tostring(message)
    }
end

local function get_description(migration: any): any
    if migration.meta and migration.meta.description and migration.meta.description ~= "" then
        return migration.meta.description
    end
    if migration.comment and migration.comment ~= "" then
        return migration.comment
    end
    return ""
end

local function matches_migration_id(migration: any, wanted: string): boolean
    if migration.id == wanted then
        return true
    end
    for _, alias in ipairs(registry_finder.get_aliases(migration)) do
        if alias == wanted then
            return true
        end
    end
    return false
end

local function compare_applied(a: any, b: any): boolean
    local a_applied_at = tostring(a.applied_at or "")
    local b_applied_at = tostring(b.applied_at or "")
    if a_applied_at ~= b_applied_at then
        return a_applied_at < b_applied_at
    end
    return registry_finder.compare(a, b)
end

local function compare_rollback(a: RollbackMigration, b: RollbackMigration): boolean
    local a_applied_at = tostring(a.applied_at or "")
    local b_applied_at = tostring(b.applied_at or "")
    if a_applied_at ~= b_applied_at then
        return a_applied_at > b_applied_at
    end
    return registry_finder.compare(b.registry_entry or b, a.registry_entry or a)
end

local Runner = {}
Runner.__index = Runner

function runner.setup(database_id: string): any
    if not database_id then
        error("Database ID is required for migration runner setup")
    end

    local self = setmetatable({}, Runner)
    self.database_id = database_id

    return self
end

function Runner:find_migrations(options: RunnerOptions?): ({any}?, string?)
    options = options or {}

    local db, err = sql.get(tostring(self.database_id))
    if err then
        return nil, "Failed to connect to database: " .. tostring(err)
    end

    local db_type, type_err = db:type()
    if type_err then
        db:release()
        return nil, "Failed to determine database type: " .. tostring(type_err)
    end

    local init_ok, init_err = repository.init_tracking_table(db)
    if not init_ok then
        db:release()
        return nil, "Failed to initialize migration tracking table: " .. tostring(init_err)
    end

    local applied_migrations, applied_err = repository.get_migrations(db)
    if applied_err then
        db:release()
        return nil, "Failed to get applied migrations: " .. tostring(applied_err)
    end

    local applied_map = {}
    for _, m in ipairs(applied_migrations or {}) do
        applied_map[m.id] = m
    end

    local find_options: any = {
        target_db = tostring(self.database_id),
    }

    local migrations, find_err = registry_finder.find(find_options)
    if find_err then
        db:release()
        return nil, "Failed to find migrations: " .. tostring(find_err)
    end

    db:release()

    local aliases_ok, alias_err = registry_finder.validate_aliases(migrations)
    if not aliases_ok then
        return nil, "Invalid migration aliases: " .. tostring(alias_err)
    end

    -- Alias ownership belongs to the whole database, regardless of the
    -- execution filter. Let the registry retain its existing tag semantics.
    if options.tags and #options.tags > 0 then
        find_options.tags = options.tags
        migrations, find_err = registry_finder.find(find_options)
        if find_err then
            return nil, "Failed to find migrations: " .. tostring(find_err)
        end
    end

    local applied = {}
    local pending = {}

    for _, migration in ipairs(migrations) do
        local applied_row = applied_map[migration.id]
        if not applied_row then
            for _, alias in ipairs(registry_finder.get_aliases(migration)) do
                applied_row = applied_map[alias]
                if applied_row then
                    break
                end
            end
        end

        if applied_row then
            migration.applied = true
            migration.applied_at = applied_row.applied_at
            migration.applied_id = applied_row.id
            table.insert(applied, migration)
        else
            migration.applied = false
            migration.applied_at = nil
            migration.applied_id = nil
            table.insert(pending, migration)
        end
    end

    table.sort(applied, compare_applied)
    table.sort(pending, registry_finder.compare)

    local sorted = {}
    for _, m in ipairs(applied) do
        table.insert(sorted, m)
    end
    for _, m in ipairs(pending) do
        table.insert(sorted, m)
    end

    return sorted
end

function Runner:get_next_migration(options: RunnerOptions?): (any?, string?)
    local migrations, err = self:find_migrations(options)
    if err then
        return nil, err
    end

    if not migrations or #migrations == 0 then
        return nil, "No migrations found"
    end

    for _, migration in ipairs(migrations) do
        if not migration.applied then
            return migration
        end
    end

    return nil, "All migrations have been applied"
end

local function execute_migration(migration_id: string, options: any): any
    local executor = funcs.new()
    local result, exec_err = executor:call(migration_id, options)
    if exec_err then
        return {
            status = "error",
            error = "Failed to execute migration: " .. tostring(exec_err)
        }
    end

    if result.migrations and #result.migrations > 0 then
        return result.migrations[1]
    end

    return result
end

function Runner:run(options: RunnerOptions?): any
    options = options or {}

    local migrations, find_err = self:find_migrations(options)
    if find_err then
        return create_error(find_err)
    end

    if not migrations or #migrations == 0 then
        return {
            status = "complete",
            message = "No migrations found",
            migrations_found = 0,
            migrations_applied = 0,
            migrations_skipped = 0,
            migrations_failed = 0
        }
    end

    local results = {
        status = "running",
        migrations_found = #migrations,
        migrations_applied = 0,
        migrations_skipped = 0,
        migrations_failed = 0,
        migrations = {},
        skipped_details = {}
    }

    local start_time = time.now()

    for _, migration in ipairs(migrations) do
        if migration.applied then
            results.migrations_skipped = results.migrations_skipped + 1
            local skip_details = {
                id = migration.id,
                name = get_description(migration),
                reason = "Already applied",
                skip_type = "already_applied"
            }
            table.insert(results.skipped_details, skip_details)
            table.insert(results.migrations, {
                id = migration.id,
                status = "skipped",
                skip_type = "already_applied",
                reason = "Already applied",
                applied_at = migration.applied_at,
                applied_id = migration.applied_id,
                description = get_description(migration)
            })
            goto continue
        end

        local migration_options = {
            database_id = self.database_id,
            direction = "up",
            id = migration.id,
            aliases = registry_finder.get_aliases(migration)
        }

        local result = execute_migration(tostring(migration.id), migration_options)

        if result and result.status == "error" then
            results.migrations_failed = results.migrations_failed + 1
            table.insert(results.migrations, {
                id = migration.id,
                status = "error",
                error = result.error,
                description = get_description(migration)
            })

            results.status = "error"
            results.error = result.error
            break
        elseif result and result.status == "applied" then
            results.migrations_applied = results.migrations_applied + 1
            table.insert(results.migrations, {
                id = migration.id,
                status = "applied",
                description = get_description(migration),
                duration = result.duration
            })
        else
            results.migrations_skipped = results.migrations_skipped + 1

            local reason = result and result.reason or "Unknown"

            if result and result.skipped_reasons and #result.skipped_reasons > 0 then
                reason = result.skipped_reasons[1].reason
            end

            local skip_details = {
                id = migration.id,
                name = get_description(migration),
                reason = reason,
                skip_type = "other"
            }
            table.insert(results.skipped_details, skip_details)
            table.insert(results.migrations, {
                id = migration.id,
                status = "skipped",
                skip_type = "other",
                reason = reason,
                description = get_description(migration)
            })
        end

        ::continue::
    end

    local end_time = time.now()
    results.duration = end_time:sub(start_time):milliseconds() / 1000

    if results.status ~= "error" then
        results.status = "complete"
    end

    return results
end

function Runner:run_next(options: RunnerOptions?): any
    options = options or {}

    local migrations, err = self:find_migrations(options)
    if err then
        return create_error(err)
    end

    if not migrations or #migrations == 0 then
        return {
            status = "complete",
            message = "No migrations found",
            migrations_found = 0,
            migrations_applied = 0,
            migrations_skipped = 0,
            migrations_failed = 0
        }
    end

    local allowed_ids = options.allowed_ids or {}
    local target_migration = nil
    local skipped_migrations = {}

    for _, migration in ipairs(migrations) do
        if not migration.applied then
            if #allowed_ids > 0 then
                local is_allowed = false
                for _, allowed_id in ipairs(allowed_ids) do
                    if matches_migration_id(migration, allowed_id) then
                        is_allowed = true
                        break
                    end
                end

                if is_allowed then
                    target_migration = migration
                    break
                else
                    table.insert(skipped_migrations, {
                        id = migration.id,
                        name = get_description(migration),
                        reason = "Not in allowed IDs list",
                        skip_type = "other"
                    })
                end
            else
                target_migration = migration
                break
            end
        end
    end

    if not target_migration then
        local message = #skipped_migrations > 0
            and "No migrations in allowed list found"
            or "All migrations have been applied"

        return {
            status = "complete",
            message = message,
            migrations_found = #skipped_migrations,
            migrations_applied = 0,
            migrations_skipped = #skipped_migrations,
            migrations_failed = 0,
            migrations = {},
            skipped_details = skipped_migrations
        }
    end

    local results = {
        status = "running",
        migrations_found = 1 + #skipped_migrations,
        migrations_applied = 0,
        migrations_skipped = #skipped_migrations,
        migrations_failed = 0,
        migrations = {},
        skipped_details = skipped_migrations
    }

    local start_time = time.now()

    local migration_options = {
        database_id = self.database_id,
        direction = "up",
        id = target_migration.id,
        aliases = registry_finder.get_aliases(target_migration)
    }

    local result = execute_migration(tostring(target_migration.id), migration_options)

    if result and result.status == "error" then
        results.migrations_failed = 1
        table.insert(results.migrations, {
            id = target_migration.id,
            status = "error",
            error = result.error,
            description = get_description(target_migration)
        })
        results.status = "error"
        results.error = result.error
    elseif result and result.status == "applied" then
        results.migrations_applied = 1
        table.insert(results.migrations, {
            id = target_migration.id,
            status = "applied",
            description = get_description(target_migration),
            duration = result.duration
        })
    else
        results.migrations_skipped = results.migrations_skipped + 1

        local reason = result and result.reason or "Unknown"

        if result and result.skipped_reasons and #result.skipped_reasons > 0 then
            reason = result.skipped_reasons[1].reason
        end

        local skip_details = {
            id = target_migration.id,
            name = get_description(target_migration),
            reason = reason,
            skip_type = "other"
        }
        table.insert(results.skipped_details, skip_details)
        table.insert(results.migrations, {
            id = target_migration.id,
            status = "skipped",
            skip_type = "other",
            reason = reason,
            description = get_description(target_migration)
        })
    end

    local end_time = time.now()
    results.duration = end_time:sub(start_time):milliseconds() / 1000

    if results.status ~= "error" then
        results.status = "complete"
    end

    return results
end

function Runner:rollback(options: RunnerOptions?): any
    options = options or {}

    local db, err = sql.get(tostring(self.database_id))
    if err then
        return create_error("Failed to connect to database: " .. tostring(err))
    end

    local init_ok, init_err = repository.init_tracking_table(db)
    if not init_ok then
        db:release()
        return create_error("Failed to initialize migration tracking table: " .. tostring(init_err))
    end

    local rows, query_err = repository.get_migrations(db)
    if query_err then
        db:release()
        return create_error("Failed to get applied migrations: " .. tostring(query_err))
    end

    db:release()

    if not rows or #rows == 0 then
        return {
            status = "complete",
            message = "No migrations to roll back",
            migrations_found = 0,
            migrations_reverted = 0,
            migrations_skipped = 0,
            migrations_failed = 0
        }
    end

    local registry_entries, reg_err = registry_finder.find({ target_db = tostring(self.database_id) })
    if reg_err then
        return create_error("Failed to find migrations: " .. tostring(reg_err))
    end

    local aliases_ok, alias_err = registry_finder.validate_aliases(registry_entries)
    if not aliases_ok then
        return create_error("Invalid migration aliases: " .. tostring(alias_err))
    end

    local applied_migrations: {RollbackMigration} = {}
    local applied_map: {[string]: RollbackMigration} = {}
    for _, row in ipairs(rows) do
        if type(row) ~= "table" or type(row.id) ~= "string" then
            return create_error("Invalid applied migration record")
        end
        local description: string? = nil
        if type(row.description) == "string" then
            description = row.description
        end
        local record: RollbackMigration = {
            id = row.id,
            applied_at = tostring(row.applied_at or ""),
            description = description,
        }
        applied_map[row.id] = record
        table.insert(applied_migrations, record)
    end

    local candidates: {RollbackMigration} = {}
    local claimed: {[string]: boolean} = {}
    for _, entry in ipairs(registry_entries) do
        local aliases = registry_finder.get_aliases(entry)
        claimed[tostring(entry.id)] = true
        for _, alias in ipairs(aliases) do claimed[alias] = true end

        local row = applied_map[tostring(entry.id)]
        if not row then
            for _, alias in ipairs(aliases) do
                row = applied_map[alias]
                if row then break end
            end
        end
        if row then
            row.registry_entry = entry
            table.insert(candidates, row)
        end
    end

    for _, row in ipairs(applied_migrations) do
        if not claimed[tostring(row.id)] then
            local entry = registry_finder.get(row.id)
            if type(entry) == "table" then row.registry_entry = entry end
            table.insert(candidates, row)
        end
    end

    table.sort(candidates, compare_rollback)

    local allowed_ids = options.allowed_ids or {}

    if #allowed_ids > 0 then
        local filtered: {RollbackMigration} = {}
        for _, migration in ipairs(candidates) do
            for _, allowed_id in ipairs(allowed_ids) do
                if migration.id == allowed_id
                    or (migration.registry_entry and matches_migration_id(migration.registry_entry, allowed_id)) then
                    table.insert(filtered, migration)
                    break
                end
            end
        end

        if #filtered == 0 then
            return {
                status = "complete",
                message = "No migrations in allowed list found in applied migrations",
                migrations_found = 0,
                migrations_reverted = 0,
                migrations_skipped = 0,
                migrations_failed = 0
            }
        end

        candidates = filtered
    end

    local count = options.count or 1
    if count > #candidates then
        count = #candidates
    end

    local to_rollback: {RollbackMigration} = {}
    for i = 1, count do
        table.insert(to_rollback, candidates[i])
    end

    local results = {
        status = "running",
        migrations_found = #to_rollback,
        migrations_reverted = 0,
        migrations_skipped = 0,
        migrations_failed = 0,
        migrations = {},
        skipped_details = {}
    }

    local start_time = time.now()

    for _, migration in ipairs(to_rollback) do
        local call_target = tostring(migration.id)
        local migration_options: any = {
            database_id = self.database_id,
            direction = "down",
            id = migration.id
        }

        if migration.registry_entry then
            call_target = tostring(migration.registry_entry.id)
            migration_options.id = migration.registry_entry.id
            migration_options.aliases = registry_finder.get_aliases(migration.registry_entry)
        end

        local result = execute_migration(call_target, migration_options)

        if result and result.status == "error" then
            results.migrations_failed = results.migrations_failed + 1
            table.insert(results.migrations, {
                id = migration.id,
                status = "error",
                error = result.error,
                description = migration.description or ""
            })

            results.status = "error"
            results.error = result.error
            break
        elseif result and result.status == "reverted" then
            results.migrations_reverted = results.migrations_reverted + 1
            table.insert(results.migrations, {
                id = migration.id,
                status = "reverted",
                description = migration.description or "",
                duration = result.duration
            })
        else
            results.migrations_skipped = results.migrations_skipped + 1

            local reason = result and result.reason or "Unknown"

            if result and result.skipped_reasons and #result.skipped_reasons > 0 then
                reason = result.skipped_reasons[1].reason
            end

            local skip_details = {
                id = migration.id,
                name = migration.description or "",
                reason = reason,
                skip_type = "other"
            }
            table.insert(results.skipped_details, skip_details)
            table.insert(results.migrations, {
                id = migration.id,
                status = "skipped",
                skip_type = "other",
                reason = reason,
                description = migration.description or ""
            })
        end
    end

    local end_time = time.now()
    results.duration = end_time:sub(start_time):milliseconds() / 1000

    if results.status ~= "error" then
        results.status = "complete"
    end

    return results
end

local AWAIT_DEFAULT_TIMEOUT_MS = 600000
local AWAIT_DEFAULT_INTERVAL_MS = 100
local AWAIT_MAX_INTERVAL_MS = 2000

-- Blocks until every migration registered for this database (optionally only
-- ids in options.namespace) is recorded as applied. Answers (true, nil), or
-- (nil, err) with errors.TIMEOUT at the deadline and errors.INTERNAL when the
-- migrations cannot be read.
function Runner:await(options: any?): (boolean?, any?)
    options = options or {}
    local timeout_ms = options.timeout_ms or AWAIT_DEFAULT_TIMEOUT_MS
    local interval_ms = options.interval_ms or AWAIT_DEFAULT_INTERVAL_MS
    local prefix = options.namespace and (options.namespace .. ":") or nil
    local started = time.now()
    local pending_ids = {}

    while true do
        local migrations, find_err = self:find_migrations()
        if find_err then
            return nil, errors.new({
                message = "migrations cannot be read: " .. tostring(find_err),
                kind = errors.INTERNAL,
                retryable = true,
            })
        end

        pending_ids = {}
        for _, migration in ipairs(migrations or {}) do
            if not migration.applied and (not prefix or string.sub(migration.id, 1, #prefix) == prefix) then
                table.insert(pending_ids, migration.id)
            end
        end
        if #pending_ids == 0 then
            return true, nil
        end

        local waited_ms = time.now():sub(started):milliseconds()
        if waited_ms >= timeout_ms then
            return nil, errors.new({
                message = "migrations still pending after " .. tostring(waited_ms) .. "ms: " .. table.concat(pending_ids, ", "),
                kind = errors.TIMEOUT,
                retryable = true,
            })
        end

        local sleep_ms = math.min(interval_ms, timeout_ms - waited_ms)
        time.sleep(sleep_ms .. "ms")
        interval_ms = math.min(interval_ms * 2, AWAIT_MAX_INTERVAL_MS)
    end
end

function Runner:status(options: RunnerOptions?): any
    options = options or {}

    local migrations, find_err = self:find_migrations(options)
    if find_err then
        return create_error(find_err)
    end

    local status_report = {
        database_id = self.database_id,
        db_type = nil,
        total_migrations = #migrations,
        applied_migrations = 0,
        pending_migrations = 0,
        migrations = {}
    }

    local db, err = sql.get(tostring(self.database_id))
    if err then
        return create_error("Failed to connect to database: " .. tostring(err))
    end

    local db_type, type_err = db:type()
    if type_err then
        db:release()
        return create_error("Failed to determine database type: " .. tostring(type_err))
    end

    status_report.db_type = db_type
    db:release()

    for _, migration in ipairs(migrations) do
        local migration_status = {
            id = migration.id,
            description = get_description(migration),
            timestamp = migration.meta and migration.meta.timestamp or "",
            tags = migration.meta and migration.meta.tags or {},
            status = migration.applied and "applied" or "pending",
            applied_at = migration.applied_at,
            applied_id = migration.applied_id
        }

        if migration.applied then
            status_report.applied_migrations = status_report.applied_migrations + 1
        else
            status_report.pending_migrations = status_report.pending_migrations + 1
        end

        table.insert(status_report.migrations, migration_status)
    end

    return status_report
end

return runner
