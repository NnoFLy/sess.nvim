if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

vim.cmd.runtime("plugin/sess.lua")
fixture.setup()
local api = vim.api
local session = require("sess.api").session
local state = require("sess.state")
local storage = require("sess.storage")
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")

local jobstart = vim.fn.jobstart
local session_identity = storage.session_identity
local ok, err = xpcall(function()
    local cwd = fixture.directory("owner")
    assert(session.create(cwd, { id = "owner" }))
    local file = cwd .. "/file.txt"
    vim.fn.writefile({ "focus" }, file)
    vim.cmd.edit(file)
    local editing = api.nvim_get_current_win()
    local pane = assert(tmux.create("owner", cwd, "/bin/sh", "exec sleep 60"))
    assert(views.open(pane))
    local terminal = api.nvim_get_current_buf()
    vim.cmd.vsplit()
    local split_cwd = fixture.directory("terminal split cwd")
    vim.cmd.lcd({ args = { split_cwd } })
    api.nvim_set_current_win(editing)
    assert(session.create(fixture.directory("other"), { id = "other" }))
    state.set_view("owner", nil) -- Force the next load through the on-disk snapshot.
    -- Wiping the hidden local client leaves pending terminal events. A
    -- reversible switch must not block waiting for them to drain.
    api.nvim_buf_delete(terminal, { force = true })
    local saved = assert(storage.read_session("owner"))
    fixture.equal(1, saved.selected)
    fixture.equal(2, #saved.tabs[2].windows)
    local terminal_ref = saved.tabs[2].windows[1].buffer
    fixture.equal(terminal_ref, saved.tabs[2].windows[2].buffer)
    fixture.equal(pane.id, saved.buffers[terminal_ref].id)

    vim.fn.jobstart = function(args, ...)
        return args[1] == "tmux" and -1 or jobstart(args, ...)
    end
    local function expect_failed_attachment()
        local loaded, load_err, _, diagnostics = session.load("owner")
        assert(loaded, load_err)
        fixture.equal(1, #diagnostics)
        assert(diagnostics[1]:find(pane.id, 1, true), diagnostics[1])
        assert(diagnostics[1]:find("could not start the tmux client", 1, true), diagnostics[1])
        assert(diagnostics[1]:find("retry with :Sess load owner", 1, true), diagnostics[1])
    end
    expect_failed_attachment()
    fixture.equal(file, api.nvim_buf_get_name(0))
    local focus = api.nvim_get_current_win()
    local tabs = api.nvim_list_tabpages()
    fixture.equal(2, #tabs)
    local selected = api.nvim_tabpage_get_win(tabs[2])
    local leaves = api.nvim_tabpage_list_wins(tabs[2])
    fixture.equal(2, #leaves)
    local placeholder = api.nvim_win_get_buf(selected)
    fixture.equal("nofile", vim.bo[placeholder].buftype)
    for _, win in ipairs(leaves) do
        fixture.equal(placeholder, api.nvim_win_get_buf(win))
    end
    assert(session.save())
    local resaved = assert(storage.read_session("owner"))
    fixture.equal(saved.selected, resaved.selected)
    fixture.equal(saved.tabs[2].selected, resaved.tabs[2].selected)
    for i, win in ipairs(resaved.tabs[2].windows) do
        fixture.equal(saved.tabs[2].windows[i].cwd, win.cwd)
        fixture.equal(pane.id, resaved.buffers[win.buffer].id)
    end

    -- An idempotent load retries the same slot instead of opening a new tab.
    expect_failed_attachment()
    fixture.equal(tabs, api.nvim_list_tabpages())
    fixture.equal(focus, api.nvim_get_current_win())
    fixture.equal(selected, api.nvim_tabpage_get_win(tabs[2]))
    for _, win in ipairs(leaves) do
        fixture.equal(placeholder, api.nvim_win_get_buf(win))
    end

    -- A missing endpoint is not evidence that a pane exited. Switch this
    -- editor to an isolated socket directory with no server, without killing the real pane.
    local socket_dir = vim.env.TMUX_TMPDIR
    vim.env.TMUX_TMPDIR = fixture.directory("no-server")
    local called, unavailable, unavailable_err, _, unavailable_diagnostics =
        pcall(session.load, "owner")
    vim.env.TMUX_TMPDIR = socket_dir
    assert(called and unavailable, unavailable_err or unavailable)
    fixture.equal(1, #unavailable_diagnostics)
    local diagnostic = unavailable_diagnostics[1]
    assert(diagnostic:find("layout status unavailable for " .. pane.id, 1, true), diagnostic)
    assert(diagnostic:find("no matching running workload was verified", 1, true), diagnostic)
    assert(diagnostic:find(":Sess diagnostics", 1, true), diagnostic)
    fixture.equal(placeholder, api.nvim_win_get_buf(selected))
    fixture.equal(pane.pid, assert(tmux.resolve(pane)).pid)

    -- Exercise the command route and its recorded inspection output as well.
    vim.cmd.Sess({ args = { "load", "owner" } })
    assert(vim.iter(require("sess.log").recent_diagnostics()):any(function(message)
        return message:find(pane.id, 1, true)
            and message:find("retry with :Sess load owner", 1, true)
    end))

    -- BufAdd can take over the scratch buffer and invalidate its target.
    -- Attachment should report both facts without force-deleting the edits.
    local taken_over
    local hook = api.nvim_create_autocmd("BufAdd", {
        once = true,
        callback = function(event)
            taken_over = event.buf
            api.nvim_buf_set_lines(event.buf, 0, -1, false, { "callback edits" })
            api.nvim_win_set_buf(selected, api.nvim_get_current_buf())
        end,
    })
    local loaded, load_err, _, diagnostics = session.load("owner")
    pcall(api.nvim_del_autocmd, hook)
    assert(loaded, load_err)
    assert(taken_over and api.nvim_buf_is_valid(taken_over))
    assert(vim.bo[taken_over].modified)
    fixture.equal({ "callback edits" }, api.nvim_buf_get_lines(taken_over, 0, -1, false))
    fixture.equal(1, #diagnostics)
    assert(
        diagnostics[1]:find("retained changed terminal attachment buffer", 1, true),
        diagnostics[1]
    )
    api.nvim_win_set_buf(selected, placeholder)

    -- Recheck the selected owner's identity after a buffer hook, before starting even a client.
    local changed, starts = false, 0
    api.nvim_create_autocmd("BufAdd", {
        once = true,
        callback = function()
            changed = true
        end,
    })
    storage.session_identity = function(id)
        local identity, identity_err = session_identity(id)
        if identity and id == "owner" and changed then
            identity.ino = identity.ino + 1
        end
        return identity, identity_err
    end
    vim.fn.jobstart = function(args, ...)
        if args[1] == "tmux" then
            starts = starts + 1
        end
        return jobstart(args, ...)
    end
    loaded, load_err, _, diagnostics = session.load("owner")
    assert(loaded, load_err)
    storage.session_identity = session_identity
    fixture.equal(1, #diagnostics)
    assert(diagnostics[1]:find("terminal owner changed", 1, true), diagnostics[1])
    fixture.equal(0, starts)
    fixture.equal(placeholder, api.nvim_win_get_buf(selected))

    assert(session.load("other"))
    vim.fn.jobstart = jobstart
    loaded, load_err, _, diagnostics = session.load("owner")
    assert(loaded, load_err)
    fixture.equal({}, diagnostics)
    fixture.equal(file, api.nvim_buf_get_name(0))
    tabs = api.nvim_list_tabpages()
    fixture.equal(2, #tabs)
    leaves = api.nvim_tabpage_list_wins(tabs[2])
    fixture.equal(2, #leaves)
    selected = api.nvim_tabpage_get_win(tabs[2])
    local attached = api.nvim_win_get_buf(selected)
    fixture.equal("terminal", vim.bo[attached].buftype)
    fixture.equal(pane.id, views.focus_identity(attached, "owner"))
    for _, win in ipairs(leaves) do
        fixture.equal(attached, api.nvim_win_get_buf(win))
    end
    fixture.equal(split_cwd, vim.fn.getcwd(selected, 2))
    assert(not api.nvim_buf_is_valid(placeholder))
    local panes = assert(tmux.discover("owner"))
    fixture.equal(1, #panes)
    fixture.equal(pane.id, panes[1].id)
    fixture.equal(pane.pid, panes[1].pid)
end, debug.traceback)

vim.fn.jobstart = jobstart
storage.session_identity = session_identity
vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
