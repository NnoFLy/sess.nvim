-- Embedded Neovim fixture; launched by sidebar_ui.lua rather than standalone.
local api = vim.api
local root = vim.env.SIDEBAR_PROBE_ROOT
local sample_kind = vim.env.SIDEBAR_PROBE_KIND
local measure = dofile(vim.env.SIDEBAR_PROBE_DIR .. "/sidebar_ui_measure.lua")
local fixture_name = vim.env.SIDEBAR_PROBE_FIXTURE
local fixture = assert(measure.fixtures[fixture_name])
local sidebar_enabled = vim.env.SIDEBAR_PROBE_OPEN == "1"
vim.opt.runtimepath:prepend(vim.env.SIDEBAR_PROBE_REPO)
vim.opt.swapfile = false
vim.opt.shortmess:append("I")
vim.opt.laststatus = 0
vim.opt.fillchars:append({ vert = "║" })
vim.opt.showtabline = 0
vim.opt.ruler = false
vim.opt.showcmd = false
vim.opt.winbar = ""
vim.opt.statusline = ""
local phase, reading_probe, work_counts
local function active_phase()
    return not reading_probe and phase or nil
end
local counts_enabled = vim.env.SIDEBAR_PROBE_COUNTS == "1"
    and sample_kind ~= "seed"
    and sample_kind ~= "terminal"
local ownership_counts, restore_registration
if counts_enabled then
    ownership_counts, restore_registration = measure.count_sidebar_winclosed(active_phase)
end
local sess = require("sess.api")
local sidebar = require("sess.ui.sidebar")
if restore_registration then
    restore_registration()
end
local editor = require("sess.editor")
require("sess.ui.command").setup()
assert(require("sess").setup({
    store_path = root .. "/store",
    auto_resume = false,
    auto_save = false,
    integrations = { git = { enabled = false }, tmux = { restore_on_reboot = false } },
    tabline = { enabled = false },
    notifications = { enabled = false },
    sidebar = {
        enabled = true,
        width = 32,
        position = (sample_kind == "terminal" and vim.env.SIDEBAR_PROBE_TERMINAL_POSITION)
            or "left",
        refresh_interval = 60000,
    },
}))

local ids = { a = "probe-a", b = "probe-b" }
local function snapshot(include_footprint)
    local win = api.nvim_get_current_win()
    local panes = {}
    for _, candidate in ipairs(api.nvim_list_wins()) do
        local buf = api.nvim_win_get_buf(candidate)
        if api.nvim_buf_get_name(buf):match("Sess Sidebar$") then
            panes[#panes + 1] = {
                win = candidate,
                buf = buf,
                width = api.nvim_win_get_width(candidate),
                height = api.nvim_win_get_height(candidate),
                pos = api.nvim_win_get_position(candidate),
                tab = api.nvim_win_get_tabpage(candidate),
            }
        end
    end
    local state = {
        panes = panes,
        tabs = api.nvim_list_tabpages(),
        per_tab_sidebar = type(editor.is_sidebar_window) == "function",
        win = win,
        win_width = api.nvim_win_get_width(win),
        tab = api.nvim_get_current_tabpage(),
        buf = api.nvim_win_get_buf(win),
        cursor = api.nvim_win_get_cursor(win),
        id = (sess.state.current() or {}).id,
        line = api.nvim_get_current_line(),
    }
    if include_footprint then
        local dir = root .. "/" .. (state.id == ids.a and "a" or "b") .. "/"
        local wins = api.nvim_list_wins()
        local footprint = {
            tabs = #state.tabs,
            editing_windows = #wins - #panes,
            visible_terminals = 0,
            listed_fixture_files = 0,
        }
        for _, candidate in ipairs(wins) do
            if vim.bo[api.nvim_win_get_buf(candidate)].buftype == "terminal" then
                footprint.visible_terminals = footprint.visible_terminals + 1
            end
        end
        local bufs = api.nvim_list_bufs()
        footprint.lua_buffer_list_entries = #bufs
        for _, buf in ipairs(bufs) do
            if vim.bo[buf].buflisted and vim.startswith(api.nvim_buf_get_name(buf), dir) then
                footprint.listed_fixture_files = footprint.listed_fixture_files + 1
            end
        end
        state.footprint = footprint
    end
    return state
end

local events, start, action, result = {}, nil, nil, nil
local pending_refresh, first_scheduled_turn = 0, false
local pane_ids = {}
local function mark(name, detail)
    if start then
        local state
        if fixture_name == "small" or name == "input" or name == "input-return" then
            -- Full per-event snapshots are useful for strict correctness, but
            -- would themselves traverse dozens of windows per autocmd at scale.
            reading_probe = true
            state = snapshot()
            reading_probe = false
            for _, pane in ipairs(state.panes) do
                pane_ids[pane.win] = true
            end
        end
        events[#events + 1] =
            { ms = (vim.uv.hrtime() - start) / 1e6, name = name, detail = detail, state = state }
    end
end

local function wrap(module, key, label)
    local original = assert(module[key], "missing probe seam " .. key)
    module[key] = function(...)
        mark(label .. ":begin")
        local values = vim.F.pack_len(original(...))
        mark(label .. ":end")
        return unpack(values, 1, values.n)
    end
end
-- Foreground metadata is deliberately recorded separately from snapshot I/O.
wrap(require("sess.lifecycle.save"), "outgoing", "outgoing-save")
wrap(require("sess.lifecycle.save"), "snapshot", "disk-save")
wrap(require("sess.lifecycle.save"), "touch", "usage-metadata")
wrap(require("sess.lifecycle.commit"), "activate", "commit")
wrap(editor, "restore", "restore")
local native_snapshot_path = editor._legacy_load ~= nil and editor.load == editor._legacy_load
if editor.source_snapshot then
    wrap(editor, "source_snapshot", "source")
end
local structured, codec = pcall(require, "sess.snapshot")
if structured then
    wrap(codec, "materialize", "materialize")
end
local storage = require("sess.storage")
if counts_enabled then
    work_counts = measure.count_work(active_phase, storage, ownership_counts)
end
local replace_snapshot = storage.replace_snapshot
storage.replace_snapshot = function(...)
    if start and action == "save_failure" then
        return false, "sidebar probe forced snapshot write failure"
    end
    return replace_snapshot(...)
end
wrap(sess.active, "initial_snapshot", "sidebar-initial-snapshot")

-- Fail inside the lifecycle rollback boundary, after applying the real
-- destination, regardless of which snapshot backend loaded it.
local rollback = require("sess.lifecycle.editor_rollback")
local change = rollback.change
rollback.change = function(apply, ...)
    mark("editor-change:begin")
    if action == "rollback" then
        local original = apply
        apply = function(...)
            local ok, err = original(...)
            if ok == false then
                return false, err
            end
            assert(
                api.nvim_get_current_line():find("EDITOR_B", 1, true),
                "destination was not applied"
            )
            mark("forced-rollback")
            return false, "sidebar probe forced rollback"
        end
    end
    local values = vim.F.pack_len(change(apply, ...))
    mark("editor-change:end")
    return unpack(values, 1, values.n)
end

local snapshot_async = sess.active.snapshot_async
sess.active.snapshot_async = function(callback, options)
    if not start then
        return snapshot_async(callback, options)
    end
    pending_refresh = pending_refresh + 1
    mark("sidebar-async-snapshot:begin")
    local pending = true
    local function finish(reason)
        if pending then
            pending = false
            pending_refresh = pending_refresh - 1
            mark("sidebar-async-snapshot:" .. reason)
        end
    end
    local on_error = options and options.on_error
    options = vim.tbl_extend("force", options or {}, {
        on_error = function(err)
            finish("error")
            if on_error then
                on_error(err)
            end
        end,
    })
    local cancel = snapshot_async(function(...)
        mark("sidebar-async-render:begin")
        callback(...)
        mark("sidebar-async-render:end")
        finish("end")
    end, options)
    if type(cancel) ~= "function" then
        finish("unavailable")
        return cancel
    end
    return function(...)
        finish("cancel")
        return cancel(...)
    end
end

api.nvim_create_autocmd({ "WinNew", "WinClosed", "WinEnter", "TabEnter", "TabLeave" }, {
    callback = function(ev)
        mark(ev.event, { match = ev.match, known_sidebar = pane_ids[tonumber(ev.match)] or false })
    end,
})
api.nvim_create_autocmd("User", {
    pattern = { "SessSaved", "SessLoaded" },
    callback = function(ev)
        mark(ev.match)
    end,
})
api.nvim_create_autocmd({ "TextChanged", "BufWinEnter" }, {
    pattern = "*Sess Sidebar",
    callback = function(ev)
        mark("sidebar-" .. ev.event)
    end,
})

local function edit(label)
    local path = root .. "/" .. label .. "/editor.txt"
    vim.cmd.edit(vim.fn.fnameescape(path))
end

local function seed()
    for _, label in ipairs({ "a", "b" }) do
        local dir = root .. "/" .. label
        vim.fn.mkdir(dir, "p")
        local upper = label:upper()
        vim.fn.writefile(
            { "EDITOR_" .. upper .. " sample text", "second row" },
            dir .. "/editor.txt"
        )
        assert(sess.session.create(dir, { name = "SIDEBAR_" .. upper, id = ids[label] }))
        edit(label)
        measure.seed(fixture, dir)
        if label == "b" and vim.env.SIDEBAR_PROBE_SEED_KIND == "rapid" then
            local selected = api.nvim_get_current_tabpage()
            api.nvim_open_win(api.nvim_create_buf(true, false), false, { split = "right", win = 0 })
            vim.cmd("0tabnew")
            api.nvim_set_current_tabpage(selected)
            vim.cmd.tabnew()
            api.nvim_set_current_tabpage(selected)
            assert(api.nvim_tabpage_get_number(selected) == 2)
        end
        assert(sess.session.save())
    end
end

function _G.sidebar_probe_prepare()
    if sample_kind == "seed" then
        seed()
        return snapshot()
    end
    assert(sess.session.load(ids.a))
    if fixture.terminals then
        measure.start_terminals(fixture)
    end
    if sample_kind == "warm" or sample_kind == "rapid" or sample_kind == "sidebar_action" then
        assert(sess.session.load(ids.b))
        if fixture.terminals then
            measure.start_terminals(fixture)
        end
        assert(sess.session.load(ids.a))
        assert(require("sess.state").get_view(ids.b), "warm target has no live view")
    else
        assert(not require("sess.state").get_view(ids.b), "disk target unexpectedly warm")
    end
    if sidebar_enabled then
        assert(sidebar.open(false))
    elseif sidebar.is_open() then
        assert(sidebar.close())
    end
    return snapshot()
end

-- Exercise persistent view placement with real terminal buffers and PTYs, but
-- without a tmux server or a timing dependency on its client handshake.
function _G.sidebar_probe_terminal_fixture()
    local tmux = require("sess.terminal.tmux")
    local views = require("sess.terminal.views")
    local origin = api.nvim_get_current_tabpage()
    local records, tabs, wins = {}, {}, {}
    local redraws, closes = {}, {}
    local function watch_panel(tab)
        local panel = editor.sidebar_window(tab)
        if not panel then
            return
        end
        api.nvim_create_autocmd("WinClosed", {
            pattern = tostring(panel),
            once = true,
            callback = function()
                closes[#closes + 1] = panel
            end,
        })
    end
    watch_panel(origin)
    tmux.resolve = function(record)
        return record
    end
    tmux.attach = function()
        return { "cat" }
    end
    tmux.attached = function()
        return true
    end
    tmux.same = function(a, b)
        return a == b
    end
    tmux.check_completion = function() end
    api.nvim_create_autocmd({ "TermOpen", "BufWinEnter", "WinEnter" }, {
        callback = function(event)
            if event.event == "TermOpen" or vim.bo.buftype == "terminal" then
                redraws[#redraws + 1] = event.event
                vim.cmd.redraw()
            end
        end,
    })
    _G.sidebar_probe_terminal = function(op, i)
        if op == "create" then
            records[i] = { id = "probe-terminal-" .. i, running = true }
            assert(views.open(records[i], {
                validate = function()
                    return records[i]
                end,
            }))
            tabs[i], wins[i] = api.nvim_get_current_tabpage(), api.nvim_get_current_win()
            watch_panel(tabs[i])
        elseif op == "switch" then
            api.nvim_set_current_tabpage(tabs[i])
            assert(api.nvim_get_current_win() == wins[i])
        elseif op == "reuse" then
            local buf = api.nvim_win_get_buf(wins[i])
            api.nvim_win_close(wins[i], false)
            assert(#vim.fn.win_findbuf(buf) == 0 and api.nvim_buf_is_loaded(buf))
            assert(
                vim.wait(1000, function()
                    return not api.nvim_tabpage_is_valid(tabs[i])
                end),
                "closing the terminal stranded a sidebar-only tab"
            )
            assert(views.open(records[i]))
            assert(api.nvim_get_current_buf() == buf)
            watch_panel(api.nvim_get_current_tabpage())
        elseif op == "rollback" or op == "rollback_with_content" then
            local tab_count = #api.nvim_list_tabpages()
            local origin_win = api.nvim_get_current_win()
            local prepare = editor.prepare_sidebar
            local failed_tab, unrelated_win, unrelated_buf
            editor.prepare_sidebar = function()
                local ok, err = prepare()
                if ok and not failed_tab then
                    failed_tab = api.nvim_get_current_tabpage()
                    assert(editor.sidebar_window(failed_tab))
                    if op == "rollback_with_content" then
                        unrelated_buf = api.nvim_create_buf(true, false)
                        api.nvim_buf_set_lines(unrelated_buf, 0, -1, false, { "keep this edit" })
                        unrelated_win = api.nvim_open_win(unrelated_buf, false, {
                            win = 0,
                            split = "below",
                            noautocmd = true,
                        })
                    end
                    return false, "forced sidebar preparation failure"
                end
                return ok, err
            end
            local record = { id = "probe-rollback", running = true }
            local ok, err = views.open(record, {
                validate = function()
                    return record
                end,
            })
            editor.prepare_sidebar = prepare
            assert(not ok and err == "forced sidebar preparation failure", tostring(err))
            assert(api.nvim_get_current_win() == origin_win)
            if unrelated_win then
                assert(api.nvim_win_get_buf(unrelated_win) == unrelated_buf)
                assert(vim.bo[unrelated_buf].modified)
                assert(api.nvim_buf_get_lines(unrelated_buf, 0, -1, false)[1] == "keep this edit")
                assert(#api.nvim_tabpage_list_wins(failed_tab) == 2)
                api.nvim_win_close(unrelated_win, true)
                if api.nvim_buf_is_valid(unrelated_buf) then
                    api.nvim_buf_delete(unrelated_buf, { force = true })
                end
            end
            assert(
                vim.wait(1000, function()
                    return not api.nvim_tabpage_is_valid(failed_tab)
                end),
                "failed terminal view stranded a tab"
            )
            assert(#api.nvim_list_tabpages() == tab_count)
        elseif op == "file" then
            api.nvim_set_current_tabpage(origin)
        else
            assert(op == "inspect")
        end
        vim.cmd.redraw()
        local state = snapshot()
        state.redraws, state.closes = redraws, closes
        return state
    end
end

function _G.sidebar_probe_open_picker()
    vim.opt.runtimepath:append(vim.env.SIDEBAR_PROBE_PLENARY)
    vim.opt.runtimepath:append(vim.env.SIDEBAR_PROBE_TELESCOPE)
    require("telescope").setup({})
    require("telescope._extensions.sess.pickers").sess({
        initial_mode = "normal",
        default_text = "name=SIDEBAR_B",
        previewer = false,
        layout_strategy = "horizontal",
        layout_config = { width = 0.48, height = 0.5, anchor = "E" },
    })
    local actions = require("telescope.actions.state")
    assert(
        vim.wait(2000, function()
            local selected = actions.get_selected_entry()
            return selected and selected.value and selected.value.id == ids.b
        end),
        "Telescope did not select the target session"
    )
end

vim.keymap.set("n", "<F6>", function()
    start = vim.uv.hrtime()
    phase = "foreground"
    mark("input")
    if action == "negative" then
        assert(sidebar.close())
        vim.cmd.redraw()
        assert(sidebar.open(false))
        result = { ok = true }
    elseif action == "negative_displacement" then
        local pane = assert(snapshot().panes[1])
        api.nvim_win_set_width(pane.win, pane.width - 4)
        vim.cmd.redraw()
        api.nvim_win_set_width(pane.win, pane.width)
        result = { ok = true }
    elseif action == "rapid" then
        vim.cmd("Sess next")
        assert(sess.state.current().id == ids.b)
        vim.cmd("Sess prev")
        assert(sess.state.current().id == ids.a)
        vim.cmd("Sess next")
        assert(#api.nvim_list_tabpages() == 3 and vim.fn.tabpagenr() == 2)
        result = { ok = sess.state.current().id == ids.b }
    elseif action == "sidebar_action" then
        assert(sidebar.focus())
        assert(vim.fn.search("SIDEBAR_B", "cw") > 0)
        api.nvim_feedkeys(vim.keycode("<CR>"), "mx", false)
        result = { ok = sess.state.current().id == ids.b }
    elseif action == "picker" then
        require("telescope._extensions.sess.actions").enter(api.nvim_get_current_buf())
        result = { ok = sess.state.current().id == ids.b }
    else
        local ok, err = sess.session.load(ids.b)
        result = { ok = ok, error = err }
    end
    mark("input-return")
    phase = "post_foreground"
    vim.rpcnotify(api.nvim_list_uis()[1].chan, "sidebar_probe_action_returned")
    vim.schedule(function()
        first_scheduled_turn = true
        mark("first-scheduled-turn")
    end)
end)

function _G.sidebar_probe_action(value)
    action = value
end

function _G.sidebar_probe_stop_counting()
    phase = nil
end

function _G.sidebar_probe_read(include_footprint)
    local elapsed = start and (vim.uv.hrtime() - start) / 1e6 or nil
    reading_probe = true
    local state = snapshot(include_footprint)
    reading_probe = false
    return {
        trace = events,
        result = result,
        native_snapshot_path = native_snapshot_path,
        structured = structured,
        state = state,
        work_counts = work_counts,
        elapsed = elapsed,
        pending_refresh = pending_refresh,
        first_scheduled_turn = first_scheduled_turn,
    }
end
