fixture.setup()
local api = vim.api
local editor = require("sess.editor")
local sessions = require("sess.api").session
local state = require("sess.state")
local sidebar = require("sess.ui.sidebar")

vim.o.columns = 120
vim.o.winminwidth = 8
assert(sessions.create(fixture.directory("target"), { id = "target" }))
for _ = 1, 5 do
    vim.cmd.vsplit()
end
assert(sessions.create(fixture.directory("source"), { id = "source" }))
vim.cmd.split()
assert(sidebar.open(false))
vim.o.columns = 50
local panel = assert(editor.sidebar_window())
local window = api.nvim_get_current_win()
local windows = api.nvim_tabpage_list_wins(0)
local closed = 0
api.nvim_create_autocmd("WinClosed", {
    callback = function()
        closed = closed + 1
    end,
})

local function rejects_without_teardown()
    local ok, err = sessions.load("target")
    assert(not ok and err:find("does not fit", 1, true), tostring(err))
    fixture.equal(0, closed)
    fixture.equal(window, api.nvim_get_current_win())
    fixture.equal(windows, api.nvim_tabpage_list_wins(0))
    fixture.equal(panel, editor.sidebar_window())
end

assert(state.get_view("target"))
rejects_without_teardown()
state.set_view("target", nil)
rejects_without_teardown()

vim.o.columns = 120
assert(sessions.load("target"))
fixture.equal(panel, editor.sidebar_window())
fixture.equal(7, #api.nvim_tabpage_list_wins(0))

-- Each incoming tab gets what fits, not the outgoing host's full width.
-- Exercise both source indices on warm and cold switches: the selected tab
-- reuses the wide host, while the other tab starts with no native sidebar.
assert(sidebar.close())
sidebar.configure({ width = 48 })
vim.o.columns = 80
vim.o.winminwidth = 10
vim.o.winwidth = 20
for _, selected_is_narrow in ipairs({ true, false }) do
    sidebar.configure({ position = selected_is_narrow and "left" or "right" })
    local target_id = selected_is_narrow and "narrow-host" or "narrow-new-tab"
    assert(sessions.create(fixture.directory(target_id), { id = target_id }))
    for _ = 1, 4 do
        vim.cmd.vsplit()
    end
    vim.cmd.tabnew()
    if selected_is_narrow then
        vim.cmd.tabfirst()
    end
    local source_id = target_id .. "-source"
    assert(sessions.create(fixture.directory(source_id), { id = source_id }))
    assert(sidebar.open(false))
    local host = api.nvim_get_current_tabpage()
    local host_pane = assert(editor.sidebar_window(host))
    for _, cold in ipairs({ false, true }) do
        fixture.equal(48, api.nvim_win_get_width(host_pane))
        assert(state.get_view(target_id))
        if cold then
            state.set_view(target_id, nil)
        end
        assert(sessions.load(target_id))
        fixture.equal(host, api.nvim_get_current_tabpage())
        fixture.equal(host_pane, editor.sidebar_window(host))
        fixture.equal(2, #api.nvim_list_tabpages())
        for _, tab in ipairs(api.nvim_list_tabpages()) do
            local narrow = (tab == host) == selected_is_narrow
            local windows = api.nvim_tabpage_list_wins(tab)
            local pane = assert(editor.sidebar_window(tab))
            fixture.equal(narrow and 6 or 2, #windows)
            fixture.equal(narrow and 25 or 48, api.nvim_win_get_width(pane))
            fixture.equal(false, vim.wo[api.nvim_tabpage_get_win(tab)].winfixwidth)
        end
        assert(sessions.load(source_id))
        fixture.equal(host_pane, editor.sidebar_window(host))
        fixture.equal(48, api.nvim_win_get_width(host_pane))
    end
    assert(sidebar.close())
end

sidebar.configure({ position = "left" })

-- A stacked layout needs its separator, statusline, tabline and one winbar
-- per editing window, even though the sidebar takes only horizontal space.
vim.o.lines = 13
vim.o.cmdheight = 1
vim.o.showtabline = 2
vim.o.laststatus = 1
vim.o.winheight = 4
vim.o.winminheight = 4
vim.go.winbar = "test"
local stacked = { { layout = { "col", { { "leaf", 1 }, { "leaf", 2 } } } } }
assert(sidebar.open(false))
local fits, err = editor.check_layout(stacked)
assert(not fits and err:find("needs 10x11, has 80x10", 1, true), tostring(err))
vim.o.lines = 14
local widths
fits, err, widths = editor.check_layout(stacked)
assert(fits, err)
fixture.equal(48, widths[1])
assert(sidebar.close())
vim.go.winbar = ""
vim.o.lines = 24
vim.o.winminheight = 1
vim.o.winheight = 1
vim.o.laststatus = 2
vim.o.showtabline = 1

-- Keep an existing mixed layout around for the no-pane transition coverage.
sidebar.configure({ width = 48 })
vim.o.columns = 80
vim.o.winminwidth = 10
assert(sessions.create(fixture.directory("mixed"), { id = "mixed" }))
for _ = 1, 4 do
    vim.cmd.vsplit()
end
vim.cmd.tabnew()
vim.cmd.tabfirst()
assert(sessions.create(fixture.directory("roomy"), { id = "roomy" }))
assert(sidebar.open(false))
local wide = assert(editor.sidebar_window())
fixture.equal(48, api.nvim_win_get_width(wide))
state.set_view("mixed", nil)
assert(sessions.load("mixed"))
fixture.equal(wide, editor.sidebar_window())
assert(api.nvim_win_get_width(wide) <= 25, "panel did not shrink for the five-split tab")
fixture.equal(6, #api.nvim_tabpage_list_wins(0))
local other = api.nvim_list_tabpages()[2]
fixture.equal(48, api.nvim_win_get_width(assert(editor.sidebar_window(other))))

-- A logically open sidebar still prepares the incoming host when we leave
-- a crowded tab with no physical view there.
assert(sidebar.close())
vim.o.winminwidth = 8
vim.cmd.tabnew()
for _ = 1, 8 do
    vim.cmd.vsplit()
end
local crowded = api.nvim_get_current_tabpage()
assert(sidebar.open(false))
fixture.equal(nil, editor.sidebar_window(crowded))
local prepared
api.nvim_create_autocmd("DirChanged", {
    pattern = "global",
    callback = function()
        if vim.v.event.cwd == fixture.root .. "/roomy" then
            prepared = editor.sidebar_window(crowded)
            return true
        end
    end,
})
assert(sessions.load("roomy"))
fixture.equal(crowded, api.nvim_get_current_tabpage())
fixture.equal(assert(prepared), editor.sidebar_window())
fixture.equal(48, api.nvim_win_get_width(prepared))

-- If the incoming editing layout fits only without a sidebar, restore it
-- without closing the logical sidebar or preventing a later roomier load.
assert(sessions.load("mixed"))
assert(not editor.sidebar_window(), "no room for a sidebar in the saved nine-split tab")
assert(sessions.load("roomy"))
assert(editor.sidebar_window())
