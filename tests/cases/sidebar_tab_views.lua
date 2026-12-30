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
local sess_api = require("sess.api")
local active = sess_api.active
local refreshes, discoveries, cancellations = 0, 0, 0
local hold_refresh, late_callback
sess_api.terminal.list = function()
    discoveries = discoveries + 1
    return true, nil, {}
end
active.initial_snapshot = function()
    return snapshot
end
active.snapshot_async = function(callback)
    refreshes = refreshes + 1
    if hold_refresh then
        late_callback = callback
        return function()
            cancellations = cancellations + 1
        end
    end
    callback(snapshot)
    return function() end
end
local function configure(position)
    sidebar.configure({ width = 48, position = position, mode = "agents", cursor_follow = "none" })
end

local function geometry(tab)
    local widths = {}
    for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
        widths[win] = api.nvim_win_get_width(win)
    end
    return widths
end

-- Begin with the crowded tab first in tab order and still selected. A failed
-- open (nothing fits, or a real error after creating views) must not leave
-- panes, mappings or pending snapshot work behind.
local function fill_tab()
    for _ = 1, 8 do
        vim.cmd.vsplit()
    end
    return api.nvim_get_current_win()
end
vim.o.winminwidth = 8
for _, position in ipairs({ "left", "right" }) do
    configure(position)
    local crowded = api.nvim_get_current_tabpage()
    local extra = fill_tab()
    local before = geometry(crowded)
    local before_refreshes = refreshes
    local ok, err = sidebar.open()
    assert(not ok and err:find("no editing window", 1, true), tostring(err))
    fixture.equal(extra, api.nvim_get_current_win())
    fixture.equal(before, geometry(crowded))
    assert(not editor.sidebar_window(crowded))
    assert(not vim.wait(20, function()
        return refreshes ~= before_refreshes
    end))

    vim.cmd.tabnew()
    local eligible = api.nvim_get_current_tabpage()
    local eligible_edit = api.nvim_get_current_win()
    vim.cmd.tabnew()
    local later = api.nvim_get_current_tabpage()
    local set_option = api.nvim_set_option_value
    local first_buffer
    api.nvim_set_option_value = function(name, value, options)
        if name == "scrolloff" and options.win then
            if api.nvim_win_get_tabpage(options.win) == later then
                error("injected sidebar preparation error")
            end
            first_buffer = api.nvim_win_get_buf(options.win)
        end
        return set_option(name, value, options)
    end
    api.nvim_set_current_tabpage(crowded)
    ok, err = sidebar.open()
    api.nvim_set_option_value = set_option
    assert(not ok and err:find("injected sidebar preparation error", 1, true), tostring(err))
    fixture.equal(extra, api.nvim_get_current_win())
    fixture.equal(before, geometry(crowded))
    for _, tab in ipairs({ eligible, later }) do
        assert(not editor.sidebar_window(tab))
        fixture.equal(1, #api.nvim_tabpage_list_wins(tab))
    end
    if api.nvim_buf_is_valid(assert(first_buffer)) and position == "left" then
        fixture.equal({}, api.nvim_buf_get_keymap(first_buffer, "n"))
    end
    assert(not vim.wait(20, function()
        return refreshes ~= before_refreshes
    end))
    vim.cmd("tabclose 3")

    local before_discoveries = discoveries
    assert(sidebar.open())
    assert(sidebar.close())
    api.nvim_set_current_tabpage(eligible)
    assert(not vim.wait(20, function()
        return refreshes ~= before_refreshes or discoveries ~= before_discoveries
    end))
    api.nvim_set_current_tabpage(crowded)

    assert(sidebar.open())
    local pane = assert(editor.sidebar_window(eligible))
    fixture.equal(crowded, api.nvim_get_current_tabpage())
    fixture.equal(extra, api.nvim_get_current_win())
    fixture.equal(before, geometry(crowded))
    assert(not editor.sidebar_window(crowded))
    ok, err = sidebar.focus()
    assert(not ok and err:find("unavailable in the current tab", 1, true), tostring(err))
    fixture.equal(extra, api.nvim_get_current_win())
    fixture.equal(before_refreshes, refreshes)
    fixture.equal(before_discoveries, discoveries)
    local before_cancellations = cancellations
    hold_refresh = true
    api.nvim_set_current_tabpage(eligible)
    fixture.equal(before_refreshes + 1, refreshes)
    api.nvim_set_current_tabpage(crowded)
    fixture.equal(before_cancellations + 1, cancellations)
    late_callback(snapshot)
    fixture.equal(before_discoveries, discoveries)
    hold_refresh = false
    api.nvim_set_current_tabpage(eligible)
    fixture.equal(eligible_edit, api.nvim_get_current_win())
    fixture.equal(pane, editor.sidebar_window())
    fixture.equal(position == "left" and 0 or 32, api.nvim_win_get_position(pane)[2])
    assert(
        vim.wait(100, function()
            return discoveries > before_discoveries
        end),
        "opening from a crowded tab must discover workloads on entering a prepared pane"
    )
    fixture.equal(before_refreshes + 2, refreshes)
    fixture.equal(before_discoveries + 1, discoveries)
    api.nvim_set_current_tabpage(crowded)
    api.nvim_set_current_tabpage(eligible)
    assert(not vim.wait(20, function()
        return refreshes ~= before_refreshes + 2 or discoveries ~= before_discoveries + 1
    end))
    api.nvim_win_close(extra, false)
    api.nvim_set_current_tabpage(crowded)
    local new_pane = assert(editor.sidebar_window())
    fixture.equal(api.nvim_win_get_buf(pane), api.nvim_win_get_buf(new_pane))
    assert(sidebar.close())
    for _, win in ipairs({ pane, new_pane }) do
        assert(not api.nvim_win_is_valid(win))
    end
    local edit = api.nvim_get_current_win()
    assert(sidebar.open(false))
    fixture.equal(edit, api.nvim_get_current_win())
    assert(editor.sidebar_window(crowded))
    assert(editor.sidebar_window(eligible))
    assert(sidebar.close())
    vim.cmd.tabonly()
    vim.cmd.only()
end

vim.o.winminwidth = 10
configure("left")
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
