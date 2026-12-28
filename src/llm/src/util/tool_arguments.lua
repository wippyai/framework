local json = require("json")

-- Older runtimes expose only the ordinary decoder. Use it there with the
-- same malformed-input contract and leave provider response envelopes alone.
local lossless_decode = (json :: any).decode_with_nulls
local tool_arguments = {
    decode_json = lossless_decode or json.decode,
    preserves_nulls = lossless_decode ~= nil
}

-- Decodes the JSON argument text of a provider tool call into the ToolCall
-- argument fields. Malformed text stays in `arguments` and `raw_arguments`,
-- and the decoder diagnostic goes to `arguments_error`; both optional fields
-- are nil on a valid call.
function tool_arguments.decode(text: string): (any, string?, string?)
    local parsed, parse_err = tool_arguments.decode_json(text)
    if parse_err then
        return text, text, tostring(parse_err)
    end
    return parsed or {}, nil, nil
end

-- Encodes stored tool-call arguments as a valid JSON object string for
-- wire replay. Valid JSON object strings pass through unchanged to preserve
-- prompt-cache prefixes; malformed or non-object values are wrapped under
-- `_raw_arguments` so servers never reject or silently coerce them to `{}`.
function tool_arguments.encode(arguments: any): string
    if arguments == nil then
        return "{}"
    end
    if type(arguments) == "table" then
        if next(arguments) == nil then
            return "{}"
        end
        return json.encode(arguments)
    end
    if type(arguments) == "string" then
        -- Wrap in an array so decoders that ignore trailing tokens after the
        -- first value still reject `"{\"a\":1} trailing"` or `"{\"a\":1},{\"b\":2}"`.
        if arguments:match("^%s*{") then
            local wrapped, parse_err = json.decode("[" .. arguments .. "]")
            if not parse_err and type(wrapped) == "table" and #wrapped == 1 and type(wrapped[1]) == "table" then
                return arguments
            end
        end
        return json.encode({ _raw_arguments = arguments })
    end
    return json.encode({ _raw_arguments = arguments })
end

return tool_arguments
