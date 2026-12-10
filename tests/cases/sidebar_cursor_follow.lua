local sess = require("sess")
local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")

local ok, err = sess.setup({ sidebar = { cursor_follow = "invalid" } })
fixture.equal(false, ok)
fixture.equal("sidebar.cursor_follow must be tab, session or none", err)
fixture.setup()
fixture.equal("tab", api.opts.get().sidebar.cursor_follow)

for _, id in ipairs({ "first", "second" }) do
    assert(api.session.create(fixture.directory(id), { id = id, name = id }))
end
assert(sidebar.open())
local buf = vim.api.nvim_get_current_buf()
local function sidebar_win()
    local win = vim.fn.bufwinid(buf)
    assert(win > 0)
    return win
end

local function wait_current_header(name)
    local row
    assert(vim.wait(1000, function()
        for line, text in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
            if text:find("●", 1, true) and text:find(name, 1, true) then
                row = line
                return true
            end
        end
    end))
    return row
end

local title = { 1, 0 }
fixture.equal({ wait_current_header("second") + 2, 0 }, vim.api.nvim_win_get_cursor(sidebar_win()))
vim.api.nvim_win_set_cursor(sidebar_win(), title)
assert(api.session.load("first"))
fixture.equal({ wait_current_header("first") + 2, 0 }, vim.api.nvim_win_get_cursor(sidebar_win()))

sidebar.configure({ cursor_follow = "session" })
assert(api.session.load("second"))
local header = wait_current_header("second")
fixture.equal({ header, 0 }, vim.api.nvim_win_get_cursor(sidebar_win()))
assert(vim.api.nvim_buf_get_lines(buf, header + 1, header + 2, false)[1]:find("> 1:", 1, true))

vim.api.nvim_win_set_cursor(sidebar_win(), title)
vim.cmd.tabnew()
fixture.equal(title, vim.api.nvim_win_get_cursor(sidebar_win()))

local options = api.opts.get().sidebar
options.cursor_follow = "none"
assert(api.opts.validate_sidebar(options))
sidebar.configure({ cursor_follow = "none" })
assert(api.session.load("first"))
wait_current_header("first")
fixture.equal(title, vim.api.nvim_win_get_cursor(sidebar_win()))
vim.cmd.tabnew()
fixture.equal(title, vim.api.nvim_win_get_cursor(sidebar_win()))
assert(sidebar.close())
