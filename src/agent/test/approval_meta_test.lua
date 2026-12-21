local test = require("test")
local approval_meta = require("approval_meta")
local json = require("json")

local ACTION_SCHEMA = json.decode([[{
    "type": "object",
    "properties": {
        "action": { "type": "string", "enum": ["list_issues", "create_issue", "delete_issue", "delete_project"] },
        "id": { "type": "string" }
    }
}]])

local function action_meta(extra)
    local approval = {
        required = true,
        when = { action = { "delete_issue", "delete_project" } },
    }
    for key, value in pairs(extra or {}) do approval[key] = value end
    return { approval = approval }
end

local function has_warning(read, fragment)
    for _, warning in ipairs(read.warnings or {}) do
        if warning:find(fragment, 1, true) then return true end
    end
    return false
end

local function define_tests()
    test.describe("Approval meta: read", function()
        test.it("reads the short form and booleans", function()
            test.is_false(approval_meta.read(nil).required)
            test.is_false(approval_meta.read({ type = "tool" }).required)
            local short = approval_meta.read({ approval = "required" })
            test.is_true(short.required)
            test.is_nil(short.approve_all)
            test.eq(#short.warnings, 0)
            test.is_true(approval_meta.read({ approval = true }).required)
            test.is_false(approval_meta.read({ approval = false }).required)
            local consent = approval_meta.read({ approval = "tool_asks_user" })
            test.is_true(consent.tool_asks_user)
            test.is_false(consent.required)
        end)

        test.it("reads the object form", function()
            local marked = approval_meta.read({ approval = { required = true, approve_all = true } })
            test.is_true(marked.required)
            test.is_true(marked.approve_all)
            local restricted = approval_meta.read({ approval = { approve_all = false } })
            test.is_false(restricted.required, "an object without required: true does not mark the tool")
            test.is_false(restricted.approve_all)
            local absent = approval_meta.read({ approval = { required = true } })
            test.is_nil(absent.approve_all, "absent approve_all is the 'tool option absent' column")
        end)

        test.it("ignores unknown object keys with a warning and still asks", function()
            local later = approval_meta.read({ approval = { required = true, scope = "arguments", notify = "admin" } })
            test.is_true(later.required)
            test.eq(#later.warnings, 2)
            test.contains(later.warnings[1], "meta.approval.notify")
            test.contains(later.warnings[2], "meta.approval.scope")
        end)

        test.it("fails closed on malformed values", function()
            local odd = approval_meta.read({ approval = "always" })
            test.is_true(odd.required)
            test.eq(#odd.warnings, 1)
            local bad_required = approval_meta.read({ approval = { required = "yes" } })
            test.is_true(bad_required.required)
            local bad_option = approval_meta.read({ approval = { required = true, approve_all = "yes" } })
            test.is_true(bad_option.required)
            test.is_false(bad_option.approve_all)
            test.eq(#bad_option.warnings, 1)
            for _, approval in ipairs({ { approve_all = "yes" }, { required = false, approve_all = 1 } }) do
                local read = approval_meta.read({ approval = approval })
                test.is_true(read.required, "malformed approve_all is required")
                test.is_false(read.approve_all)
                test.eq(#read.warnings, 1)
                test.contains(read.warnings[1], "treated as required")
            end
            test.is_true(approval_meta.read({ approval = 1 }).required)
            local consent_object = approval_meta.read({ approval = { tool_asks_user = true } })
            test.is_true(consent_object.required)
            test.is_nil(consent_object.tool_asks_user)
        end)

        test.it("reads the card sentence and the note", function()
            local read = approval_meta.read({ approval = {
                required = true,
                summary = "Send mail to {to}: {subject}",
                note = "Mail leaves the workspace and cannot be recalled.",
            } })
            test.is_true(read.required)
            test.eq(read.summary, "Send mail to {to}: {subject}")
            test.eq(read.note, "Mail leaves the workspace and cannot be recalled.")
            test.eq(#read.warnings, 0)
        end)

        test.it("reads a title, a note per action and the names function", function()
            local read = approval_meta.read(action_meta({
                title = { delete_issue = "Delete issue", delete_project = "Delete project" },
                note = { delete_issue = "Cannot be undone." },
                names = "app.issues:approval_names",
            }))
            test.eq(read.title.delete_project, "Delete project")
            test.eq(read.note.delete_issue, "Cannot be undone.")
            test.eq(read.names, "app.issues:approval_names")
            test.eq(#read.warnings, 0)
            local single = approval_meta.read({ approval = { required = true, title = "Send the offer" } })
            test.eq(single.title, "Send the offer")
        end)

        test.it("drops a malformed title or names with a warning and keeps asking", function()
            for _, names in ipairs({ 7, "", "no_namespace", "a:b:c", { "app:names" } }) do
                local read = approval_meta.read({ approval = { required = true, title = 42, names = names } })
                test.is_true(read.required)
                test.is_nil(read.title)
                test.is_nil(read.names)
                test.is_true(has_warning(read, "meta.approval.title"))
                test.is_true(has_warning(read, "meta.approval.names"))
            end
            local unlisted = approval_meta.read({ approval = { required = true, title = { delete = "Delete" },
                note = { delete = "Gone." } } })
            test.is_nil(unlisted.title, "a map needs a when")
            test.is_nil(unlisted.note)
        end)

        test.it("drops a malformed sentence or note with a warning and keeps asking", function()
            local read = approval_meta.read({ approval = { required = true, summary = 42, note = { "x" } } })
            test.is_true(read.required)
            test.is_nil(read.summary)
            test.is_nil(read.note)
            test.is_true(has_warning(read, "meta.approval.summary"))
            test.is_true(has_warning(read, "meta.approval.note"))
            local blank = approval_meta.read({ approval = { required = true, summary = "", note = "  " } })
            test.is_nil(blank.summary)
            test.is_nil(blank.note)
            local bad_map = approval_meta.read(action_meta({ summary = { delete_issue = 7 } }))
            test.is_nil(bad_map.summary)
            test.is_true(has_warning(bad_map, "meta.approval.summary"))
        end)

        test.it("reads a sentence map keyed by action", function()
            local read = approval_meta.read(action_meta({
                summary = { delete_issue = "Delete issue {id}", delete_project = "Delete project {id}" },
            }))
            test.eq(read.summary.delete_issue, "Delete issue {id}")
            test.eq(read.summary.delete_project, "Delete project {id}")
            test.eq(#read.warnings, 0)
        end)

        test.it("reads when and treats the tool as required", function()
            local read = approval_meta.read(action_meta())
            test.is_true(read.required)
            test.eq(read.when.argument, "action")
            test.eq(table.concat(read.when.values, ","), "delete_issue,delete_project")
            test.is_false(read.when_invalid)
            local implied = approval_meta.read({ approval = { when = { action = { "delete_issue" } } } })
            test.is_true(implied.required, "when implies required")
            local lowered = approval_meta.read({ approval = { required = false, when = { action = { "delete_issue" } } } })
            test.is_true(lowered.required, "required: false cannot lower a when")
        end)

        test.it("reads a malformed when as asking for every call", function()
            local malformed = {
                "delete_issue",
                {},
                { action = {} },
                { action = "delete_issue" },
                { action = { "delete_issue", 3 } },
                { action = { "delete_issue" }, kind = { "x" } },
                { [1] = { "delete_issue" } },
            }
            for _, when in ipairs(malformed) do
                local read = approval_meta.read({ approval = { required = true, when = when } })
                test.is_true(read.required)
                test.is_nil(read.when)
                test.is_true(read.when_invalid)
                test.is_true(has_warning(read, "meta.approval.when"))
            end
        end)
    end)

    test.describe("Approval meta: asks", function()
        test.it("asks for a marked tool and not for an unmarked one", function()
            test.is_true(approval_meta.asks({ approval = "required" }, {}, nil))
            test.is_true(approval_meta.asks({ approval = { required = true } }, { a = 1 }, nil))
            test.is_false(approval_meta.asks(nil, {}, nil))
            test.is_false(approval_meta.asks({ approval = false }, {}, nil))
            test.is_false(approval_meta.asks({ approval = "tool_asks_user" }, {}, nil))
        end)

        test.it("asks for a listed action", function()
            test.is_true(approval_meta.asks(action_meta(), { action = "delete_issue", id = "1" }, ACTION_SCHEMA))
            test.is_true(approval_meta.asks(action_meta(), { action = "delete_project" }, ACTION_SCHEMA))
        end)

        test.it("does not ask for an unlisted declared action", function()
            test.is_false(approval_meta.asks(action_meta(), { action = "list_issues" }, ACTION_SCHEMA))
            test.is_false(approval_meta.asks(action_meta(), { action = "create_issue", id = "1" }, ACTION_SCHEMA))
        end)

        test.it("asks for any value that is not exactly a declared action", function()
            for _, value in ipairs({ "Delete_issue", " list_issues", "list_issues ", "archive", "" }) do
                test.is_true(approval_meta.asks(action_meta(), { action = value }, ACTION_SCHEMA), value)
            end
            test.is_true(approval_meta.asks(action_meta(), {}, ACTION_SCHEMA), "missing")
            test.is_true(approval_meta.asks(action_meta(), { action = json.null }, ACTION_SCHEMA), "null")
            test.is_true(approval_meta.asks(action_meta(), { action = 1 }, ACTION_SCHEMA), "number")
            test.is_true(approval_meta.asks(action_meta(), { action = { "list_issues" } }, ACTION_SCHEMA), "array")
            test.is_true(approval_meta.asks(action_meta(), "list_issues", ACTION_SCHEMA), "arguments not an object")
        end)

        test.it("asks always when the schema cannot back the when", function()
            local args = { action = "list_issues" }
            local asks, warning = approval_meta.asks(action_meta(), args, nil)
            test.is_true(asks)
            test.contains(warning, "enum")
            test.is_true(approval_meta.asks(action_meta(), args, { type = "object", properties = {} }))
            test.is_true(approval_meta.asks(action_meta(), args,
                { type = "object", properties = { action = { type = "string" } } }))
            local undeclared, undeclared_warning = approval_meta.asks(action_meta(), args, json.decode(
                '{"type":"object","properties":{"action":{"type":"string","enum":["list_issues","delete_issue"]}}}'))
            test.is_true(undeclared, "a listed value missing from the enum")
            test.contains(undeclared_warning, "delete_project")
        end)

        test.it("reads a schema given as JSON text", function()
            local text = json.encode(ACTION_SCHEMA)
            test.is_false(approval_meta.asks(action_meta(), { action = "list_issues" }, text))
            test.is_true(approval_meta.asks(action_meta(), { action = "delete_issue" }, text))
            test.is_true(approval_meta.asks(action_meta(), { action = "list_issues" }, "{not json"))
        end)

        test.it("fails closed on a when list with holes or extra keys", function()
            local sparse = { [1] = "delete_issue", [2] = "delete_project", [4] = "list_issues", extra = "x" }
            local read = approval_meta.read({ approval = { required = true, when = { action = sparse } } })
            test.is_true(read.when_invalid)
            test.is_true(approval_meta.asks({ approval = { required = true, when = { action = sparse } } },
                { action = "list_issues" }, ACTION_SCHEMA))
            local holed = { [1] = "delete_issue", [3] = "delete_project" }
            test.is_true(approval_meta.read({ approval = { required = true, when = { action = holed } } }).when_invalid)
        end)

        test.it("asks always for a malformed when", function()
            local meta = { approval = { required = true, when = { action = "delete_issue" } } }
            test.is_true(approval_meta.asks(meta, { action = "list_issues" }, ACTION_SCHEMA))
        end)
    end)

    test.describe("Approval meta: summary for a call", function()
        test.it("returns the single sentence for every call", function()
            local read = approval_meta.read({ approval = { required = true, summary = "Send mail to {to}" } })
            test.eq(approval_meta.summary_for(read, { to = "a@b.c" }), "Send mail to {to}")
        end)

        test.it("picks the sentence of the call's action from a map", function()
            local read = approval_meta.read(action_meta({ summary = { delete_issue = "Delete issue {id}" } }))
            test.eq(approval_meta.summary_for(read, { action = "delete_issue" }), "Delete issue {id}")
            test.is_nil(approval_meta.summary_for(read, { action = "delete_project" }))
            test.is_nil(approval_meta.summary_for(read, { action = 3 }))
            test.is_nil(approval_meta.summary_for(read, nil))
        end)

        test.it("gives a title and a note to the action they are written for", function()
            local read = approval_meta.read(action_meta({ title = { delete_issue = "Delete issue" },
                note = { delete_issue = "Cannot be undone." } }))
            test.eq(approval_meta.title_for(read, { action = "delete_issue" }), "Delete issue")
            test.eq(approval_meta.note_for(read, { action = "delete_issue" }), "Cannot be undone.")
            for _, args in ipairs({ { action = "delete_project" }, { action = "list_issues" }, {} }) do
                test.is_nil(approval_meta.title_for(read, args), tostring(args.action))
                test.is_nil(approval_meta.note_for(read, args), tostring(args.action))
            end
            local single = approval_meta.read({ approval = { required = true, title = "Send the offer" } })
            test.eq(approval_meta.title_for(single, {}), "Send the offer")
            test.is_nil(approval_meta.title_for(approval_meta.read({ approval = "required" }), {}))
        end)

        test.it("gives an action tool's sentence and note only to its listed actions", function()
            local read = approval_meta.read(action_meta({ summary = "Delete issue {id}", note = "Cannot be undone." }))
            test.eq(approval_meta.summary_for(read, { action = "delete_issue", id = "7" }), "Delete issue {id}")
            test.eq(approval_meta.note_for(read, { action = "delete_issue" }), "Cannot be undone.")
            for _, args in ipairs({ { action = "list_issues" }, { action = "archive_all" },
                { action = "delete_issue " }, {}, { action = 3 } }) do
                test.is_nil(approval_meta.summary_for(read, args), tostring(args.action))
                test.is_nil(approval_meta.note_for(read, args), tostring(args.action))
            end
            local map = approval_meta.read(action_meta({ summary = { list_issues = "List issues" } }))
            test.is_nil(approval_meta.summary_for(map, { action = "list_issues" }), "a map key outside the listed values")
            local broken = approval_meta.read({ approval = { required = true, when = "delete_issue",
                summary = "Delete issue {id}", note = "Cannot be undone." } })
            test.is_nil(approval_meta.summary_for(broken, { action = "delete_issue" }))
            test.is_nil(approval_meta.note_for(broken, { action = "delete_issue" }))
            local plain = approval_meta.read({ approval = { required = true, note = "Mail cannot be recalled." } })
            test.eq(approval_meta.note_for(plain, { to = "a" }), "Mail cannot be recalled.")
        end)

        test.it("returns nothing without a sentence", function()
            test.is_nil(approval_meta.summary_for(approval_meta.read({ approval = "required" }), {}))
        end)
    end)
end

return require("test").run_cases(define_tests)
