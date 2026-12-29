assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    notifications = { enabled = false },
    tabline = { enabled = false },
    sidebar = { active_expand = "current", cursor_follow = "none", refresh_interval = 60000 },
}))

local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
local tab_name = require("sess.tab_name")
local rows = require("sess.ui.rows")
local git = require("sess.git")
local sessions = {}
for index = 1, 60 do
    local id = ("project-%02d"):format(index)
    sessions[index] = { id = id, metadata = { name = id, cwd = fixture.root .. "/" .. id } }
end
local snapshot = { sessions = sessions, current_id = sessions[1].id, agents_by_id = {} }
api.active.initial_snapshot = function()
    return snapshot
end
api.active.snapshot_async = function(callback)
    callback(snapshot)
end
local git_status = { branch = "initial-branch" }
git.saved = function(session)
    return session.id == snapshot.current_id and git_status or nil
end
sidebar.configure({}, true)

local tab = vim.api.nvim_get_current_tabpage()
tab_name.set(tab, "initial-tab")
assert(sidebar.open())
local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
local namespace = vim.api.nvim_get_namespaces()["sess-sidebar"]
local function lines()
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end
local function row(text)
    for index, line in ipairs(lines()) do
        if line:find(text, 1, true) then
            return index
        end
    end
    error("missing sidebar row: " .. text)
end
local tab_line, git_line = row("initial-tab"), row("initial-branch")
local function marks_on(line)
    return vim.api.nvim_buf_get_extmarks(buf, namespace, { line - 1, 0 }, { line - 1, -1 }, {})
end
local header_marks = marks_on(git_line - 1)
assert(#header_marks > 0)
vim.api.nvim_win_set_cursor(win, { 15, 2 })
vim.cmd("normal! zt")
local view = vim.fn.winsaveview()
assert(view.topline > 1)

local builds, writes, clears = 0, {}, {}
local build, set_lines, clear_namespace =
    rows.build_active, vim.api.nvim_buf_set_lines, vim.api.nvim_buf_clear_namespace
rows.build_active = function(...)
    builds = builds + 1
    return build(...)
end
vim.api.nvim_buf_set_lines = function(target, first, last, ...)
    if target == buf then
        writes[#writes + 1] = { first, last }
    end
    return set_lines(target, first, last, ...)
end
vim.api.nvim_buf_clear_namespace = function(target, ns, first, last)
    if target == buf and ns == namespace then
        clears[#clears + 1] = { first, last }
    end
    return clear_namespace(target, ns, first, last)
end

local initial_lines = lines()
local tick = vim.api.nvim_buf_get_changedtick(buf)
for _ = 1, 5 do
    assert(sidebar.refresh())
end
fixture.equal(0, builds)
fixture.equal({}, writes)
fixture.equal({}, clears)
fixture.equal(tick, vim.api.nvim_buf_get_changedtick(buf))
fixture.equal(initial_lines, lines())
fixture.equal(view, vim.fn.winsaveview())

-- Namespace clears do not affect changedtick; restore highlights without
-- rebuilding rows or writing the owned buffer.
clear_namespace(buf, namespace, 0, -1)
fixture.equal(0, #marks_on(git_line - 1))
assert(sidebar.refresh())
fixture.equal(#header_marks, #marks_on(git_line - 1))
fixture.equal(0, builds)
fixture.equal({}, writes)
fixture.equal(tick, vim.api.nvim_buf_get_changedtick(buf))
fixture.equal(view, vim.fn.winsaveview())
header_marks = marks_on(git_line - 1)
clears = {}

-- Neither a tab variable nor Git's cached status is part of the active snapshot.
-- Refresh must sample both, while only rewriting and highlighting affected lines.
tab_name.set(tab, "renamed-tab")
assert(sidebar.refresh())
fixture.equal(tab_line, row("renamed-tab"))
fixture.equal(1, builds)
fixture.equal({ { tab_line - 1, tab_line } }, writes)
fixture.equal(writes, clears)
fixture.equal(view, vim.fn.winsaveview())

git_status.branch = "updated-branch"
assert(sidebar.refresh())
fixture.equal(git_line, row("updated-branch"))
fixture.equal(2, builds)
fixture.equal({ { tab_line - 1, tab_line }, { git_line - 1, git_line } }, writes)
fixture.equal(writes, clears)
fixture.equal(header_marks, marks_on(git_line - 1))
fixture.equal(view, vim.fn.winsaveview())

-- Metadata can change the committed model without touching the presentation.
sessions[1].metadata.last_used_at = 1
assert(sidebar.refresh())
fixture.equal(3, builds)
fixture.equal(2, #writes)
fixture.equal(2, #clears)
fixture.equal(view, vim.fn.winsaveview())

-- The cached presentation must not hide an external edit to the owned buffer.
local expected_lines = lines()
vim.bo[buf].modifiable = true
set_lines(buf, tab_line - 1, tab_line, false, { "external edit" })
vim.bo[buf].modifiable = false
assert(sidebar.refresh())
fixture.equal(3, builds)
fixture.equal({ 0, -1 }, writes[3])
fixture.equal(expected_lines, lines())
fixture.equal(view, vim.fn.winsaveview())

-- If both a partial redraw and its rollback fail, visible text and row
-- identity can disagree. Do not let Enter act on the old identity.
local target = row("project-02")
sessions[2], sessions[3] = sessions[3], sessions[2]
local redraw_writes = 0
vim.api.nvim_buf_set_lines = function(target_buf, ...)
    if target_buf == buf then
        redraw_writes = redraw_writes + 1
        if redraw_writes >= 2 then
            error("injected sidebar write failure")
        end
    end
    return set_lines(target_buf, ...)
end
assert(sidebar.refresh())
assert(redraw_writes >= 3, "did not exercise failed rollback")
assert(not vim.bo[buf].modifiable)
fixture.equal(target, row("project-03"))
local active, focused, load = api.state.active, api.agent.focused, api.session.load
local activated
api.state.active = function()
    return sessions
end
api.agent.focused = function()
    return true
end
api.session.load = function(id)
    activated = id
    return true
end
local function enter()
    vim.api.nvim_win_set_cursor(win, { target, 0 })
    return vim.fn.maparg("<CR>", "n", false, true).callback()
end
assert(not enter())
fixture.equal(nil, activated)
vim.api.nvim_buf_set_lines = set_lines
assert(sidebar.refresh())
assert(enter())
fixture.equal("project-03", activated)
api.state.active, api.agent.focused, api.session.load = active, focused, load

-- Entering a new tab copies the shared view without rewriting identical rows.
sidebar.configure({ mode = "agents" })
assert(sidebar.refresh())
vim.api.nvim_win_set_cursor(win, { row("project-12"), 2 })
local view = vim.api.nvim_win_call(win, function()
    vim.cmd.normal({ args = { "zt" }, bang = true })
    return vim.fn.winsaveview()
end)
assert(view.topline > 1)
local width = vim.api.nvim_win_get_width(win)
local prior_tick = vim.api.nvim_buf_get_changedtick(buf)
clears = {}
vim.cmd.tabnew()
local pane = vim.fn.bufwinid(buf)
assert(pane ~= -1 and pane ~= win and vim.api.nvim_win_is_valid(win))
fixture.equal(width, vim.api.nvim_win_get_width(pane))
fixture.equal(view, vim.api.nvim_win_call(pane, vim.fn.winsaveview))
fixture.equal(prior_tick, vim.api.nvim_buf_get_changedtick(buf))
fixture.equal({}, clears)

-- Width options must invalidate the fitted rows, even on a host where the
-- option does not change any cells in this particular fixture.
assert(sidebar.refresh())
local prior_builds, emoji = builds, vim.o.emoji
vim.o.emoji = not emoji
assert(sidebar.refresh())
fixture.equal(prior_builds + 1, builds)
vim.o.emoji = emoji

rows.build_active, vim.api.nvim_buf_set_lines, vim.api.nvim_buf_clear_namespace =
    build, set_lines, clear_namespace
assert(sidebar.close())
