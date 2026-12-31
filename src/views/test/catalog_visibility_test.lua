local test = require("test")
local http_client = require("http_client")
local json = require("json")
local security = require("security")

local API = "http://localhost:19086/api/public/"

local function get(path, token)
    local headers = {}
    if token then
        headers.Authorization = "Bearer " .. token
    end
    return assert(http_client.get(API .. path, { headers = headers }))
end

local function check_catalog(path, field, prefix, token, expected)
    local response = get(path, token)
    test.eq(response.status_code, 200)
    local body = assert(json.decode(response.body))
    test.is_true(body.success)
    test.eq(body.count, #body[field])

    local names = {}
    local entries: {[string]: any} = {}
    for _, entry in ipairs(body[field]) do
        if entry.id:sub(1, #prefix) == prefix then
            local name = entry.id:sub(#prefix + 1)
            names[#names + 1] = name
            entries[name] = entry
        end
    end
    table.sort(names)
    test.eq(table.concat(names, ","), expected)
    return entries
end

local function define_tests()
    test.describe("view catalog visibility", function()
        local roles = {
            {
                name = "member",
                policies = { "catalog_member_read" },
                components = "member",
                pages = "member",
                gated = false,
            },
            {
                name = "custom role",
                policies = { "catalog_member_read", "catalog_custom_read", "catalog_page_access" },
                components = "custom,member",
                pages = "custom,gated,member",
                gated = true,
            },
            {
                name = "admin",
                policies = { "catalog_admin_read", "catalog_page_access" },
                components = "admin,custom,member",
                pages = "admin,custom,gated,member",
                gated = true,
            },
        }

        for _, role in ipairs(roles) do
            test.it("uses the " .. role.name .. " registry and page grants", function()
                local store = assert(security.token_store("app:catalog_tokens"))
                local scope = assert(security.new_scope())
                for _, policy in ipairs(role.policies) do
                    scope = scope:with(assert(security.policy("app:" .. policy)))
                end
                local token = assert(store:create(assert(security.new_actor(role.name)), scope))

                check_catalog("components/list", "components", "app:catalog_component_", token, role.components)
                local auto = check_catalog("components/list?auto_register=true", "components",
                    "app:catalog_component_", token, "member")
                test.eq(auto.member.name, "@test/meta-page")
                check_catalog("pages/list", "pages", "app:catalog_page_", token, role.pages)

                local page = get("pages/app:catalog_page_gated", token)
                test.eq(page.status_code, role.gated and 200 or 401)
                local routes = assert(json.decode(get("pages/routes", token).body)).routes
                test.eq(routes["/catalog-gated/:part(.*)*"], role.gated and "app:catalog_page_gated" or nil)
            end)
        end

        test.it("gives an anonymous caller no fixture entries", function()
            check_catalog("components/list", "components", "app:catalog_component_", nil, "")
            check_catalog("pages/list", "pages", "app:catalog_page_", nil, "")
        end)
    end)
end

return { run = test.run_cases(define_tests) }
