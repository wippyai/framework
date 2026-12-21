local test = require("test")
local http_client = require("http_client")
local json = require("json")
local registry = require("registry")

local function request(method: string, path: string): any
    local gateway = registry.get("app:gateway")
    test.not_nil(gateway)
    local response, err = http_client.request(method, "http://127.0.0.1" .. gateway.data.addr .. path, { timeout = 5 })
    test.is_nil(err)
    return response
end

local function content_type(response: any): string
    return response.headers["Content-Type"] or response.headers["content-type"] or ""
end

local function define_tests()
    test.describe("facade unknown addresses", function()
        for _, method in ipairs({ "GET", "POST" }) do
            test.it("answers " .. method .. " of an unknown API address with 404 as JSON", function()
                local response = request(method, "/api/public/no-such-endpoint")
                test.eq(response.status_code, 404)
                test.contains(content_type(response), "application/json")
                local body, decode_err = json.decode(response.body)
                test.is_nil(decode_err)
                test.not_nil(body)
            end)
        end

        test.it("answers a page deep link with the shell", function()
            local response = request("GET", "/settings/profile")
            test.eq(response.status_code, 200)
            test.contains(content_type(response), "text/html")
        end)
    end)
end

local run = test.run_cases(define_tests)
return { run = run }
