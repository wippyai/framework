local logger = require("logger")

local display = { _logger = logger }
display.UPDATES_BETA = "thinking-display-updates-2026-08-18"

-- Resolve once per request, including requests made directly through a driver.
function display.resolve(value: any, provider: string): string?
    if value == nil then return nil end
    local reason = nil
    local resolved = value
    if value ~= "summarized" and value ~= "omitted" and value ~= "updates" then
        reason = "Unknown thinking_display ignored"
        resolved = nil
    elseif provider == "openai_compat" then
        reason = "OpenAI-compatible thinking_display ignored"
        resolved = nil
    elseif value == "updates" and (provider == "openai" or provider == "google") then
        reason = "thinking_display updates mapped to summarized"
        resolved = "summarized"
    end
    if reason then
        display._logger:named("llm"):warn(reason, { provider = provider, thinking_display = value })
    end
    return resolved
end

function display.capture(metadata: table, text: string?, kind: string?, withheld: boolean?)
    metadata.thinking = text or ""
    if metadata.thinking ~= "" then
        metadata.thinking_kind = (kind == "summary" or kind == "progress") and kind or "text"
    else
        metadata.thinking_kind = withheld and "withheld" or "none"
    end
end

-- Display mode identifies readable updates only after the provider returns text.
-- Never change the signed blocks used for replay.
function display.blocks_kind(blocks: {any}, mode: string?): string
    local readable, withheld = false, false
    for _, block in ipairs(blocks) do
        if block.type == "thinking" and type(block.thinking) == "string" and block.thinking ~= "" then
            readable = true
        elseif block.type == "redacted_thinking" or
            (block.type == "thinking" and type(block.signature) == "string" and block.signature ~= "") then
            withheld = true
        end
    end
    if readable then return mode == "updates" and "progress" or "summary" end
    return withheld and "withheld" or "none"
end

return display
