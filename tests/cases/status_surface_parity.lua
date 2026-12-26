fixture.setup()

-- Keep Telescope's finder and renderer real; only replace its result container.
package.loaded["telescope.finders"] = {
    new_table = function(spec)
        return spec
    end,
}

local rows = require("sess.ui.rows")
local finders = require("telescope._extensions.sess.finders")
local providers = require("telescope._extensions.sess.providers")
local items = require("sess.api").items
local state = require("sess.state")

local session = { id = "project", metadata = { name = "Project", cwd = fixture.root } }
state.add_active_session(session)
items.get_items = function()
    return { session }
end

local agents = {
    {
        id = "tab",
        name = "Pi",
        status = "working",
        workload_id = "pane",
        verified = true,
        target = { bufnr = 10 },
    },
    -- No tab displays this buffer. Its higher-priority status wins for the shared workload.
    {
        id = "hidden",
        name = "Pi",
        status = "blocked",
        workload_id = "pane",
        verified = true,
        target = { bufnr = 11 },
    },
    { id = "finished", name = "Pi", status = "done", seen = false },
    { id = "worker", name = "Pi", status = "working" },
    { id = "idle", name = "Pi", status = "idle" },
    { id = "unknown", name = "Pi", status = "unknown" },
}
local snapshot = {
    sessions = { session },
    agents_by_id = { [session.id] = agents },
    agents_loaded_by_id = { [session.id] = true },
}
local options = {
    available_width = 100,
    ascii_fallback = true,
    show_metadata = false,
    path_on_second_line = true,
    highlights = { blocked = "WarningMsg", done = "Special", working = "Title" },
    tabs_by_id = { [session.id] = { { number = 1, bufnr = 10, name = "Named tab" } } },
}
local collapsed = rows.build_active(snapshot, options)
local expanded = rows.build_active(
    snapshot,
    vim.tbl_extend("force", options, { expanded = { [session.id] = true } })
)
fixture.equal(1, #collapsed)
assert(expanded[2].display:find("Named tab", 1, true))

local function render(entry)
    if type(entry.display) == "function" then
        return entry.display()
    end
    return entry.display
end

local function check_picker_highlight(text, spans, label, group)
    for _, span in ipairs(spans or {}) do
        local range = span[1]
        if span[2] == group and vim.trim(text:sub(range[1] + 1, range[2])) == label then
            return
        end
    end
    error(("missing %s highlight for %q in %q"):format(group, label, text))
end

local hidden = agents[2]
local child
for _, row in ipairs(expanded) do
    if row.agent_id == hidden.id then
        child = row
    end
end
assert(child and child.kind == "agent")
assert(child.display:find("! needs input", 1, true))
assert(vim.iter(child.display_parts):any(function(part)
    return part.text == "! needs input" and part.highlight == "WarningMsg"
end))

local picker_agents = providers.finder("agent", options, nil, {
    ok = true,
    entries = {
        { agent = hidden, session = session, identity = {} },
        { agent = agents[3], session = session, identity = {} },
    },
})
for index, expected in ipairs({ { "! needs input", "WarningMsg" }, { "x finished", "Special" } }) do
    local entry = picker_agents.entry_maker(picker_agents.results[index])
    local text, spans = render(entry)
    check_picker_highlight(text, spans, expected[1], expected[2])
    fixture.equal(picker_agents.results[index].agent.status, entry.search_fields.status)
    assert(entry.ordinal:find(expected[1]:sub(3), 1, true), entry.ordinal)
    assert(not entry.ordinal:find(expected[1], 1, true), entry.ordinal)
end

local function sidebar_summary(header)
    local result = {}
    for _, part in
        ipairs(vim.list_extend(vim.deepcopy(header.display_parts), header.detail_parts or {}))
    do
        if part.count then
            result[#result + 1] = { vim.trim(part.text), part.highlight }
        end
    end
    return result
end

local expected_summary = { { "! 1", "WarningMsg" }, { "x 1", "Special" }, { "* 1", "Title" } }
fixture.equal(expected_summary, sidebar_summary(collapsed[1]))
fixture.equal(expected_summary, sidebar_summary(expanded[1]))

local picker_options = vim.tbl_extend("force", options, {
    symbols = require("sess.ui.icons").for_display(options),
})
local picker_sessions = finders.generate_new_finder(picker_options, nil, snapshot)
local entry = assert(picker_sessions.entry_maker(picker_sessions.results[1]))
local text, spans = render(entry)
local next_index = 1
for _, expected in ipairs(expected_summary) do
    local _, finish = text:find(expected[1], next_index, true)
    assert(finish, text)
    next_index = finish + 1
    check_picker_highlight(text, spans, expected[1], expected[2])
end
assert(entry.ordinal:find("needs input", 1, true), entry.ordinal)
assert(entry.ordinal:find("finished", 1, true), entry.ordinal)
assert(not entry.ordinal:find("! 1", 1, true), entry.ordinal)
