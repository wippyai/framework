-- Reads the `approval` field of a tool's meta and decides whether one call
-- of the tool asks for the person's approval. Pure: no registry, no storage.
--
-- Forms:
--   approval: required                       short form
--   approval: tool_asks_user                 the tool's own consent UI
--   approval: true | false
--   approval:                                object form
--     required: true
--     approve_all: true | false              whether Approve all may cover the tool
--     title: "Send the offer"                what the card asks for, instead of the tool's title
--     summary: "Send mail to {to}: {subject}"   the card's sentence (a template)
--     note: "Mail cannot be recalled."       a short reason shown with the card
--                                            title, summary and note may each be a map from a
--                                            `when` value to its text
--     names: "app.mail:approval_names"       a function that names the objects the arguments
--                                            refer to, for {id:name} in the sentence
--     when: { action: [delete_issue] }       ask only when this argument is one of the values
--
-- read() never fails: tool metadata belongs to the tool author, and a mistake
-- there must not stop the turn. It fails closed instead and reports why in
-- `warnings` for the caller to log:
--   - an unknown string in the short form marks the tool as required;
--   - the object form marks the tool when `required` is true or `when` is
--     present; a non-boolean `required` marks it;
--   - a non-boolean `approve_all` marks the tool and reads as false;
--   - a malformed `when` marks the tool for every call (when_invalid);
--   - a malformed `title`, `summary` or `note` is dropped; the card uses its default text;
--   - a malformed `names` is dropped; the card shows the arguments as they are;
--   - unknown object keys are ignored, so a tool written for a later phase
--     still asks.
--
-- asks(meta, args, input_schema) is the one rule for "does this call ask";
-- the schema may be a table or JSON text.
-- A `when` names one argument whose input schema declares a string `enum`,
-- and values from that enum. The call asks when the argument is one of the
-- listed values, or anything other than an exact member of the enum
-- (missing, not a string, other case, padded). When the schema does not back
-- the `when` (no enum, a listed value outside it), every call asks.
--
-- summary_for and note_for give the author's text for one call. For a tool
-- with `when` they answer only for a listed action; any other call keeps the
-- card's automatic line and the registry description.
local json = require("json")

local approval_meta = {}

approval_meta.SHORT_REQUIRED = "required"
approval_meta.SHORT_TOOL_ASKS_USER = "tool_asks_user"

local KNOWN_KEYS = { required = true, approve_all = true, title = true, summary = true, note = true, names = true, when = true }

local function text(value: any): string?
    if type(value) ~= "string" or not value:match("%S") then return nil end
    return value
end

-- The strings of a list whose keys are exactly 1..n, or nil.
local function string_list(value: any): {string}?
    if type(value) ~= "table" then return nil end
    local count = 0
    for _ in pairs(value) do count = count + 1 end
    if count == 0 then return nil end
    local out = {}
    for index = 1, count do
        if type(value[index]) ~= "string" then return nil end
        out[index] = value[index]
    end
    return out
end

-- { argument, values } of a well-formed when, or nil.
local function read_when(when: any): any
    if type(when) ~= "table" then return nil end
    local argument, values, count = nil, nil, 0
    for key, value in pairs(when) do
        count = count + 1
        argument, values = key, value
    end
    if count ~= 1 or type(argument) ~= "string" or argument == "" then return nil end
    local list = string_list(values)
    if not list then return nil end
    return { argument = argument, values = list }
end

-- What the card does without a text the author got wrong.
local FALLBACK = {
    title = "the card uses the tool's title",
    summary = "the card uses its default line",
    note = "it is not shown",
}

-- A text of the card: a string, or (with a valid when) a map from listed
-- values to strings.
local function read_text(field: string, value: any, when: any): (any, string?)
    local single = text(value)
    if single then return single, nil end
    local name, fallback = "meta.approval." .. field, "; " .. FALLBACK[field]
    if type(value) ~= "table" then return nil, name .. " must be a text or a map of texts" .. fallback end
    if not when then return nil, name .. " as a map needs a valid when" .. fallback end
    local out, count = {}, 0
    for key, item in pairs(value) do
        if type(key) ~= "string" or not text(item) then
            return nil, name .. " map values must be texts" .. fallback
        end
        out[key] = item
        count = count + 1
    end
    if count == 0 then return nil, name .. " map is empty" .. fallback end
    return out, nil
end

-- Returns { required, approve_all, tool_asks_user?, title?, summary?, note?,
-- names?, when?, when_invalid, warnings }. approve_all nil means "tool option absent".
function approval_meta.read(meta: any): any
    local out: any = { required = false, approve_all = nil, when_invalid = false, warnings = {} }
    local approval = type(meta) == "table" and meta.approval or nil
    if approval == nil then return out end

    if approval == true then
        out.required = true
        return out
    end
    if approval == false then return out end

    if type(approval) == "string" then
        if approval == approval_meta.SHORT_TOOL_ASKS_USER then
            out.tool_asks_user = true
            return out
        end
        out.required = true
        if approval ~= approval_meta.SHORT_REQUIRED then
            out.warnings[#out.warnings + 1] = "meta.approval '" .. approval
                .. "' is not a known short form; the tool is treated as required"
        end
        return out
    end

    if type(approval) ~= "table" then
        out.required = true
        out.warnings[#out.warnings + 1] = "meta.approval must be a string or an object; the tool is treated as required"
        return out
    end

    if approval.tool_asks_user ~= nil or approval.type == approval_meta.SHORT_TOOL_ASKS_USER then
        out.required = true
        out.warnings[#out.warnings + 1] = "meta.approval tool_asks_user accepts only the short string; the tool is treated as required"
        return out
    end

    local unknown = {}
    for key in pairs(approval) do
        if not KNOWN_KEYS[key] then unknown[#unknown + 1] = tostring(key) end
    end
    table.sort(unknown)
    for _, key in ipairs(unknown) do
        out.warnings[#out.warnings + 1] = "meta.approval." .. key .. " is not known and is ignored"
    end

    local required = approval.required
    if required == true then
        out.required = true
    elseif required ~= nil and required ~= false then
        out.required = true
        out.warnings[#out.warnings + 1] = "meta.approval.required must be a boolean; the tool is treated as required"
    end

    local approve_all = approval.approve_all
    if approve_all == true or approve_all == false then
        out.approve_all = approve_all
    elseif approve_all ~= nil then
        out.required = true
        out.approve_all = false
        out.warnings[#out.warnings + 1] = "meta.approval.approve_all must be a boolean; the tool is treated as required and Approve all is not offered"
    end

    if approval.when ~= nil then
        out.required = true
        out.when = read_when(approval.when)
        if not out.when then
            out.when_invalid = true
            out.warnings[#out.warnings + 1] = "meta.approval.when must name one argument and a list of its values; every call asks"
        end
    end

    for _, field in ipairs({ "title", "summary", "note" }) do
        if approval[field] ~= nil then
            local value, warning = read_text(field, approval[field], out.when)
            out[field] = value
            if warning then out.warnings[#out.warnings + 1] = warning end
        end
    end

    local names = approval.names
    if type(names) == "string" and names:match("^[^%s:]+:[^%s:]+$") then
        out.names = names
    elseif names ~= nil then
        out.warnings[#out.warnings + 1] = "meta.approval.names must be the id of a function; the card shows the arguments as they are"
    end
    return out
end

-- The string members of a property's enum as a set, or nil when the schema
-- (a table or JSON text) declares no usable enum for `argument`.
local function enum_of(input_schema: any, argument: string): {[string]: boolean}?
    if type(input_schema) == "string" then
        local decoded, err = json.decode(input_schema)
        if err then return nil end
        input_schema = decoded
    end
    local properties = type(input_schema) == "table" and input_schema.properties or nil
    local property = type(properties) == "table" and properties[argument] or nil
    local enum = type(property) == "table" and property.enum or nil
    if type(enum) ~= "table" or #enum == 0 then return nil end
    local set = {}
    for _, member in ipairs(enum) do
        if type(member) == "string" then set[member] = true end
    end
    if next(set) == nil then return nil end
    return set
end

-- Whether this call asks under a tool's meta. Returns the answer and, when
-- the declaration could not be applied as written, a warning for the caller
-- to log (the answer is then true).
function approval_meta.asks(meta: any, args: any, input_schema: any): (boolean, string?)
    local approval = approval_meta.read(meta)
    if approval.tool_asks_user or not approval.required then return false, nil end
    local when = approval.when
    if not when then return true, nil end

    local enum = enum_of(input_schema, when.argument)
    if not enum then
        return true, "meta.approval.when names '" .. when.argument
            .. "', which has no enum in the tool's input schema; every call asks"
    end
    local listed = {}
    for _, value in ipairs(when.values) do
        if not enum[value] then
            return true, "meta.approval.when lists '" .. value .. "', which is not in the enum of '"
                .. when.argument .. "'; every call asks"
        end
        listed[value] = true
    end

    local value = type(args) == "table" and args[when.argument] or nil
    if type(value) ~= "string" or not enum[value] then return true, nil end
    return listed[value] == true, nil
end

-- The listed `when` value of one call, or nil when the call's argument is
-- not exactly one of the listed values (or the tool has no valid when).
function approval_meta.when_value(approval: any, args: any): string?
    local when = type(approval) == "table" and approval.when or nil
    if type(when) ~= "table" or type(args) ~= "table" then return nil end
    local value = args[when.argument]
    if type(value) ~= "string" then return nil end
    for _, listed in ipairs(when.values) do
        if listed == value then return value end
    end
    return nil
end

-- Whether the author's texts describe this call: always for a
-- tool without when; for a tool with when, only for a listed action, so an
-- unlisted or undeclared action never shows the text written for another.
local function describes(approval: any, args: any): boolean
    if type(approval) ~= "table" then return false end
    if approval.when == nil and not approval.when_invalid then return true end
    return approval_meta.when_value(approval, args) ~= nil
end

-- The author's text of one call: the single text, or the map's text for the
-- call's listed `when` value. nil when the card uses its default text.
local function text_for(approval: any, field: string, args: any): string?
    if not describes(approval, args) then return nil end
    local value = approval[field]
    if type(value) == "table" then value = value[approval_meta.when_value(approval, args)] end
    if type(value) == "string" then return value end
    return nil
end

-- What the card asks for, or nil for the tool's own title.
function approval_meta.title_for(approval: any, args: any): string?
    return text_for(approval, "title", args)
end

-- The sentence template of one call.
function approval_meta.summary_for(approval: any, args: any): string?
    return text_for(approval, "summary", args)
end

-- The author's note for one call.
function approval_meta.note_for(approval: any, args: any): string?
    return text_for(approval, "note", args)
end

return approval_meta
