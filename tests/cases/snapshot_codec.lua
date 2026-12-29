fixture.setup()
local snapshot = require("sess.snapshot")
local editor = require("sess.editor")
local api = vim.api

local file = fixture.root .. "/% | echo 'not a command'.txt"
vim.fn.writefile({ "one", "two", "three", "four" }, file)
local buf = vim.fn.bufadd(file)
api.nvim_win_set_buf(0, buf)
vim.cmd("rightbelow vsplit")
api.nvim_win_set_cursor(0, { 3, 0 })
vim.cmd.lcd(fixture.directory("window"))
local ordinary = vim.fn.bufadd(fixture.root .. "/hidden.txt")
vim.bo[ordinary].buflisted = true
assert(require("sess.ui.sidebar").open(false))
local panel = assert(editor.sidebar_window())
local panel_buf = api.nvim_win_get_buf(panel)
api.nvim_set_current_win(panel)
vim.cmd.lcd(fixture.directory("sidebar"))

local record = vim.json.decode(vim.json.encode(snapshot.project(editor.capture(), "example")))
assert(snapshot.validate(record))
fixture.equal(2, #record.buffers)
fixture.equal(file, record.buffers[1].path)
local tab = record.tabs[1]
fixture.equal(2, #tab.windows)
fixture.equal(tab.windows[1].buffer, tab.windows[2].buffer)
fixture.equal(fixture.directory("window"), tab.windows[tab.selected].cwd)

local function rejects(edit, status)
    local bad = vim.deepcopy(record)
    edit(bad)
    local ok, err, reason = snapshot.validate(bad)
    assert(not ok and err, tostring(err))
    fixture.equal(status or "invalid", reason)
end
rejects(function(bad)
    bad.version = 2
end, "unsupported")
rejects(function(bad)
    bad.buffers[1].path = "relative.txt"
end)
rejects(function(bad)
    bad.buffers[1].path = file .. "\0trailing"
end)
rejects(function(bad)
    bad.tabs[1].layout[2][2][2] = bad.tabs[1].layout[2][1][2]
end)
rejects(function(bad)
    bad.tabs[1].layout[3][2] = 0
end)
rejects(function(bad)
    bad.tabs[1].windows[1].view.lnum = 2 ^ 32
end)
rejects(function(bad)
    bad.tabs[1].windows[1].buffer = 3
end)
rejects(function(bad)
    bad.tabs[1].windows[1].winid = 1000
end)
rejects(function(bad)
    bad.buffers[1].command = "echo unwanted"
end)

local materialized = snapshot.materialize(record)
assert(editor.protected(function()
    return editor.restore(materialized)
end))
fixture.equal(buf, api.nvim_get_current_buf())
fixture.equal(file, api.nvim_buf_get_name(buf))
fixture.equal({ 3, 0 }, api.nvim_win_get_cursor(0))
fixture.equal(panel_buf, api.nvim_win_get_buf(panel))
assert(vim.bo[ordinary].buflisted)
