fixture.setup()
local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
local dir = fixture.directory("project")
assert(api.session.create(dir, { id = "project" }))
local file = dir .. "/file.txt"
vim.fn.writefile({ "one", "two", "three", "four" }, file)
vim.cmd.edit(file)
vim.cmd("rightbelow vsplit")
vim.api.nvim_win_set_width(0, 27)
vim.cmd("rightbelow split")
vim.api.nvim_win_set_cursor(0, { 4, 0 })
vim.cmd.lcd(fixture.directory("window"))
require("sess.tab_name").set(0, "Working split")
local selected = vim.api.nvim_get_current_tabpage()
vim.cmd("0tabnew")
vim.cmd.tcd(fixture.directory("tab"))
require("sess.tab_name").set(0, "Other tab")
vim.api.nvim_set_current_tabpage(selected)
assert(sidebar.open())
local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
local saved = require("sess.editor").capture().tabs[2]
local weights = saved.layout[3]
local ratio = weights[2] / (weights[1] + weights[2])
assert(api.session.save())
assert(vim.api.nvim_win_get_buf(win) == buf)

for _, open in ipairs({ false, true }) do
    fixture.startup(([[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({store_path = root .. "/store", auto_resume = false, auto_save = false}))
after_startup(function()
    local nvim = vim.api
    vim.o.columns = 110
    local host = nvim.nvim_get_current_tabpage()
    local sidebar = require("sess.ui.sidebar")
    local panel, panel_buf, panel_width
    if %s then
        assert(sidebar.open())
        panel = nvim.nvim_get_current_win()
        panel_buf = nvim.nvim_win_get_buf(panel)
        panel_width = nvim.nvim_win_get_width(panel)
    end
    assert(require("sess.api").session.load("project"))
    assert(nvim.nvim_get_current_tabpage() == host)
    assert(vim.fn.tabpagenr() == 2)
    assert(vim.fn.getcwd(-1, -1) == root .. "/project")
    assert(vim.fn.getcwd() == root .. "/window" and vim.fn.haslocaldir(0) == 1)
    assert(vim.fn.getcwd(-1, 1) == root .. "/tab")
    assert(vim.fn.haslocaldir(-1, 1) == 1)
    assert(require("sess.tab_name").get(host) == "Working split")
    assert(require("sess.tab_name").get(nvim.nvim_list_tabpages()[1]) == "Other tab")
    assert(nvim.nvim_buf_get_name(0) == root .. "/project/file.txt")
    assert(nvim.nvim_win_get_cursor(0)[1] == 4)
    local leaves = vim.fn.win_findbuf(nvim.nvim_get_current_buf())
    assert(#leaves == 3)
    local occupied = vim.o.columns - (panel_width and panel_width + 1 or 0)
    assert(math.abs(nvim.nvim_win_get_width(0) / (occupied - 1) - %.8f) < 0.03)
    if panel then
        assert(nvim.nvim_win_get_buf(panel) == panel_buf)
        assert(nvim.nvim_win_get_width(panel) == panel_width)
    else
        assert(not sidebar.is_open())
    end
end)
]]):format(tostring(open), ratio))
end
assert(sidebar.close())
