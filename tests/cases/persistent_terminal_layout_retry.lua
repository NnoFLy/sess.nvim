if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

fixture.setup()
local api = vim.api
local session = require("sess.api").session
local state = require("sess.state")
local storage = require("sess.storage")
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")

local jobstart = vim.fn.jobstart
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
        assert(diagnostics[1]:find("could not start the tmux client", 1, true), diagnostics[1])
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
end, debug.traceback)

vim.fn.jobstart = jobstart
vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
