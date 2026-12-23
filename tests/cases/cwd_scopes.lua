fixture.setup()

local api = require("sess.api")
local nvim = vim.api

local global = fixture.directory("global")
local ok, err, a = api.session.create(global)
assert(ok, err)

local scoped = {}
for index = 1, 2 do
    scoped[index] = {
        tab = fixture.directory("tab-" .. index),
        window = fixture.directory("window-" .. index),
    }
    if index > 1 then
        vim.cmd.tabnew()
    end
    vim.cmd("rightbelow vsplit")
    vim.cmd.tcd(scoped[index].tab)
    vim.cmd.lcd(scoped[index].window)
    nvim.nvim_set_current_win(nvim.nvim_tabpage_list_wins(0)[1])
end
vim.cmd.tabfirst()

local function editing_windows(tab)
    local windows = {}
    for _, win in ipairs(nvim.nvim_tabpage_list_wins(tab)) do
        if not vim.b[nvim.nvim_win_get_buf(win)].sess_transient_ui then
            windows[#windows + 1] = win
        end
    end
    return windows
end

local function assert_scoped_cwds()
    fixture.equal(global, vim.fn.getcwd(-1, -1))
    local tabs = nvim.nvim_list_tabpages()
    fixture.equal(2, #tabs)
    local actual, expected, local_scopes = {}, {}, {}
    for index, tab in ipairs(tabs) do
        local windows = editing_windows(tab)
        fixture.equal(2, #windows)
        actual[index] = { vim.fn.getcwd(windows[1], index), vim.fn.getcwd(windows[2], index) }
        expected[index] = { scoped[index].tab, scoped[index].window }
        local_scopes[index] = {
            vim.fn.haslocaldir(-1, index),
            vim.fn.haslocaldir(windows[1], index),
            vim.fn.haslocaldir(windows[2], index),
        }
    end
    fixture.equal(expected, actual)
    fixture.equal({ { 1, 0, 1 }, { 1, 0, 1 } }, local_scopes)
end

local b_dir = fixture.directory("b")
local function assert_global_only_cwd()
    fixture.equal(b_dir, vim.fn.getcwd(-1, -1))
    fixture.equal(0, vim.fn.haslocaldir(-1, 1))
    local windows = editing_windows(0)
    fixture.equal(1, #windows)
    fixture.equal(0, vim.fn.haslocaldir(windows[1], 1))
    fixture.equal(b_dir, vim.fn.getcwd(windows[1], 1))
end

assert_scoped_cwds()
local b
ok, err, b = api.session.create(b_dir)
assert(ok, err)
assert_global_only_cwd()
assert(api.session.load(a))
assert_scoped_cwds()

-- A focused sidebar is removed and reopened during the switch; its own local
-- directory must not be captured as the working directory of an editing window.
local sidebar = require("sess.ui.sidebar")
assert(sidebar.open())
assert(vim.b.sess_transient_ui)
vim.cmd.lcd(fixture.directory("sidebar"))
assert(api.session.load(b))
assert(sidebar.is_open())
assert_global_only_cwd()
assert(api.session.load(a))
assert(sidebar.is_open())
assert_scoped_cwds()
assert(sidebar.close())
