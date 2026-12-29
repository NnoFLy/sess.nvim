local key = "<C-w>o"
local alias = "<C-w><C-o>"
local user_calls = 0
vim.keymap.set("n", alias, function()
    user_calls = user_calls + 1
end)

fixture.setup()
local sidebar = require("sess.ui.sidebar")
local content = vim.api.nvim_get_current_win()

local function press(keys)
    vim.api.nvim_feedkeys(vim.keycode(keys), "mx", false)
    vim.wait(20)
end

local function sidebar_window()
    assert(sidebar.is_open(), "sidebar should stay open")
    return sidebar.tabline_geometry().win
end

assert(sidebar.open())
local win = sidebar_window()
local original_sidebar = win
local buf = vim.api.nvim_win_get_buf(win)
vim.api.nvim_win_set_width(win, 24)
vim.api.nvim_win_set_cursor(win, { 1, 3 })
vim.api.nvim_set_current_win(content)
vim.cmd.split()
local other = vim.api.nvim_get_current_win()
press(alias)
fixture.equal(1, user_calls)
assert(vim.api.nvim_win_is_valid(content))
press(key)
assert(not vim.api.nvim_win_is_valid(content))
fixture.equal(other, vim.api.nvim_get_current_win())
win = sidebar_window()
fixture.equal(original_sidebar, win)
fixture.equal(buf, vim.api.nvim_win_get_buf(win))
fixture.equal(24, vim.api.nvim_win_get_width(win))
fixture.equal({ 1, 3 }, vim.api.nvim_win_get_cursor(win))

vim.keymap.del("n", alias)
sidebar.configure({})
vim.cmd.vsplit()
local recent = vim.api.nvim_get_current_win()
vim.api.nvim_set_current_win(win)
press(alias)
assert(not vim.api.nvim_win_is_valid(other))
fixture.equal(recent, vim.api.nvim_get_current_win())

vim.cmd.vsplit()
local counted = vim.api.nvim_get_current_win()
local number = vim.fn.winnr()
vim.api.nvim_set_current_win(recent)
press(tostring(number) .. key)
assert(not vim.api.nvim_win_is_valid(recent))
fixture.equal(counted, vim.api.nvim_get_current_win())
win = sidebar_window()

vim.cmd.split()
local previous = vim.api.nvim_get_current_win()
vim.api.nvim_set_current_win(counted)
press(tostring(vim.fn.win_id2win(win)) .. key)
assert(not vim.api.nvim_win_is_valid(previous))
fixture.equal(counted, vim.api.nvim_get_current_win())

vim.cmd.new()
local modified = vim.api.nvim_get_current_win()
local modified_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(modified_buf, 0, -1, false, { "unsaved work" })
local clean = vim.api.nvim_open_win(vim.api.nvim_create_buf(true, false), false, {
    split = "below",
    win = modified,
})
vim.o.hidden = false
vim.api.nvim_set_current_win(counted)
local notices = {}
vim.notify = function(message)
    notices[#notices + 1] = message
end
press(key)
assert(vim.api.nvim_win_is_valid(modified))
assert(not vim.api.nvim_win_is_valid(clean))
assert(vim.bo[modified_buf].modified)
fixture.equal({ "unsaved work" }, vim.api.nvim_buf_get_lines(modified_buf, 0, -1, false))
fixture.equal(counted, vim.api.nvim_get_current_win())
fixture.equal(24, vim.api.nvim_win_get_width(sidebar_window()))
assert(table.concat(notices, "\n"):find("No write since last change", 1, true))

vim.o.hidden = true
assert(sidebar.close())
press(key)
assert(not vim.api.nvim_win_is_valid(modified))
fixture.equal({ counted }, vim.api.nvim_tabpage_list_wins(0))
assert(not sidebar.is_open())
assert(vim.bo[modified_buf].modified)

assert(sidebar.open())
vim.api.nvim_set_current_win(counted)
vim.cmd.new()
local scratch_win, scratch = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
vim.bo[scratch].buftype = "nofile"
vim.bo[scratch].bufhidden = "wipe"
vim.api.nvim_buf_set_lines(scratch, 0, -1, false, { "scratch content" })
vim.api.nvim_set_current_win(counted)
vim.o.hidden = false
press(key)
assert(not vim.api.nvim_win_is_valid(scratch_win))
assert(vim.api.nvim_buf_is_loaded(scratch))
fixture.equal({ "scratch content" }, vim.api.nvim_buf_get_lines(scratch, 0, -1, false))
fixture.equal("wipe", vim.bo[scratch].bufhidden)
sidebar_window()
