fixture.setup()
local editor = require("sess.editor")
local sidebar = require("sess.ui.sidebar")

local destination = vim.api.nvim_get_current_tabpage()
local destination_win = vim.api.nvim_get_current_win()
vim.cmd.tabnew()
local host = vim.api.nvim_get_current_tabpage()
local host_win = vim.api.nvim_get_current_win()
assert(sidebar.open(false))
local panel = assert(editor.sidebar_window(host))
local retained = assert(editor.sidebar_window(destination))
local panel_buf = vim.api.nvim_win_get_buf(panel)
local destination_width = vim.api.nvim_win_get_width(destination_win)
sidebar.stop() -- Cleanup must not rely on a polling refresh.

local notifications = {}
vim.notify = function(message)
    notifications[#notifications + 1] = message
end

-- Enter another tab without waiting for any deferred window cleanup.
vim.api.nvim_win_close(host_win, false)
vim.api.nvim_set_current_tabpage(destination)
fixture.equal(destination_win, vim.api.nvim_get_current_win())
local focus_changes = {}
vim.api.nvim_create_autocmd({ "TabEnter", "WinEnter" }, {
    callback = function()
        focus_changes[#focus_changes + 1] = vim.api.nvim_get_current_win()
    end,
})
assert(
    vim.wait(1000, function()
        return not vim.api.nvim_tabpage_is_valid(host) and editor.sidebar_window() == retained
    end),
    "the empty background tab should close without disturbing the current sidebar view"
)

fixture.equal(destination, vim.api.nvim_get_current_tabpage())
fixture.equal(destination_win, vim.api.nvim_get_current_win())
assert(not vim.api.nvim_win_is_valid(panel))
fixture.equal(nil, editor.sidebar_window(host))
fixture.equal(destination_width, vim.api.nvim_win_get_width(destination_win))
local panels = vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_buf(win) == panel_buf
end, vim.api.nvim_list_wins())
fixture.equal({ retained }, panels)
fixture.equal({}, focus_changes)
fixture.equal({}, notifications)
