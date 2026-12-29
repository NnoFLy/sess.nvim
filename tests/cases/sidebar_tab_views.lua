fixture.setup()
local api = vim.api
local editor = require("sess.editor")
local sidebar = require("sess.ui.sidebar")

vim.o.columns = 80
vim.o.lines = 24
vim.o.winminwidth = 10
local snapshot = { sessions = {}, agents_by_id = {} }
for i = 1, 25 do
    local id = "session-" .. i
    snapshot.sessions[i] = { id = id, metadata = { name = id, cwd = fixture.root } }
end
local active = require("sess.api").active
active.initial_snapshot = function()
    return snapshot
end
active.snapshot_async = function(callback)
    callback(snapshot)
    return function() end
end
sidebar.configure({ width = 48, mode = "agents", cursor_follow = "none" })

local roomy = api.nvim_get_current_tabpage()
local roomy_edit = api.nvim_get_current_win()
vim.cmd.tabnew()
local constrained = api.nvim_get_current_tabpage()
for _ = 1, 4 do
    vim.cmd.vsplit()
end
local constrained_edit = api.nvim_get_current_win()
assert(sidebar.open(false))
local narrow = assert(editor.sidebar_window(constrained))
local wide = assert(editor.sidebar_window(roomy))
local narrow_width = api.nvim_win_get_width(narrow)
assert(narrow_width < 48)
fixture.equal(48, api.nvim_win_get_width(wide))
fixture.equal(api.nvim_win_get_buf(wide), api.nvim_win_get_buf(narrow))
fixture.equal(constrained_edit, api.nvim_get_current_win())

-- Neither a narrow active view nor an ordinary tab switch should change
-- the preferred width or resize editing splits in another prepared tab.
local function geometry(tab)
    local widths = {}
    for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
        widths[win] = api.nvim_win_get_width(win)
    end
    return widths
end
local roomy_geometry = geometry(roomy)
local constrained_geometry = geometry(constrained)
api.nvim_win_call(narrow, function()
    vim.fn.winrestview({ lnum = 30, col = 2, topline = 24 })
end)
local view = api.nvim_win_call(narrow, vim.fn.winsaveview)
assert(view.topline > 1)
api.nvim_set_current_tabpage(roomy)
fixture.equal(roomy_edit, api.nvim_get_current_win())
local incoming = api.nvim_win_call(wide, vim.fn.winsaveview)
fixture.equal(
    { view.lnum, view.col, view.topline },
    { incoming.lnum, incoming.col, incoming.topline }
)
fixture.equal(roomy_geometry, geometry(roomy))
fixture.equal(constrained_geometry, geometry(constrained))

vim.cmd.tabnew()
local new_view = assert(editor.sidebar_window())
fixture.equal(48, api.nvim_win_get_width(new_view))
assert(new_view ~= wide and new_view ~= narrow)
assert(sidebar.close())
for _, win in ipairs({ wide, narrow, new_view }) do
    assert(not api.nvim_win_is_valid(win))
end

-- A tab with no spare column for a sidebar must not prevent other tabs
-- from opening it. Once there is room, entering it prepares its view.
vim.o.winminwidth = 8
vim.cmd.tabnew()
local full = api.nvim_get_current_tabpage()
for _ = 1, 8 do
    vim.cmd.vsplit()
end
local extra = api.nvim_get_current_win()
local full_geometry = geometry(full)
assert(sidebar.open(false))
local roomy_view = assert(editor.sidebar_window(roomy))
fixture.equal(nil, editor.sidebar_window(full))
fixture.equal(full_geometry, geometry(full))
fixture.equal(full, api.nvim_get_current_tabpage())

api.nvim_set_current_tabpage(roomy)
api.nvim_set_current_tabpage(full)
fixture.equal(nil, editor.sidebar_window(full))
fixture.equal(extra, api.nvim_get_current_win())
fixture.equal(full_geometry, geometry(full))
api.nvim_set_current_tabpage(roomy)
fixture.equal(roomy_view, editor.sidebar_window())

api.nvim_win_close(extra, false)
api.nvim_set_current_tabpage(full)
local prepared_view = assert(editor.sidebar_window(full))
assert(prepared_view ~= roomy_view)
fixture.equal(api.nvim_win_get_buf(roomy_view), api.nvim_win_get_buf(prepared_view))
assert(sidebar.close())
