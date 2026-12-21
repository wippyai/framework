-- static_meta.lua
--
-- Finds the http.static mount that serves a view entry's URL path on this
-- server, and reads the entry's wippy-meta.json from that mount's
-- filesystem. The choice follows how the runtime's HTTP server serves
-- `<path>wippy-meta.json`:
--
-- - Each http.static entry is mounted on the server in its `meta.server`,
--   as the subtree pattern `<path>/` of a Go ServeMux. ServeMux cleans the
--   request path and picks the longest matching pattern.
-- - A plain mount serves the rest of the path below the mount from its
--   `fs`. A `spa: true` mount serves the whole request path from its `fs`,
--   and answers the index file when that file is missing.
-- - The `directory` field of http.static is not used by the runtime.
-- - An endpoint that could handle the metadata GET makes the choice
--   ambiguous here; HTTP resolves its precedence and applies its middleware.
--
-- Views reads the file only when it can be sure the HTTP server would serve
-- the same file without further checks. In every other case it reports a
-- reason, and bundled_meta fetches the file over HTTP instead.
--
-- Only the wippy.views:read_static_meta function may open filesystems
-- (policy wippy.views:public_metadata_fs_runtime). The views API handlers
-- call that function, so they never hold fs.get themselves.

local fs = require("fs")
local registry = require("registry")

local M = {}

local META_FILE = "wippy-meta.json"

-- The views API endpoint whose router names the HTTP server that serves
-- the views API. Browsers load page files from PUBLIC_API_URL, the public
-- address of that same server.
local API_ENTRY = "wippy.views.api:render"

-- A wippy-meta.json larger than this is refused instead of read.
M.MAX_FILE_BYTES = 1024 * 1024

-- Middleware that decides neither who may read a file nor what it contains.
-- A mount with any other middleware (token_auth, resource_firewall,
-- sendfile, ...) is read over HTTP, so the server applies it.
local CONTENT_NEUTRAL_MIDDLEWARE = {
    cors = true,
    compress = true,
    real_ip = true,
    metrics = true,
    ratelimit = true,
}

-- Why the file is fetched over HTTP instead; bundled_meta logs the reason.
M.REASON = {
    remote = "the entry URL is on another host",
    encoded = "the entry path is URL-encoded",
    placeholder = "an http.static path on this server uses a placeholder that views cannot resolve",
    no_mount = "no http.static mount on this server serves the path",
    ambiguous = "more than one http.static mount could serve the path",
    middleware = "the http.static mount for the path uses middleware that only the HTTP server applies",
    catch_all = "only the catch-all / mount matches the path and it has no such file",
    route = "an HTTP endpoint may handle the metadata path instead of the static mount",
    routing = "HTTP endpoint routing could not be resolved safely",
}

-- Clean a URL path the way Go's ServeMux does before it routes a request:
-- collapse repeated slashes and resolve "." and ".." segments. Keeps a
-- trailing slash. An entry with only `base_path: /x` resolves to "//x/",
-- which browsers reach through the server's redirect to "/x/".
function M.clean_path(p: string): string
    local parts: {string} = {}
    for segment in p:gmatch("[^/]+") do
        if segment == ".." then
            if #parts > 0 then
                table.remove(parts)
            end
        elseif segment ~= "." then
            table.insert(parts, segment)
        end
    end
    local cleaned = "/" .. table.concat(parts, "/")
    if #parts > 0 and p:sub(-1) == "/" then
        cleaned = cleaned .. "/"
    end
    return cleaned
end

-- Qualify a relative registry ID (`fs: ui_static_fs`) with the namespace of
-- the entry that declares it, as the runtime does.
local function qualify_id(entry_id: string, relative_id: string): string
    if relative_id:find(":", 1, true) then
        return relative_id
    end
    return registry.parse_id(entry_id).ns .. ":" .. relative_id
end

-- SPA mode as the runtime decodes it: the legacy `options.spa` (bool, or
-- the string "true") wins over `static_options.spa` when it is set.
local function is_spa(data: any): boolean
    local legacy: any = nil
    if type(data.options) == "table" then
        legacy = data.options.spa
    end
    if type(legacy) == "boolean" then
        return legacy
    end
    if type(legacy) == "string" then
        return legacy == "true"
    end
    return type(data.static_options) == "table" and data.static_options.spa == true
end

-- Names of the mount's middleware that may change who reads the file or
-- what it contains, or nil when there is none.
local function guarding_middleware(data: any): string?
    if type(data.middleware) ~= "table" then
        return nil
    end
    local names: {string} = {}
    for _, name in ipairs(data.middleware) do
        if not CONTENT_NEUTRAL_MIDDLEWARE[tostring(name)] then
            table.insert(names, tostring(name))
        end
    end
    if #names == 0 then
        return nil
    end
    return table.concat(names, ", ")
end

-- The HTTP server that serves the views API: the server of the router that
-- the wippy.views api_router requirement points at. Nil when it cannot be
-- resolved.
function M.api_server(): string?
    local render = registry.get(API_ENTRY)
    local router_id = render and render.meta and render.meta.router
    if type(router_id) ~= "string" or router_id == "" then
        return nil
    end
    router_id = qualify_id(API_ENTRY, router_id)
    local router = registry.get(router_id)
    local server = router and router.meta and router.meta.server
    if type(server) ~= "string" or server == "" then
        return nil
    end
    return qualify_id(router_id, server)
end

-- Pick the mount that the HTTP server would use for `<base_path>wippy-meta.json`.
-- `entries` are http.static registry entries. `server` limits the choice
-- to that HTTP server; without it, any second server makes the choice
-- ambiguous. Returns { id, fs, file, catch_all, spa } or nil and a reason
-- from M.REASON.
function M.select_mount(entries: {any}, base_path: string, server: string?): (any, string?)
    if base_path:sub(1, 1) ~= "/" then
        return nil, M.REASON.remote
    end
    if base_path:find("%", 1, true) then
        return nil, M.REASON.encoded
    end
    local path = M.clean_path(base_path)

    local best_len = -1
    local found: {any} = {}
    local servers: {[string]: boolean} = {}
    local server_count = 0
    for _, entry in ipairs(entries) do
        local data: any = entry.data or {}
        local meta: any = entry.meta or {}
        local id = tostring(entry.id)
        local mount, fs_id = data.path, data.fs
        local mount_server = type(meta.server) == "string" and meta.server ~= "" and qualify_id(id, meta.server) or nil
        if mount_server and not servers[mount_server] then
            servers[mount_server] = true
            server_count = server_count + 1
        end
        if (server == nil or mount_server == server)
            and type(mount) == "string" and mount:sub(1, 1) == "/"
            and type(fs_id) == "string" and fs_id ~= "" then
            if mount:find("${", 1, true) then
                return nil, M.REASON.placeholder
            end
            -- "/app/keeper" and "/app/keeper/" mount the same subtree; "/" becomes "".
            local prefix = (mount:gsub("/+$", ""))
            local len = #prefix
            if len >= best_len and path:sub(1, len + 1) == prefix .. "/" then
                if len > best_len then
                    best_len = len
                    found = {}
                end
                table.insert(found, { id = id, fs = qualify_id(id, fs_id), data = data, len = len,
                    server = mount_server })
            end
        end
    end

    if server == nil and server_count > 1 then
        return nil, M.REASON.ambiguous
    end
    if #found == 0 then
        return nil, M.REASON.no_mount
    end
    if #found > 1 then
        return nil, M.REASON.ambiguous
    end

    local mount = found[1]
    local guard = guarding_middleware(mount.data)
    if guard then
        return nil, M.REASON.middleware .. " (" .. guard .. ")"
    end
    local spa = is_spa(mount.data)
    return {
        id = mount.id,
        fs = mount.fs,
        server = mount.server,
        -- The SPA handler serves the whole request path from its
        -- filesystem; a plain mount serves the path below the mount.
        file = (spa and path:sub(2) or path:sub(mount.len + 2)) .. META_FILE,
        catch_all = mount.len == 0,
        spa = spa,
    }, nil
end

-- A conservative path match, not a second implementation of ServeMux
-- precedence. If an endpoint could answer this GET, let HTTP choose between
-- it and the static mount and apply the endpoint's middleware. Unknown or
-- encoded pattern syntax is ambiguous, so it also goes through HTTP.
local function may_match(pattern: string, path: string): boolean
    if pattern:sub(1, 1) ~= "/" or pattern:find("%", 1, true)
        or pattern:find("${", 1, true) then
        return true
    end
    -- Most endpoints are unrelated literal paths. Reject those before
    -- allocating segment arrays or parsing wildcard syntax for every file.
    local wildcard = pattern:find("{", 1, true)
    local prefix = wildcard and pattern:sub(1, wildcard - 1) or pattern
    if path:sub(1, #prefix) ~= prefix then return false end
    if not wildcard and not pattern:find("}", 1, true) then
        return pattern:sub(-1) == "/" or pattern == path
    end
    if M.clean_path(pattern) ~= pattern then return true end
    local segments, actual = {}, {}
    for segment in (pattern:sub(2) .. "/"):gmatch("(.-)/") do
        table.insert(segments, segment)
    end
    for segment in (path:sub(2) .. "/"):gmatch("(.-)/") do
        table.insert(actual, segment)
    end
    for index, segment in ipairs(segments) do
        if segment == "" and index == #segments then
            return true -- a trailing slash is a subtree pattern
        elseif segment == "{$}" then
            return index == #segments and actual[index] == "" and #actual == index
        elseif segment:sub(1, 1) == "{" and segment:sub(-1) == "}" then
            if segment:sub(-4) == "...}" then return true end
            if actual[index] == nil or actual[index] == "" then return false end
        elseif segment:find("{", 1, true) or segment:find("}", 1, true) then
            return true
        elseif segment ~= actual[index] then
            return false
        end
    end
    return #actual == #segments
end

-- A literal endpoint path must be a suffix of prefix + path, regardless of
-- which router declares it. Skip unrelated literals before resolving IDs.
local function suffix_may_match(route: any, path: string): boolean
    if type(route) ~= "string" or route == "" or route:sub(-1) == "/"
        or route:find("{", 1, true) or route:find("}", 1, true)
        or route:find("%", 1, true) then
        return true
    end
    return path:sub(-#route) == route
end

-- Routers contribute their prefix, server and middleware to each endpoint;
-- the runtime registers prefix + endpoint path directly in the server mux.
-- A router prefix by itself does not mount a subtree. In particular, an
-- endpoint on a root router can still override a deeply mounted static file.
function M.route_conflict(endpoints: {any}, routers: {[string]: any}, base_path: string,
    server: string?): (boolean, string?)
    local path = M.clean_path(base_path .. "/" .. META_FILE)
    for _, entry in ipairs(endpoints) do
        local data, meta = entry.data or {}, entry.meta or {}
        -- HEAD-only and other method-specific endpoints cannot handle a GET.
        if (data.method == nil or data.method == "" or data.method == "GET")
            and suffix_may_match(data.path, path) then
            local router_id = meta.router
            if type(router_id) ~= "string" or router_id == "" then
                return true, M.REASON.routing
            end
            local router = routers[qualify_id(tostring(entry.id), router_id)]
            local router_server = router and router.meta and router.meta.server
            if type(router_server) ~= "string" or router_server == "" then
                return true, M.REASON.routing
            end
            router_server = qualify_id(tostring(router.id), router_server)
            if server == nil or router_server == server then
                local prefix = router.data and router.data.prefix or ""
                if type(prefix) ~= "string" or type(data.path) ~= "string" then
                    return true, M.REASON.routing
                end
                -- Match the runtime's buildPattern: remove one trailing slash
                -- from the prefix, then concatenate the endpoint path.
                local pattern = prefix:gsub("/$", "") .. data.path
                if may_match(pattern, path) then return true, M.REASON.route end
            end
        end
    end
    return false, nil
end

-- The registry the lookup reads; tests replace it to count scans.
M._registry = registry

-- resolve_mount answers (mount, reason, failure): reason is a decision about the
-- base path; failure is set when the registry could not be read, which decides nothing.
local function resolve_mount(base_path: string): (any, string?, boolean)
    if base_path:sub(1, 1) ~= "/" then
        return nil, M.REASON.remote, false
    end
    local entries, err = M._registry.find({ [".kind"] = "http.static" })
    if err or not entries then
        return nil, "the registry could not list http.static entries (" .. tostring(err or "no result") .. ")", true
    end
    local mount, reason = M.select_mount(entries, base_path, M.api_server())
    if not mount then return nil, reason, false end

    local endpoints, endpoint_err = M._registry.find({ [".kind"] = "http.endpoint" })
    if endpoint_err or not endpoints then return nil, M.REASON.routing, true end
    if #endpoints > 0 then
        local router_entries, router_err = M._registry.find({ [".kind"] = "http.router" })
        if router_err or not router_entries then return nil, M.REASON.routing, true end
        local routers = {}
        for _, router in ipairs(router_entries) do routers[tostring(router.id)] = router end
        local conflict, routing_reason = M.route_conflict(endpoints, routers, base_path, mount.server)
        if conflict then return nil, routing_reason, false end
    end
    return mount, nil, false
end

-- Decisions of find_mount for one registry version. A lookup lists every
-- http.static, http.endpoint and http.router entry, and /components asks
-- once per component, so each answer is kept until the registry version
-- changes. A failed registry read is not a decision and is not kept.
local decided_version: string? = nil
local decided: {[string]: {mount: any, reason: string?}} = {}

-- Find the mount for a base path among this server's http.static entries.
function M.find_mount(base_path: string): (any, string?)
    local version = M._registry.current_version()
    if not version then
        local mount, reason = resolve_mount(base_path)
        return mount, reason
    end
    local version_id = tostring(version:id())
    if version_id ~= decided_version then
        decided_version, decided = version_id, {}
    end
    local known = decided[base_path]
    if known then
        return known.mount, known.reason
    end
    local mount, reason, failure = resolve_mount(base_path)
    if not failure then
        decided[base_path] = { mount = mount, reason = reason }
    end
    return mount, reason
end

-- Read the mount's wippy-meta.json. Returns a table with `status`:
--   "found"       `body` holds the file;
--   "missing"     the mount has no such file (an entry without bundled meta);
--   "error"       `err` says why the file could not be read;
--   "unavailable" `reason` says why the caller should fetch over HTTP.
-- `source` names the filesystem and file.
function M.read(mount: any, max_bytes: number?): any
    local limit = max_bytes or M.MAX_FILE_BYTES
    local source = mount.fs .. "/" .. mount.file
    local volume, get_err = fs.get(mount.fs)
    if not volume then
        return {
            status = "unavailable",
            reason = "the mount filesystem " .. mount.fs .. " could not be opened (" .. tostring(get_err) .. ")",
            source = source,
        }
    end

    -- The runtime reports every stat failure as "not found", so a permission
    -- or I/O error on the file also looks like a missing file here.
    local info = volume:stat(mount.file)
    if not info then
        if mount.catch_all then
            -- A route on this server may serve the path instead of the
            -- catch-all mount, so only HTTP can tell.
            return { status = "unavailable", reason = M.REASON.catch_all, source = source }
        end
        return { status = "missing", source = source }
    end
    if info.is_dir then
        return { status = "error", err = "the path is a directory", source = source }
    end
    if type(info.size) == "number" and info.size > limit then
        return { status = "error", err = "the file is larger than " .. tostring(limit) .. " bytes", source = source }
    end

    local body, read_err = volume:readfile(mount.file)
    if read_err then
        return { status = "error", err = "cannot read the file (" .. tostring(read_err) .. ")", source = source }
    end
    return { status = "found", body = body, source = source }
end

-- Find the mount and read the file: what wippy.views:read_static_meta runs.
function M.load(base_path: string): any
    local mount, reason = M.find_mount(base_path)
    if not mount then
        return { status = "unavailable", reason = reason }
    end
    return M.read(mount)
end

return M
