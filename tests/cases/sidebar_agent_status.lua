fixture.setup()

local api = require("sess.api")
local editor = require("sess.editor")
local display = require("sess.ui.display")
local icons = require("sess.ui.icons")
local rows = require("sess.ui.rows")
local status = require("sess.ui.agent_status")
local session = { id = "project", metadata = { name = "project%界", cwd = "/some/long/project" } }
local agents = {
    {
        id = "block",
        name = "codex",
        status = "blocked",
        target = { bufnr = 3 },
        state_since = 1000,
    },
    { id = "block", name = "codex", status = "blocked", target = { bufnr = 3 } },
    {
        id = "done",
        name = "very long name",
        status = "done",
        seen = false,
        attention_key = "live",
        attention_token = 1,
        live_identity = { bufnr = 42 },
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
assert(expanded[3].display:find(icons.agent, 1, true))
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
local ages = vim.deepcopy(view)
ages.agents_by_id.project[3].state_since = 1000
local aged = rows.build_active(ages, vim.tbl_extend("force", opts, { attention_now = 541000 }))
assert(aged[5].display:find("9m", 1, true))
local retimed, has_labels =
    rows.retime_active({ aged[5] }, 601000, display.display_width(aged[5].display))
assert(retimed and has_labels and retimed[1].attention_age_index)
assert(retimed[1].display:find("optional", 1, true))
assert(retimed[1].display:find("◇ 10m", 1, true))
assert(aged[5].display_parts[aged[5].attention_age_index].text:find("9m", 1, true))
opts.available_width = 45
local medium = build(opts)
assert(medium[5].display:find("very long name", 1, true))
assert(medium[5].display:find("optional", 1, true))
assert(not medium[5].display:find("2m", 1, true))
assert(not medium[2].display:find("/terminal/path", 1, true))
fixture.equal("! needs input", status_part(medium[2]).text)

-- Attention counts take precedence over the optional Git labels when narrow.
opts.available_width = 11
opts.symbols = icons.for_display({ icons = false })
opts.mode = "compact"
local narrow = build(opts)
for index, row in ipairs(narrow) do
    fixture.equal(expanded[index].key, row.key)
    assert(display.display_width(row.display) <= 11, row.display)
end
assert(not narrow[1].detail:find("↑2", 1, true), narrow[1].detail)
assert(narrow[1].detail:find("! 1", 1, true))
assert(not narrow[1].detail:find("* 1", 1, true))
assert(narrow[1].detail:find("x 1", 1, true), narrow[1].detail)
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
fixture.equal("  " .. session.metadata.cwd, build({ available_width = 60 })[1].detail)
local stale_git = build({ available_width = 60, details_by_id = { project = git } })
fixture.equal("  feature/very-long-branch ↑2 +1", stale_git[1].detail)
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

-- Explicit actions on a verified parked agent use the same availability and
-- captured identity as the picker. Inspect itself must not focus the agent.
agents[1].live_identity = { bufnr = 3 }
api.state.active = function()
    return { session }
end
api.active.initial_snapshot = function()
    return view
end
local polls = 0
api.active.snapshot_async = function(done)
    polls = polls + 1
    done(view)
end
local clock = require("sess.ui.attention_clock")
local now, subscriber = 1000, nil
clock.now = function()
    return now
end
clock.subscribe = function(callback)
    assert(not subscriber)
    subscriber = callback
    return function()
        fixture.equal(callback, subscriber)
        subscriber = nil
    end
end
local explains = 0
api.agent.explain = function(id, agent, identity)
    explains = explains + 1
    fixture.equal(session.id, id)
    fixture.equal("block", agent)
    fixture.equal({ bufnr = 3 }, identity)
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
local focus_calls = 0
api.agent.focus_live = function(entry)
    focus_calls = focus_calls + 1
    fixture.equal(session.id, entry.session.id)
    fixture.equal("block", entry.agent.id)
    fixture.equal({ bufnr = 3 }, entry.identity)
    fixture.equal(false, entry.expected_attention)
    return false, "focus cancelled"
end
local sidebar = require("sess.ui.sidebar")
sidebar.configure({
    mode = "agents",
    width = 48,
    active_expand = "all",
    refresh_interval = 60000,
}, false)
fixture.equal("a", require("sess.api.opts").get().sidebar.keymaps.acknowledge)
fixture.equal("", vim.fn.maparg("a", "n"))
fixture.equal("", vim.fn.maparg("i", "n"))
assert(sidebar.open())
fixture.equal(1, vim.fn.maparg("a", "n", false, true).buffer)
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
local function help_text()
    for _, popup in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(popup).relative ~= "" then
            local help_buf = vim.api.nvim_win_get_buf(popup)
            return table.concat(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false), "\n")
        end
    end
    error("sidebar help window missing")
end
local function current_text()
    return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
end
assert(not lookup("Agent evidence unavailable"))
assert(lookup("codex"))
vim.api.nvim_win_set_cursor(win, { lookup("codex"), 0 })
assert(lookup("needs input 0m"))
local polls_before_tick = polls
local changedtick = vim.api.nvim_buf_get_changedtick(buf)
now = 60999
subscriber(now)
fixture.equal(changedtick, vim.api.nvim_buf_get_changedtick(buf))
now = 61000
subscriber(now)
assert(lookup("needs input 1m"))
fixture.equal(lookup("codex"), vim.api.nvim_win_get_cursor(win)[1])
fixture.equal(polls_before_tick, polls)
key("?")
local help = help_text()
local available = assert(help:match("AVAILABLE(.-)UNAVAILABLE"), help)
assert(available:match("i +Inspect\n"), help)
assert(available:match("<C%-[Oo]> +Load session and focus selected agent\n"), help)
assert(available:match("<CR> +Load session and focus selected agent\n"), help)
assert(not help:find("agent session is not current", 1, true), help)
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
assert(details:find("Time waiting: 1m", 1, true))
assert(details:find("Evidence: terminal screen estimate", 1, true))
assert(not details:find("private output", 1, true))
assert(not details:find("raw prompt", 1, true))
key("<Esc>")
fixture.equal(win, vim.api.nvim_get_current_win())
fixture.equal(cursor, vim.api.nvim_win_get_cursor(win))
fixture.equal(0, focus_calls)
key("<C-o>")
key("<CR>")
fixture.equal(2, focus_calls)

vim.api.nvim_win_set_cursor(win, { assert(lookup("one")), 0 })
key("?")
local missing_proof = help_text()
assert(missing_proof:find("Agent terminal has no verified live identity", 1, true))
local unavailable = assert(missing_proof:match("UNAVAILABLE(.*)"))
assert(unavailable:match("i +Inspect\n"))
assert(unavailable:find("Load session and focus selected agent", 1, true))
key("q")
assert(not key("i"))
key("<C-o>")
fixture.equal(1, explains)
fixture.equal(2, focus_calls)
vim.api.nvim_win_set_cursor(win, cursor)
local next_agents = vim.deepcopy(agents)
next_agents[4].status = "done"
next_agents[4].seen = false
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
assert(key("?"))
local header_help = help_text()
assert(header_help:find("select an agent row", 1, true))
key("q")
fixture.equal(1, explains)

-- A new completion can arrive before the view refreshes. The mapping must send
-- the displayed transition and captured identity rather than targeting the new one.
local ack_calls = 0
api.agent.acknowledge_live = function(entry)
    ack_calls = ack_calls + 1
    fixture.equal("done", entry.agent.id)
    fixture.equal("live", entry.agent.attention_key)
    fixture.equal(1, entry.agent.attention_token)
    fixture.equal({ bufnr = 42 }, entry.identity)
    return false, "completion changed"
end
next_agents[3].attention_token = 2
vim.api.nvim_win_set_cursor(win, { assert(lookup("very long name")), 0 })
key("?")
assert(help_text():match("a +Acknowledge"))
key("q")
key("a")
fixture.equal(1, ack_calls)
assert(lookup("◇ 2"))

-- A folded row leaves no time label to tick; expansion restores the latest age.
key("<Tab>")
assert(not subscriber and not lookup("codex"))
key("<Tab>")
assert(subscriber and lookup("needs input 1m"))

-- Keep an age-bearing row rendered but scroll it out of the viewport.
for index = 1, 80 do
    next_agents[#next_agents + 1] =
        { id = "filler" .. index, name = "filler-" .. index, status = "idle" }
end
assert(sidebar.refresh())
local function scroll_to(fragment)
    vim.api.nvim_win_set_cursor(win, { assert(lookup(fragment)), 0 })
    vim.api.nvim_win_call(win, function()
        vim.cmd.normal({ args = { "zt" }, bang = true })
    end)
    vim.api.nvim_exec_autocmds("WinScrolled", { pattern = tostring(win) })
end
local polls_before_scroll = polls
scroll_to("filler-40")
assert(vim.fn.line("w0", win) > lookup("codex"))
assert(not subscriber and lookup("needs input 1m"))
now = 121000
scroll_to("codex")
assert(subscriber and lookup("needs input 2m"))
fixture.equal(polls_before_scroll, polls)
assert(require("sess.editor").protected(function()
    assert(not subscriber)
    now = 181000
    return true
end))
assert(vim.wait(1000, function()
    return subscriber and lookup("needs input 3m")
end))

-- Changing tabs drops the old subscription, then attaches the visible view.
local left = false
vim.api.nvim_create_autocmd("TabLeave", {
    once = true,
    callback = function()
        left = true
        assert(not subscriber)
    end,
})
local polls_before_tab = polls
now = 241000
local origin = vim.api.nvim_get_current_tabpage()
vim.cmd.tabnew()
assert(left and subscriber and lookup("needs input 4m"))
local new_view = assert(editor.sidebar_window())
assert(new_view ~= win)
fixture.equal(vim.api.nvim_win_get_buf(win), vim.api.nvim_win_get_buf(new_view))
fixture.equal(win, editor.sidebar_window(origin))
vim.cmd.tabprevious()
vim.cmd("2tabclose")
fixture.equal(win, editor.sidebar_window())
assert(subscriber and lookup("needs input 4m"))
fixture.equal(polls_before_tab, polls)

-- Hidden agents stay discoverable on the collapsed row as higher-priority
-- attention clears. Refresh must keep that row selected.
vim.api.nvim_win_set_cursor(win, { assert(lookup("codex")), 0 })
key("<Tab>")
local folded_cursor = vim.api.nvim_win_get_cursor(win)
local function show(states, expected, absent)
    local snapshot_agents = vim.deepcopy(agents)
    for index, fields in pairs(states) do
        snapshot_agents[index] = vim.tbl_extend("force", snapshot_agents[index], fields)
    end
    view = vim.tbl_extend("force", view, { agents_by_id = { project = snapshot_agents } })
    assert(sidebar.refresh())
    assert(vim.wait(1000, function()
        return (not expected or lookup(expected)) and (not absent or not lookup(absent))
    end))
    fixture.equal(folded_cursor, vim.api.nvim_win_get_cursor(win))
    assert(not lookup("codex") and not lookup("very long name"))
end
show({}, summary)
local resolved = { [1] = { status = "idle" }, [2] = { status = "idle" } }
show(resolved, "◇ 1  ● 1", "! 1")
resolved[3] = { seen = true }
show(resolved, "● 1", "◇ 1")
resolved[4] = { status = "idle" }
show(resolved, nil, "● 1")
assert(sidebar.close())
assert(not subscriber)
fixture.equal("", vim.fn.maparg("a", "n"))
