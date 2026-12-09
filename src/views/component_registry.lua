local registry = require("registry")
local security = require("security")
local env = require("env")

type ComponentInfo = {
    id: string,
    name: string?,
    title: string?,
    description: string?,
    tag_name: string?,
    base_path: string?,
    entry_point: string?,
    auto_register: boolean,
    secure: boolean,
    announced: boolean,
    url: string?,
    props: any?,
    events: any?,
    css: any?,
}

local components = {}

-- Extract component-specific metadata from a registry entry
local function extract_component_info(entry)
    local meta = entry.meta
    return {
        id = entry.id,
        -- Raw YAML values (may be nil when omitted). Defaults are applied
        -- by the projection's final-fallback chain, NOT here — empty string
        -- is truthy in Lua and would prevent the bundled-meta fallback
        -- from running.
        name = meta.name,
        title = meta.title,
        description = meta.description,
        tag_name = meta.tag_name,
        base_path = meta.base_path,
        -- Raw YAML entry_point (may be nil when omitted). The legacy
        -- ComponentResponse shape expected "index.js" as a default — that
        -- default is now applied by callers (find_by_tag / list_components)
        -- via bundled_meta.project_component_response's fallback chain, NOT
        -- here. Keeping it raw at this layer is what makes YAML-first
        -- priority work — a missing YAML field MUST be distinguishable
        -- from a YAML field with the default value, so the bundled
        -- wippy-meta.json's wippy.path / browser can fill in.
        entry_point = meta.entry_point,
        auto_register = meta.auto_register or false,
        secure = meta.secure or false,
        announced = meta.announced or meta.public or false,
        url = meta.url or meta.public_url,
        props = meta.props,
        events = meta.events,
        -- Raw `meta.css` (CSS parts and custom properties). Validated and merged
        -- with the bundle's wippy.css by bundled_meta.project_css_block.
        css = meta.css,
    }
end

-- Find all view components in the registry
function components.find_all()
    local entries, err = registry.find({
        ["meta.type"] = "view.component"
    })

    if err then
        return nil, "Failed to find view components: " .. tostring(err)
    end

    if not entries or #entries == 0 then
        return {}
    end

    local components_list = {}
    for _, entry in ipairs(entries) do
        if entry.meta then
            table.insert(components_list, extract_component_info(entry))
        end
    end

    table.sort(components_list, function(a, b)
        -- Names are optional because bundled metadata can provide them later.
        -- Keep the projection raw while making discovery safe and stable.
        local a_name = type(a.name) == "string" and a.name or ""
        local b_name = type(b.name) == "string" and b.name or ""
        if a_name == b_name then
            return tostring(a.id) < tostring(b.id)
        end
        return a_name < b_name
    end)

    return components_list
end

-- Get a single component by ID
function components.get(component_id)
    if not component_id then
        return nil, "Component ID is required"
    end

    local entry, err = registry.get(component_id)
    if err or not entry then
        return nil, "Component not found: " .. (err or "unknown error")
    end

    local meta_type = entry.meta and entry.meta.type
    if meta_type ~= "view.component" then
        return nil, "Invalid component type for ID: " .. component_id
    end

    return extract_component_info(entry)
end

-- Find a single view.component by its meta.tag_name. Returns the first match
-- (registry tag_name SHOULD be unique across announced components, but the
-- registry does not enforce uniqueness — caller must accept first-wins).
-- Returns nil + error string if missing arg, query error, or no match.
function components.find_by_tag_name(tag_name)
    if not tag_name or tag_name == "" then
        return nil, "Tag name is required"
    end

    local entries, err = registry.find({
        ["meta.type"] = "view.component",
        ["meta.tag_name"] = tag_name,
    })

    if err then
        return nil, "Failed to query registry: " .. tostring(err)
    end

    if not entries or #entries == 0 then
        return nil, "No view.component registered for tag: " .. tag_name
    end

    return extract_component_info(entries[1])
end

-- Resolve a component URL to its project root with trailing slash, as
-- declared: a path on this server (e.g. "/app/wc/wippy-monaco/") or an
-- absolute URL of a remote component. When base_path is set, it is appended.
function components.resolve_base_path(component)
    local base = component.url or ""

    -- Append base_path to get the project root
    local base_path = component.base_path or ""
    if base_path ~= "" then
        if not base:match("/$") then
            base = base .. "/"
        end
        base = base .. base_path
    end

    if base ~= "" and not base:match("/$") then
        base = base .. "/"
    end

    return base
end

-- Resolve a component URL to an absolute base URL with trailing slash.
-- When base_path is set, it is appended to the URL to form the project root.
-- Entry point paths are relative to this resolved base.
function components.resolve_base_url(component)
    local base_url = components.resolve_base_path(component)

    local origin = env.get("PUBLIC_API_URL") or ""

    if origin ~= "" and base_url ~= "" and not base_url:match("^https?://") then
        base_url = origin .. base_url
    end

    return base_url
end

-- Check if the current actor can access a component
function components.can_access(component)
    if not component.secure then
        return true
    end

    local actor = security.actor()
    local scope = security.scope()

    if not actor or not scope then
        return false
    end

    local resource_id = "component:" .. component.id
    return security.can("view", resource_id)
end

return components
