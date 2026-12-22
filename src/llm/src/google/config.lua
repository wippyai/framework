local base64 = require("base64")
local env = require("env")
local json = require("json")
local store = require("store")
local ctx = require("ctx")
local transport = require("transport")
local hash = require("hash")

local config = {
    _env = env,
    _ctx = ctx,
    _store = store,
}

config.OAUTH2_TOKEN_CACHE_KEY = "google_oauth2_token"
config.DEFAULT_CACHE_ID = "app:cache"
config.CLIENT_CONTRACT_ID = "wippy.llm.google:client_contract"

local function safe_ctx_get(ctx_key)
    local success, v = pcall(function() return config._ctx.get(ctx_key) end)

    if success then return v end
    return nil
end

local function get_value(key, default_env_var)
    -- Check for direct value first
    local ctx_value = safe_ctx_get(key)
    if ctx_value and ctx_value ~= "" then
        return ctx_value, "context." .. key
    end

    -- Check for env variable reference
    local env_key_value = safe_ctx_get(key .. "_env")
    if env_key_value and env_key_value ~= "" then
        local env_value = config._env.get(tostring(env_key_value))
        if env_value and env_value ~= "" then
            return env_value, tostring(env_key_value)
        end
    end

    -- Use default env variable
    local env_value = config._env.get(default_env_var)
    if env_value and env_value ~= "" then
        return env_value, default_env_var
    end

    return nil
end

local function get_credentials()
    local credentials = get_value("google_credentials", "GOOGLE_CREDENTIALS")
    if not credentials then
        error("Google credentials are missing. Please set the `GOOGLE_CREDENTIALS` environment variable.")
    end
    local decoded = base64.decode(credentials)
    if not decoded or decoded == "" then
        error("Failed to decode Google credentials from base64.")
    end

    local parsed, err = json.decode(decoded)
    if err then
        error("Failed to parse Google credentials JSON: " .. tostring(err))
    end

    return parsed
end

function config.has_credentials()
    return pcall(get_credentials)
end

function config.get_token_uri()
    return get_credentials().token_uri
end

function config.get_client_email()
    return get_credentials().client_email
end

function config.get_private_key_id()
    return get_credentials().private_key_id
end

function config.get_private_key()
    return get_credentials().private_key
end

function config.get_oauth2_cache_key(): (string?, string?)
    local ok, credentials = pcall(get_credentials)
    if not ok or type(credentials) ~= "table" then return nil, "Google OAuth2 credentials are unavailable" end
    if type(credentials.client_email) ~= "string" or credentials.client_email == ""
        or type(credentials.token_uri) ~= "string" or credentials.token_uri == ""
        or (credentials.private_key_id ~= nil and type(credentials.private_key_id) ~= "string") then
        return nil, "Google OAuth2 credentials require client_email and token_uri"
    end
    -- Hash public credential identity only. Private key material never becomes
    -- a cache key; key rotation and a changed issuer select a fresh entry.
    local identity = json.encode({credentials.client_email, credentials.token_uri, credentials.private_key_id or ""})
    local digest, digest_err = hash.sha256(identity)
    if digest_err then return nil, tostring(digest_err) end
    return config.OAUTH2_TOKEN_CACHE_KEY .. ":v2:" .. digest, nil
end

function config.get_oauth2_token()
    local key, key_err = config.get_oauth2_cache_key()
    if not key then return nil, key_err end
    local store_instance, err = config._store.get(config._env.get("APP_CACHE") or config.DEFAULT_CACHE_ID)
    if err then
        return nil, "Failed to access cache store: " .. tostring(err)
    end

    local token, read_err = store_instance:get(key)
    store_instance:release()
    if read_err and errors.is(read_err, errors.NOT_FOUND) then return nil, nil end
    return token, read_err
end

function config.get_gemini_api_key()
    return get_value("api_key", "GEMINI_API_KEY")
end

function config.get_project_id()
    local project = get_value("project", "VERTEX_AI_PROJECT")
    if project then
        return project
    end
    return get_credentials().project_id
end

function config.get_vertex_base_url(location)
    location = location or config.get_vertex_location()

    local prefix_location = location == "global" and "" or location .. "-"

    return string.format(get_value("base_url", "VERTEX_AI_BASE_URL") or "%saiplatform.googleapis.com", prefix_location)
end

function config.get_vertex_location()
    return get_value("location", "VERTEX_AI_LOCATION")
end

function config.get_vertex_timeout()
    return transport.config_timeout({ timeout = safe_ctx_get("timeout"),
        timeout_env = safe_ctx_get("timeout_env") }, config._env, "VERTEX_AI_TIMEOUT", 600)
end

function config.get_retry(): transport.Retry?
    return transport.normalize_retry(safe_ctx_get("retry"))
end

function config.get_deadline_at(): number?
    return tonumber(safe_ctx_get("deadline_at"))
end

function config.get_generative_ai_base_url()
    return get_value("base_url", "GEN_AI_API_BASE_URL")
end

function config.get_generative_ai_timeout()
    return transport.config_timeout({ timeout = safe_ctx_get("timeout"),
        timeout_env = safe_ctx_get("timeout_env") }, config._env, "GEN_AI_TIMEOUT", 600)
end

return config
