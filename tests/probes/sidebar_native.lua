-- Run with: /path/to/nvim --headless -u NONE -i NONE -n -l tests/probes/sidebar_native.lua
local api = vim.api
local left_right = { left = true, right = true }
local sides = { "left", "right", "above", "below" }

local function nested_tab()
    vim.cmd.tabnew()
    vim.cmd.vsplit()
    vim.cmd.split()
    return api.nvim_get_current_tabpage(), api.nvim_get_current_win(), vim.fn.winlayout()
end

local function run(side, columns, focused)
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! only!")
    vim.o.columns = columns
    vim.o.lines = 30
    local source, source_editor, source_layout = nested_tab()
    local target, target_editor, target_layout = nested_tab()
    api.nvim_set_current_tabpage(source)
    local buf = api.nvim_create_buf(false, true)
    local axis = left_right[side] and "width" or "height"
    assert(
        vim.o.columns == columns and vim.o.lines == 30,
        "requested screen dimensions not applied"
    )
    local size = left_right[side] and (columns < 40 and 7 or 22) or 6
    local config = { win = -1, split = side, [axis] = size }
    local pane = api.nvim_open_win(buf, focused, config)
    local events = {}
    local group = api.nvim_create_augroup("SidebarNativeProbe", { clear = true })
    api.nvim_create_autocmd(
        { "WinClosed", "WinEnter", "WinLeave", "TabEnter", "TabLeave", "TabClosed" },
        {
            group = group,
            callback = function(ev)
                events[#events + 1] = { ev.event, ev.match, api.nvim_get_current_win() }
            end,
        }
    )
    local function verify_outer(tab, editing_layout)
        local layout = vim.fn.winlayout()
        local before = side == "left" or side == "above"
        local sidebar = layout[2][before and 1 or #layout[2]]
        assert(
            api.nvim_win_is_valid(pane) and api.nvim_win_get_buf(pane) == buf,
            "identity changed"
        )
        assert(api.nvim_win_get_tabpage(pane) == tab, "wrong pane tab")
        assert(api["nvim_win_get_" .. axis](pane) == size, "dimension changed")
        assert(vim.deep_equal(sidebar, { "leaf", pane }), "pane placed inside editor layout")
        -- Neovim flattens adjacent nodes with the same orientation.
        local rest = vim.deepcopy(layout)
        table.remove(rest[2], before and 1 or #layout[2])
        rest = #rest[2] == 1 and rest[2][1] or rest
        assert(vim.deep_equal(rest, editing_layout), "editing topology changed")
    end
    api.nvim_win_set_config(pane, config)
    verify_outer(source, source_layout)
    local same_tab_focus = api.nvim_get_current_win()
    assert(same_tab_focus == (focused and pane or source_editor), "same-tab reuse changed focus")
    -- An outer split targets the current tab. Record focus when we leave a
    -- focused sidebar, then verify the destination editing focus is untouched.
    for i = 1, 20 do
        local to_target = i % 2 == 1
        local tab = to_target and target or source
        local editor = to_target and target_editor or source_editor
        if focused then
            api.nvim_set_current_win(pane)
        end
        api.nvim_set_current_tabpage(tab)
        api.nvim_set_current_win(editor)
        api.nvim_win_set_config(pane, config)
        verify_outer(tab, to_target and target_layout or source_layout)
        assert(api.nvim_get_current_win() == editor, "move stole destination focus")
    end
    for _, ev in ipairs(events) do
        assert(not (ev[1] == "WinClosed" and tonumber(ev[2]) == pane), "move closed pane")
    end
    api.nvim_set_current_win(pane)
    vim.cmd.close()
    assert(not api.nvim_win_is_valid(pane), "user close did not close pane")
    assert(
        vim.iter(events):any(function(ev)
            return ev[1] == "WinClosed" and tonumber(ev[2]) == pane
        end),
        "close event missing"
    )
    api.nvim_del_augroup_by_id(group)
    return {
        same_tab_focus = same_tab_focus,
        pane = pane,
        buffer = buf,
        dimension = size,
        move_count = 20,
    }
end

local function edge_cases(focused)
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! only!")
    local source = api.nvim_get_current_tabpage()
    local last = api.nvim_get_current_win()
    local target = nested_tab()
    local ok, err = pcall(api.nvim_win_set_config, last, { win = -1, split = "left", width = 7 })
    assert(
        not ok and api.nvim_win_get_tabpage(last) == source,
        "moving last source window must fail"
    )
    assert(api.nvim_get_current_tabpage() == target, "refusal changed destination focus")

    local pane = api.nvim_open_win(
        api.nvim_create_buf(false, true),
        focused,
        { win = -1, split = "left", width = 7 }
    )
    local events = {}
    local group = api.nvim_create_augroup("SidebarNativeExternalCloseProbe", { clear = true })
    api.nvim_create_autocmd({ "WinClosed", "TabLeave", "TabClosed", "TabEnter" }, {
        group = group,
        callback = function(ev)
            events[#events + 1] = { ev.event, ev.match }
        end,
    })
    vim.cmd.tabclose()
    assert(not api.nvim_win_is_valid(pane), "external tab close preserved sidebar unexpectedly")
    local closed, leave
    for i, ev in ipairs(events) do
        if ev[1] == "WinClosed" and tonumber(ev[2]) == pane then
            closed = i
        elseif ev[1] == "TabLeave" then
            leave = i
        end
    end
    assert(closed and leave, "external closure events not observed")
    api.nvim_del_augroup_by_id(group)
    return {
        last_window_error = tostring(err),
        close_before_tab_leave = closed < leave,
        external_close_events = events,
    }
end

print(vim.json.encode({ version = vim.version(), executable = vim.v.progpath }))
local failed = false
local function check(label, fn, ...)
    local ok, result = pcall(fn, ...)
    print(vim.json.encode({ case = label, ok = ok, result = result }))
    failed = failed or not ok
end
for _, side in ipairs(sides) do
    check(side .. "-normal", run, side, 100, false)
    check(side .. "-narrow-focused", run, side, 26, true)
end
check("last-window-and-external-close-editor-focused", edge_cases, false)
check("last-window-and-external-close-sidebar-focused", edge_cases, true)
vim.cmd(failed and "cquit 1" or "qa!")
