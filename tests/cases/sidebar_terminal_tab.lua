fixture.setup()
local api = vim.api
local sidebar = require("sess.ui.sidebar")
assert(require("sess.api").session.create(fixture.directory("project"), { name = "project" }))
local file_tab = api.nvim_get_current_tabpage()
local file = api.nvim_get_current_win()
assert(sidebar.open(false))
local file_sidebar = vim.fn.bufwinid("Sess Sidebar")

vim.cmd.tabnew()
local terminal_tab = api.nvim_get_current_tabpage()
local terminal = api.nvim_get_current_win()
local job = vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true })
assert(job > 0)
local terminal_sidebar = vim.fn.bufwinid("Sess Sidebar")
local width = api.nvim_win_get_width(terminal)
assert(terminal_sidebar ~= -1 and terminal_sidebar ~= terminal)

-- Keep the terminal at the same width even while its tab is in the background.
api.nvim_set_current_win(terminal_sidebar)
api.nvim_set_current_tabpage(file_tab)
fixture.equal(file, api.nvim_get_current_win())
fixture.equal(width, api.nvim_win_get_width(terminal))
api.nvim_set_current_tabpage(terminal_tab)
fixture.equal(terminal, api.nvim_get_current_win())
fixture.equal(terminal_sidebar, vim.fn.bufwinid("Sess Sidebar"))
fixture.equal(width, api.nvim_win_get_width(terminal))

-- Closing the sidebar clears inactive splits too, without closing content tabs.
assert(sidebar.close())
assert(not api.nvim_win_is_valid(file_sidebar) and not api.nvim_win_is_valid(terminal_sidebar))
assert(api.nvim_win_is_valid(file) and api.nvim_win_is_valid(terminal))

-- Snapshot suspension also removes inactive splits before capturing layouts.
assert(sidebar.open(false))
terminal_sidebar = vim.fn.bufwinid("Sess Sidebar")
api.nvim_set_current_tabpage(file_tab)
assert(require("sess.editor").write_snapshot(fixture.root .. "/snapshot.vim"))
assert(not api.nvim_win_is_valid(terminal_sidebar))
assert(sidebar.is_open() and vim.fn.bufwinid("Sess Sidebar") ~= -1)
vim.fn.jobstop(job)
