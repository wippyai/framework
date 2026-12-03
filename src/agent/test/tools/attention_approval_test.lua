local test = require("test")
local registry = require("registry")

local EXPECTED = {
    { "attention_find_semantic" },
    { "attention_find_css" },
    { "attention_get_node" },
    { "attention_get_tree" },
    { "attention_get_geometry" },
    { "attention_get_cursor" },
    { "attention_get_focus" },
    { "attention_get_selection" },
    { "attention_hit_test" },
    { "attention_context_set" },
    { "ui_action_highlight" },
    { "ui_action_confirm", "tool_asks_user" },
    { "ui_action_select", "tool_asks_user" },
    { "ui_action_capture_visual", "tool_asks_user" },
    { "attention_read_receipt" },
}

local function define_tests()
    test.describe("Attention approval metadata", function()
        for _, expected in ipairs(EXPECTED) do
            local id = "wippy.agent.tools:" .. expected[1]
            local approval = expected[2]
            test.it(id .. " keeps its privacy and approval marks", function()
                local entries, err = registry.find({ ["meta.type"] = "tool" })
                test.is_nil(err, tostring(err))
                local matches = {}
                for _, entry in ipairs(entries or {}) do
                    if entry.id == id then matches[#matches + 1] = entry end
                end
                test.eq(#matches, 1, id .. " must have one registry entry")
                local entry = matches[1]
                test.eq(entry.meta.type, "tool")
                test.eq(entry.meta.private, true)
                test.eq(entry.meta.approval, approval)
            end)
        end
    end)
end

return { run_tests = test.run_cases(define_tests) }
