fixture.setup()

local api = require("sess.api")
local display = require("sess.ui.display")
local icons = require("sess.ui.icons")
local rows = require("sess.ui.rows")
local status = require("sess.ui.agent_status")
local session = { id = "project", metadata = { name = "project%界", cwd = "/some/long/project" } }
local agents = {
    { id = "block", name = "codex", status = "blocked", target = { bufnr = 3 } },
    { id = "block", name = "codex", status = "blocked", target = { bufnr = 3 } },
    {
        id = "done",
        name = "very long name",
        status = "done",
        info = "optional",
        elapsed_minutes = 2,
    },
    { id = "working", name = "pi", status = "working", target = { bufnr = 9 } },
    { id = "unknown", name = "one", status = "unknown" },
    { id = "idle", name = "two", status = "idle" },
}
local view = { sessions = { session }, agents_by_id = { project = agents } }
local git = {
    { text = "  ", omit_priority = 4 },
    { text = "feature/very-long-branch", shrink_priority = 1, min_width = 1, expendable = true },
    { text = " ↑2", omit_priority = 0 },
    { text = " +1", omit_priority = 1 },
}
local tabs = {
    { number = 1, bufnr = 3, name = "custom%界", terminal_directory = "/terminal/path" },
    { number = 2, bufnr = 3 },
    { number = 3, filename = "pi", bufnr = 8 },
}
local function build(opts)
    opts.path_on_second_line = true
    return rows.build_active(view, opts)
end
local summary = "! 1  ◇ 1  ● 1"
local collapsed = build({ available_width = 60 })
fixture.equal(1, #collapsed)
assert(collapsed[1].detail:find(session.metadata.cwd, 1, true))
fixture.equal(summary, collapsed[1].detail:sub(-#summary))
fixture.equal(60, display.display_width(collapsed[1].detail))
assert(not collapsed[1].display:find("! 1", 1, true))
local opts = {
    available_width = 60,
    expanded = { project = true },
    tabs_by_id = { project = tabs },
    details_by_id = { project = git },
    highlights = { blocked = "Warning", done = "Done" },
}
local expanded = build(opts)
fixture.equal(collapsed[1].key, expanded[1].key)
fixture.equal(summary, expanded[1].detail:sub(-#summary))
assert(expanded[1].detail:find("feature/very-long-branch ↑2 +1", 1, true))
assert(expanded[2].display:find("custom%界", 1, true))
assert(expanded[2].display:find("/terminal/path", 1, true))
fixture.equal("block", expanded[2].agent_id)
fixture.equal("block", expanded[3].agent_id)
fixture.equal(nil, expanded[4].agent_id) -- Same name is not an association.
local agents_mode = build({
    available_width = 60,
    expanded = opts.expanded,
    details_by_id = opts.details_by_id,
    highlights = opts.highlights,
})
fixture.equal(expanded[1].detail_parts, agents_mode[1].detail_parts)
local function status_part(row)
    local column = 0
    for _, part in ipairs(row.display_parts) do
        if part.state then
            return part, column
        end
        column = column + display.display_width(part.text)
    end
end
local _, column = status_part(expanded[2])
for index, agent in ipairs({
    agents[1],
    agents[2],
    false,
    agents[3],
    agents[4],
    agents[5],
    agents[6],
}) do
    local part, start = status_part(expanded[index + 1])
    if agent then
        local expected = status.parts(agent, opts)[1]
        fixture.equal(expected.text, part.text)
        fixture.equal(expected.highlight, part.highlight)
        fixture.equal(column, start)
    else
        fixture.equal(nil, part)
    end
end

assert(expanded[5].display:find("2m", 1, true))
opts.available_width = 43
local medium = build(opts)
assert(medium[5].display:find("very long name", 1, true))
assert(medium[5].display:find("optional", 1, true))
assert(not medium[5].display:find("2m", 1, true))
assert(not medium[2].display:find("/terminal/path", 1, true))
fixture.equal("! needs input", status_part(medium[2]).text)

-- Shorten the branch, then discard lower agent counts before Git counts.
opts.available_width = 11
opts.symbols = icons.for_display({ icons = false })
opts.mode = "compact"
local narrow = build(opts)
for index, row in ipairs(narrow) do
    fixture.equal(expanded[index].key, row.key)
    assert(display.display_width(row.display) <= 11, row.display)
end
assert(narrow[1].detail:find("↑2 +1", 1, true))
assert(narrow[1].detail:find("! 1", 1, true))
assert(not narrow[1].detail:find("* 1", 1, true))
assert(not narrow[1].detail:find("x 1", 1, true))
fixture.equal(11, display.display_width(narrow[1].detail))
fixture.equal("!", status_part(narrow[2]).text)
opts.available_width = 4
local tiny = build(opts)
assert(tiny[2].display:find("1", 1, true), tiny[2].display)
assert(tiny[3].display:find("2", 1, true), tiny[3].display)
assert(tiny[2].display:find("!", 1, true), tiny[2].display)
assert(tiny[3].display:find("!", 1, true), tiny[3].display)
opts.available_width = 1
fixture.equal("!", status_part(build(opts)[2]).text)

view.agents_loaded_by_id = {}
assert(build({ available_width = 60 })[1].detail:find("agents: loading", 1, true))
view.stale_by_id = { project = true }
assert(build({ available_width = 60 })[1].detail:find("agents: stale", 1, true))
view.agents_loaded_by_id.project = true
view.stale_by_id = nil
view.agents_by_id.project = {}
fixture.equal("  " .. session.metadata.cwd, build({ available_width = 60 })[1].detail)
view.agents_by_id.project = vim.list_extend(vim.deepcopy(agents), {
    {
        id = "unavailable",
        name = "unavailable agent",
        status = "unknown",
        verified = false,
        target = { bufnr = 8 },
    },
})
opts.available_width = 60
local unavailable = build(opts)
fixture.equal(nil, unavailable[4].agent_id) -- Even an exact buffer cannot verify a stale target.
fixture.equal("unavailable", unavailable[#unavailable].agent_id)
view.agents_by_id.project = agents

-- Inspect a non-current agent without focusing/acknowledging it. Help displays
-- the default key and differentiates Inspect from the current-session focus action.
api.state.active = function()
    return { session }
end
api.active.initial_snapshot = function()
    return view
end
api.active.snapshot_async = function(done)
    done(view)
end
local explains = 0
api.agent.explain = function(id, agent)
    explains = explains + 1
    fixture.equal(session.id, id)
    fixture.equal("block", agent)
    return true,
        nil,
        {
            id = agent,
            name = "codex",
            status = "blocked",
            source = "screen",
            evidence = { "private output" },
            diagnostics = { "raw prompt" },
        }
end
api.agent.focus = function()
    error("Inspect focused an agent")
end
api.agent._reveal = api.agent.focus
local sidebar = require("sess.ui.sidebar")
sidebar.configure({
    mode = "agents",
    active_expand = "all",
    refresh_interval = 60000,
}, false)
fixture.equal("", vim.fn.maparg("i", "n"))
assert(sidebar.open())
local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
local function lookup(fragment)
    for index, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find(fragment, 1, true) then
            return index
        end
    end
end
local function key(lhs)
    return vim.fn.maparg(lhs, "n", false, true).callback()
end
local function current_text()
    return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
end
assert(not lookup("Agent evidence unavailable"))
assert(lookup("codex"))
vim.api.nvim_win_set_cursor(win, { lookup("codex"), 0 })
key("?")
local help = current_text()
assert(help:match("i +Inspect agent status and evidence"), help)
assert(help:find("agent session is not current", 1, true), help)
key("q")
fixture.equal(0, explains)
local cursor = vim.api.nvim_win_get_cursor(win)
local function blocked_highlight()
    local ns = vim.api.nvim_get_namespaces()["sess-sidebar"]
    local line = vim.api.nvim_buf_get_lines(buf, cursor[1] - 1, cursor[1], false)[1]
    local first, last = assert(line:find("! needs input", 1, true))
    local marks = vim.api.nvim_buf_get_extmarks(
        buf,
        ns,
        { cursor[1] - 1, 0 },
        { cursor[1] - 1, -1 },
        { details = true }
    )
    for _, mark in ipairs(marks) do
        if mark[4].hl_group == "SessSidebarBlocked" then
            fixture.equal(first - 1, mark[3])
            fixture.equal(last, mark[4].end_col)
            return true
        end
    end
end
assert(blocked_highlight())
assert(vim.api.nvim_get_hl(0, { name = "SessSidebarBlocked" }).bold)
assert(vim.fn.maparg("i", "n", false, true).buffer == 1)
vim.api.nvim_feedkeys("i", "mx", false)
fixture.equal(1, explains)
local details = current_text()
assert(details:find("Agent: codex", 1, true))
assert(details:find("Session: project%界", 1, true))
assert(details:find("Status: needs input", 1, true))
assert(details:find("Evidence: terminal screen estimate", 1, true))
assert(not details:find("private output", 1, true))
assert(not details:find("raw prompt", 1, true))
key("<Esc>")
fixture.equal(win, vim.api.nvim_get_current_win())
fixture.equal(cursor, vim.api.nvim_win_get_cursor(win))
local next_agents = vim.deepcopy(agents)
next_agents[4].status = "done"
view = vim.tbl_extend("force", view, { agents_by_id = { project = next_agents } })
assert(sidebar.refresh())
assert(vim.wait(1000, function()
    return lookup("◇ 2") ~= nil
end))
fixture.equal(cursor, vim.api.nvim_win_get_cursor(win))
assert(blocked_highlight())
assert(not lookup("● 1"))
vim.api.nvim_win_set_cursor(win, { assert(lookup("! 1")), 0 })
assert(not key("i"))
assert(not key("?")) -- mapping opens help without returning a value
local header_help = current_text()
assert(header_help:find("select an agent row", 1, true))
key("q")
fixture.equal(1, explains)
