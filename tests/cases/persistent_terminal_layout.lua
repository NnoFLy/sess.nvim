if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

fixture.setup()
local api = vim.api
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")

local ok, err = xpcall(function()
    local cwd = fixture.directory("pane cwd")
    local logical_id = assert(tmux.allocate_id())
    local record = assert(tmux.create("owner", cwd, "/bin/sh", "exec sleep 60", nil, {
        physical = assert(tmux.allocate_id()),
        logical = logical_id,
        root = fixture.root,
        report = vim.fn.exepath("true"),
    }))
    assert(record.id ~= logical_id)
    local foreign = assert(tmux.create("foreign", cwd, "/bin/sh", "exec sleep 60"))
    local fallback = assert(tmux.create("owner", cwd, "/bin/sh", "exec sleep 60"))
    local placeholder = api.nvim_create_buf(false, true)
    local missing = api.nvim_create_buf(false, true)

    local origin = api.nvim_get_current_win()
    local cwd_origin = fixture.directory("origin cwd")
    vim.cmd.lcd({ args = { cwd_origin } })
    vim.cmd.tabnew()
    local leaf = api.nvim_get_current_win()
    api.nvim_win_set_buf(leaf, placeholder)
    local cwd_leaf = fixture.directory("leaf cwd")
    vim.cmd.lcd({ args = { cwd_leaf } })
    vim.cmd.vsplit()
    local repeated = api.nvim_get_current_win()
    fixture.equal(placeholder, api.nvim_get_current_buf())
    local cwd_repeated = fixture.directory("repeated cwd")
    vim.cmd.lcd({ args = { cwd_repeated } })
    vim.cmd.split()
    local absent = api.nvim_get_current_win()
    api.nvim_win_set_buf(absent, missing)
    api.nvim_set_current_win(leaf)
    local layout = vim.fn.winlayout()
    local tabs = api.nvim_list_tabpages()
    api.nvim_set_current_win(origin)

    local diagnostics = {}
    views.remember_layout_target(placeholder, "owner", logical_id)
    views.remember_layout_target(missing, "owner", foreign.id)
    views.reconcile("owner", diagnostics)
    local missing_status = "persistent terminal layout status unavailable for "
        .. foreign.id
        .. ": no matching running workload was verified; retry with :Sess load owner (see :Sess diagnostics)"
    fixture.equal({ missing_status }, diagnostics)
    fixture.equal(origin, api.nvim_get_current_win())
    fixture.equal(cwd_origin, vim.fn.getcwd())
    local final_tabs = api.nvim_list_tabpages()
    fixture.equal(#tabs + 1, #final_tabs)
    local fallback_tab = vim.iter(final_tabs):find(function(tab)
        return not vim.list_contains(tabs, tab)
    end)
    local fallback_win = api.nvim_tabpage_get_win(fallback_tab)
    fixture.equal(fallback.id, views.focus_identity(api.nvim_win_get_buf(fallback_win), "owner"))
    fixture.equal(
        tabs,
        vim.tbl_filter(function(tab)
            return tab ~= fallback_tab
        end, final_tabs)
    )
    fixture.equal(leaf, api.nvim_tabpage_get_win(tabs[2]))
    fixture.equal(layout, vim.fn.winlayout(api.nvim_tabpage_get_number(tabs[2])))
    fixture.equal(missing, api.nvim_win_get_buf(absent))
    fixture.equal({ "" }, api.nvim_buf_get_lines(missing, 0, -1, false))
    assert(not api.nvim_buf_is_valid(placeholder))

    local buf = api.nvim_win_get_buf(leaf)
    fixture.equal("terminal", vim.bo[buf].buftype)
    fixture.equal(logical_id, views.focus_identity(buf, "owner"))
    fixture.equal(buf, api.nvim_win_get_buf(repeated))
    api.nvim_set_current_win(leaf)
    fixture.equal(cwd_leaf, vim.fn.getcwd())
    api.nvim_set_current_win(repeated)
    fixture.equal(cwd_repeated, vim.fn.getcwd())

    local hidden = api.nvim_create_buf(false, true)
    api.nvim_win_set_buf(leaf, hidden)
    api.nvim_win_set_buf(repeated, hidden)
    local previous_job = vim.b[buf].terminal_job_id
    diagnostics = {}
    views.remember_layout_target(hidden, "owner", logical_id)
    views.reconcile("owner", diagnostics)
    fixture.equal({ missing_status }, diagnostics)
    fixture.equal(final_tabs, api.nvim_list_tabpages())
    fixture.equal(repeated, api.nvim_get_current_win())
    fixture.equal(cwd_repeated, vim.fn.getcwd())
    fixture.equal(buf, api.nvim_win_get_buf(leaf))
    fixture.equal(buf, api.nvim_win_get_buf(repeated))
    fixture.equal(previous_job, vim.b[buf].terminal_job_id)

    local unattached = assert(tmux.create("owner", cwd, "/bin/sh", "exec sleep 60"))
    local retry = api.nvim_create_buf(false, true)
    views.remember_layout_target(retry, "owner", unattached.id)
    api.nvim_win_set_buf(absent, retry)
    api.nvim_set_current_win(origin)
    local jobstart = vim.fn.jobstart
    local before_attach = api.nvim_list_bufs()
    vim.fn.jobstart = function(args, ...)
        return args[1] == "tmux" and -1 or jobstart(args, ...)
    end
    diagnostics = {}
    local called, reconcile_err = pcall(views.reconcile, "owner", diagnostics)
    vim.fn.jobstart = jobstart
    assert(called, reconcile_err)
    fixture.equal(1, #diagnostics)
    assert(diagnostics[1]:find("could not start the tmux client", 1, true), diagnostics[1])
    fixture.equal(before_attach, api.nvim_list_bufs())
    fixture.equal(final_tabs, api.nvim_list_tabpages())
    fixture.equal(origin, api.nvim_get_current_win())
    fixture.equal(repeated, api.nvim_tabpage_get_win(tabs[2]))
    fixture.equal(retry, api.nvim_win_get_buf(absent))
    assert(assert(tmux.resolve(unattached)).running)
    fixture.equal(unattached.id, views.snapshot_identity(retry, "owner"))
    fixture.equal(nil, views.snapshot_identity(retry, "foreign"))

    -- Even an edited-and-cleared slot is no longer an attachment target.
    api.nvim_buf_set_lines(retry, 0, -1, false, { "user content" })
    api.nvim_buf_set_lines(retry, 0, -1, false, { "" })
    vim.bo[retry].modified = false
    fixture.equal(nil, views.snapshot_identity(retry, "owner"))
    diagnostics = {}
    views.reconcile("owner", diagnostics)
    fixture.equal(1, #diagnostics)
    assert(diagnostics[1]:find("placeholder is no longer available", 1, true), diagnostics[1])
    fixture.equal(retry, api.nvim_win_get_buf(absent))
    fixture.equal(final_tabs, api.nvim_list_tabpages())
    fixture.equal(origin, api.nvim_get_current_win())

    -- BufAdd can take over the newly allocated attachment buffer as well as
    -- invalidate the layout slot before display installs the new buffer.
    views.remember_layout_target(retry, "owner", unattached.id)
    local taken_over
    api.nvim_create_autocmd("BufAdd", {
        once = true,
        callback = function(event)
            taken_over = event.buf
            api.nvim_buf_set_lines(taken_over, 0, -1, false, { "keep this edit" })
            api.nvim_buf_set_lines(retry, 0, -1, false, { "don't replace this slot" })
        end,
    })
    diagnostics = {}
    views.reconcile("owner", diagnostics)
    fixture.equal(1, #diagnostics)
    assert(diagnostics[1]:find("the previous terminal view changed", 1, true), diagnostics[1])
    assert(taken_over and api.nvim_buf_is_valid(taken_over))
    assert(
        diagnostics[1]:find("retained changed terminal attachment buffer", 1, true),
        diagnostics[1]
    )
    fixture.equal({ "keep this edit" }, api.nvim_buf_get_lines(taken_over, 0, -1, false))
    assert(vim.bo[taken_over].modified)
    assert(not views.is_managed(taken_over))
    fixture.equal(retry, api.nvim_win_get_buf(absent))
    fixture.equal({ "don't replace this slot" }, api.nvim_buf_get_lines(retry, 0, -1, false))
    fixture.equal(origin, api.nvim_get_current_win())
end, debug.traceback)

vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
