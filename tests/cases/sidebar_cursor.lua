fixture.setup()

local api = require("sess.api")
local snapshot = {
    sessions = {
        { id = "one", metadata = { name = "one", cwd = fixture.root .. "/one" } },
        { id = "two", metadata = { name = "two", cwd = fixture.root .. "/two" } },
    },
    current_id = "two",
    agents_by_id = {},
}
local previous = snapshot.sessions[1]
api.state.prev = function()
    return previous
end
local refreshes = 0
api.active.initial_snapshot = function()
    return snapshot
end
api.active.snapshot_async = function(callback)
    refreshes = refreshes + 1
    callback(snapshot)
    return function() end
end

local sidebar = require("sess.ui.sidebar")
sidebar.configure({ refresh_interval = 50, mode = "agents", cursor_follow = "tab" })
assert(sidebar.open())
local win = vim.api.nvim_get_current_win()
local buf = vim.api.nvim_win_get_buf(win)
local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
fixture.equal({ 5, 0 }, vim.api.nvim_win_get_cursor(win))
assert(lines[3]:find("◆", 1, true))
assert(lines[5]:find("●", 1, true))

vim.api.nvim_win_set_cursor(win, { #lines, 4 })
snapshot.current_id, previous = "one", snapshot.sessions[2]
assert(sidebar.refresh())
fixture.equal({ 3, 0 }, vim.api.nvim_win_get_cursor(win))
lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
assert(lines[3]:find("●", 1, true))
assert(lines[5]:find("◆", 1, true))

vim.api.nvim_win_set_cursor(win, { 6, 3 })
assert(sidebar.refresh())
fixture.equal({ 6, 3 }, vim.api.nvim_win_get_cursor(win))

-- Refresh must not pull the cursor back into the session rows when the user
-- moves onto the title or separators.
for _, position in ipairs({
    { 1, 4 },
    { 2, 3 },
    { #lines, 4 },
}) do
    vim.api.nvim_win_set_cursor(win, position)
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
    assert(sidebar.refresh())
    fixture.equal(position, vim.api.nvim_win_get_cursor(win))
    local previous_refreshes = refreshes
    assert(
        vim.wait(1000, function()
            return refreshes > previous_refreshes
        end, 10),
        "sidebar should continue polling"
    )
    fixture.equal(position, vim.api.nvim_win_get_cursor(win))
end

-- Explicit session navigation must still move from the bottom separator into the list.
vim.fn.maparg("<C-j>", "n", false, true).callback()
fixture.equal({ 3, 0 }, vim.api.nvim_win_get_cursor(win))
vim.fn.maparg("<C-k>", "n", false, true).callback()
fixture.equal({ 5, 0 }, vim.api.nvim_win_get_cursor(win))

-- Retain the view on reopen until a different session is attached.
local bottom_separator = { #lines, 4 }
vim.api.nvim_win_set_cursor(win, bottom_separator)
assert(sidebar.close())
local rows = require("sess.ui.rows")
local build_active = rows.build_active
rows.build_active = function()
    error("injected reopen failure")
end
-- An unchanged reopen may reuse the prior rows. Force an actual model change.
local metadata = snapshot.sessions[1].metadata
local original_name = metadata.name
metadata.name = original_name .. " changed"
assert(not sidebar.open())
metadata.name = original_name
rows.build_active = build_active
assert(sidebar.open())
win = vim.api.nvim_get_current_win()
fixture.equal(bottom_separator, vim.api.nvim_win_get_cursor(win))
local header = { 3, 5 }
vim.api.nvim_win_set_cursor(win, header)
vim.api.nvim_win_close(win, false)
local closed = false
vim.schedule(function()
    closed = true
end)
assert(vim.wait(1000, function()
    return closed
end))
assert(sidebar.open())
fixture.equal(header, vim.api.nvim_win_get_cursor(0))
assert(sidebar.close())
snapshot.current_id, previous = "two", snapshot.sessions[1]
assert(sidebar.open())
fixture.equal({ 5, 0 }, vim.api.nvim_win_get_cursor(0))

-- A reattached session can still be the last one detached.
previous = snapshot.sessions[2]
assert(sidebar.refresh())
assert(vim.api.nvim_buf_get_lines(buf, 4, 5, false)[1]:find("●", 1, true))

-- A render failure after shrinking the sidebar must preserve its view.
win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_cursor(win, bottom_separator)
local view = vim.fn.winsaveview()
local previous_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
local namespace = vim.api.nvim_get_namespaces()["sess-sidebar"]
local function shaded_lines()
    local lines = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, namespace, 0, -1, { details = true })) do
        if mark[4].line_hl_group then
            lines[#lines + 1] = mark[2] + 1
        end
    end
    return lines
end
fixture.equal({ 3, 4, 5, 6 }, shaded_lines())
local initial_sessions = snapshot.sessions
snapshot.sessions, snapshot.current_id, previous = {}, nil, nil
local set_lines = vim.api.nvim_buf_set_lines
local failed = false
vim.api.nvim_buf_set_lines = function(target, ...)
    set_lines(target, ...)
    if target == buf and not failed then
        failed = true
        error("injected buffer update failure")
    end
end
assert(sidebar.refresh())
vim.api.nvim_buf_set_lines = set_lines
assert(failed)
fixture.equal(previous_lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
fixture.equal({ 3, 4, 5, 6 }, shaded_lines())
fixture.equal(view, vim.fn.winsaveview())

-- Unloading the last visible row keeps the cursor on the bottom separator.
assert(sidebar.refresh())
fixture.equal({}, shaded_lines())
local empty_separator = { vim.api.nvim_buf_line_count(buf), bottom_separator[2] }
fixture.equal(empty_separator, vim.api.nvim_win_get_cursor(win))
assert(sidebar.refresh())
fixture.equal(empty_separator, vim.api.nvim_win_get_cursor(win))
assert(sidebar.close())
assert(sidebar.open())
fixture.equal(empty_separator, vim.api.nvim_win_get_cursor(0))

-- A session appearing without a switch keeps the cursor on the separator.
snapshot.sessions = { initial_sessions[1] }
assert(sidebar.refresh())
fixture.equal(
    { vim.api.nvim_buf_line_count(buf), empty_separator[2] },
    vim.api.nvim_win_get_cursor(0)
)
assert(sidebar.close())

-- A long list must keep its viewport when the current or selected row moves
-- off screen. Explicit navigation can still scroll past the window edge.
local sessions = {}
for index = 1, 150 do
    local id = "session-" .. index
    sessions[index] = { id = id, metadata = { name = id, cwd = fixture.root .. "/" .. id } }
end
snapshot.sessions, snapshot.current_id = sessions, sessions[1].id
assert(sidebar.open())
win = vim.api.nvim_get_current_win()
assert(sidebar.session_visible(sessions[1]))
vim.api.nvim_win_set_cursor(win, { 10, 0 })
vim.cmd("normal! zt")
local topline = vim.fn.line("w0")
local bottom = vim.fn.line("w$")
assert(topline > 1 and bottom < #sessions)
assert(not sidebar.session_visible(sessions[1]))
local destination = sessions[#sessions]
assert(not sidebar.session_visible(destination))
vim.api.nvim_win_set_cursor(win, { bottom, 0 })
snapshot.current_id = destination.id
assert(sidebar.refresh())
vim.cmd.redraw()
fixture.equal(topline, vim.fn.line("w0"))
fixture.equal({ bottom, 0 }, vim.api.nvim_win_get_cursor(win))
assert(not sidebar.session_visible(destination))

local bottom_session = math.floor((bottom - 3) / 2) + 1
table.insert(sessions, table.remove(sessions, bottom_session))
assert(sidebar.refresh())
vim.cmd.redraw()
fixture.equal(topline, vim.fn.line("w0"))
fixture.equal({ bottom, 0 }, vim.api.nvim_win_get_cursor(win))
local next_header = vim.fn.maparg("<C-j>", "n", false, true).callback
local prev_header = vim.fn.maparg("<C-k>", "n", false, true).callback
assert(next_header())
fixture.equal({ 3 + bottom_session * 2, 0 }, vim.api.nvim_win_get_cursor(win))
assert(vim.fn.line("w0") > topline)

-- Header moves in a committed view should not diff the rendered lines or
-- disturb their highlights, even when wrapping from one end to the other.
local function marks()
    return vim.api.nvim_buf_get_extmarks(buf, namespace, 0, -1, {})
end
lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
local last_header = #lines - 2
local mark_ids = marks()
local changedtick = vim.api.nvim_buf_get_changedtick(buf)
local refresh_count = refreshes
local comparisons, deep_equal = 0, vim.deep_equal
vim.deep_equal = function(...)
    comparisons = comparisons + 1
    return deep_equal(...)
end
vim.api.nvim_win_set_cursor(win, { last_header, 0 })
local next_ok = next_header()
local after_next = vim.api.nvim_win_get_cursor(win)
local prev_ok = prev_header()
vim.deep_equal = deep_equal
assert(next_ok and prev_ok)
fixture.equal(0, comparisons)
fixture.equal({ 3, 0 }, after_next)
fixture.equal({ last_header, 0 }, vim.api.nvim_win_get_cursor(win))
fixture.equal(win, vim.api.nvim_get_current_win())
fixture.equal(changedtick, vim.api.nvim_buf_get_changedtick(buf))
fixture.equal(mark_ids, marks())

-- Navigation still repairs a cleared namespace and a corrupted buffer.
vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
fixture.equal({}, marks())
assert(next_header())
fixture.equal({ 3, 0 }, vim.api.nvim_win_get_cursor(win))
fixture.equal(#mark_ids, #marks())
fixture.equal(changedtick, vim.api.nvim_buf_get_changedtick(buf))
vim.bo[buf].modifiable = true
vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "external edit" })
vim.bo[buf].modifiable = false
vim.api.nvim_win_set_cursor(win, { last_header, 0 })
assert(next_header())
fixture.equal({ 5, 0 }, vim.api.nvim_win_get_cursor(win))
fixture.equal(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false))

-- A changed heading or width must use the updated geometry for navigation.
local tabline = require("sess.ui.tabline")
local heading_visible = tabline.heading_visible
tabline.heading_visible = function()
    return true
end
assert(prev_header())
fixture.equal({ 2, 0 }, vim.api.nvim_win_get_cursor(win))
local narrower = vim.api.nvim_win_get_width(win) - 1
vim.api.nvim_win_set_width(win, narrower)
assert(next_header())
fixture.equal({ 4, 0 }, vim.api.nvim_win_get_cursor(win))
fixture.equal({ string.rep("─", narrower) }, vim.api.nvim_buf_get_lines(buf, 0, 1, false))
tabline.heading_visible = heading_visible
fixture.equal(refresh_count, refreshes)
assert(sidebar.close())
