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
sidebar.configure({ refresh_interval = 50 })
assert(sidebar.open())
local win = vim.api.nvim_get_current_win()
local buf = vim.api.nvim_win_get_buf(win)
local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
fixture.equal({ 4, 0 }, vim.api.nvim_win_get_cursor(win))
assert(lines[3]:find("◆", 1, true))
assert(lines[4]:find("●", 1, true))

vim.api.nvim_win_set_cursor(win, { #lines, 4 })
snapshot.current_id, previous = "one", snapshot.sessions[2]
assert(sidebar.refresh())
fixture.equal({ 3, 0 }, vim.api.nvim_win_get_cursor(win))
lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
assert(lines[3]:find("●", 1, true))
assert(lines[4]:find("◆", 1, true))

vim.api.nvim_win_set_cursor(win, { 4, 3 })
assert(sidebar.refresh())
fixture.equal({ 4, 3 }, vim.api.nvim_win_get_cursor(win))

-- Refresh must not pull the cursor back into the session rows when the user
-- moves onto the title, separators, or footer.
for _, position in ipairs({
    { 1, 4 },
    { 2, 3 },
    { #lines - 3, 3 },
    { #lines - 2, 4 },
    { #lines - 1, 0 },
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

-- Explicit session navigation must still move from the footer into the list.
vim.fn.maparg("<C-j>", "n", false, true).callback()
fixture.equal({ 3, 0 }, vim.api.nvim_win_get_cursor(win))
vim.fn.maparg("<C-k>", "n", false, true).callback()
fixture.equal({ 4, 0 }, vim.api.nvim_win_get_cursor(win))

-- Retain the view on reopen until a different session is attached.
local footer = { #lines, 4 }
vim.api.nvim_win_set_cursor(win, footer)
assert(sidebar.close())
local rows = require("sess.ui.rows")
local build_active = rows.build_active
rows.build_active = function()
    error("injected reopen failure")
end
assert(not sidebar.open())
rows.build_active = build_active
assert(sidebar.open())
win = vim.api.nvim_get_current_win()
fixture.equal(footer, vim.api.nvim_win_get_cursor(win))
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
fixture.equal({ 4, 0 }, vim.api.nvim_win_get_cursor(0))

-- A reattached session can still be the last one detached.
previous = snapshot.sessions[2]
assert(sidebar.refresh())
assert(vim.api.nvim_buf_get_lines(buf, 3, 4, false)[1]:find("●", 1, true))

-- Shrinking the sidebar before a highlight failure must preserve its view.
win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_cursor(win, footer)
local view = vim.fn.winsaveview()
local previous_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
snapshot.sessions, snapshot.current_id, previous = {}, nil, nil
local add_highlight = vim.api.nvim_buf_add_highlight
local failed = false
vim.api.nvim_buf_add_highlight = function(target, ...)
    if target == buf and not failed then
        failed = true
        error("injected highlight failure")
    end
    return add_highlight(target, ...)
end
assert(sidebar.refresh())
vim.api.nvim_buf_add_highlight = add_highlight
assert(failed)
fixture.equal(previous_lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
fixture.equal(view, vim.fn.winsaveview())

-- Unloading the last visible row keeps the cursor on the same footer line.
assert(sidebar.refresh())
local empty_footer = { vim.api.nvim_buf_line_count(buf), footer[2] }
fixture.equal(empty_footer, vim.api.nvim_win_get_cursor(win))
assert(sidebar.refresh())
fixture.equal(empty_footer, vim.api.nvim_win_get_cursor(win))
assert(sidebar.close())
assert(sidebar.open())
fixture.equal(empty_footer, vim.api.nvim_win_get_cursor(0))
assert(sidebar.close())
