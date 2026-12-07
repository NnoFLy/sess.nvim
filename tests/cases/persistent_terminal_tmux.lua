if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

fixture.setup()
local storage = require("sess.storage")
local tmux = require("sess.terminal.tmux")
local socket = "/tmp/sess.nvim-"
    .. vim.uv.getuid()
    .. "/"
    .. vim.fn.sha256(assert(vim.uv.fs_realpath(storage.root()))):sub(1, 32)

local ok, err = xpcall(function()
    local cwd = fixture.directory("cwd with spaces #{pane_pid};")
    fixture.equal({}, tmux.discover("owner"))
    local created, create_err = tmux.create(
        "owner",
        cwd,
        "/bin/sh",
        [[
        printf '%s\n' "$PWD" > actual-cwd
        printf '%s\n' 'literal ; kill-server' | sed s/literal/QUOTED/
        exit 37;
    ]]
    )
    assert(created, create_err)
    local completed
    assert(
        vim.wait(1500, function()
            completed = assert(tmux.resolve(created))
            return completed.status == 37
        end),
        vim.inspect(completed)
    )
    fixture.equal({ cwd }, vim.fn.readfile(cwd .. "/actual-cwd"))
    fixture.equal({}, tmux.discover("foreign"))
    assert(assert(tmux.capture(completed)):find("QUOTED ; kill-server", 1, true))
    local stale = vim.tbl_extend("force", completed, { id = string.rep("0", 32) })
    assert(not tmux.capture(stale))
    assert(not tmux.remove(stale))
    assert(tmux.remove(completed))
    fixture.equal({}, tmux.discover("owner"))

    local api = require("sess.api")
    require("sess.ui.command").setup()
    assert(api.session.create(cwd, { id = "owner" }))
    local original_tab_count = #vim.api.nvim_list_tabpages()
    vim.cmd([[Sess term printf '%s\n' 'MANAGED READY' | cat; while :; do sleep 60; done]])
    local running = assert(tmux.discover("owner"))[1]
    assert(running and running.running)
    assert(not tmux.capture(completed))
    fixture.equal(original_tab_count + 1, #vim.api.nvim_list_tabpages())
    local live = vim.api.nvim_get_current_buf()
    fixture.equal("terminal", vim.bo[live].buftype)
    assert(vim.wait(1000, function()
        return assert(tmux.capture(running)):find("MANAGED READY", 1, true)
    end))

    local choices = { 1, 2 }
    local select = vim.ui.select
    vim.ui.select = function(items, _, callback)
        callback(items[table.remove(choices, 1)])
    end
    vim.cmd("Sess terms")
    vim.ui.select = select
    local history = vim.api.nvim_get_current_buf()
    assert(history ~= live and vim.bo[history].buftype == "terminal")
    assert(vim.wait(500, function()
        return table
            .concat(vim.api.nvim_buf_get_lines(history, 0, -1, false), "\n")
            :find("MANAGED READY", 1, true)
    end))
    local count = #vim.api.nvim_list_tabpages()
    assert(api.session.load("owner"))
    fixture.equal(count, #vim.api.nvim_list_tabpages())
    local first_client = vim.b[live].terminal_job_id
    assert(vim.fn.jobstop(first_client) == 1)
    assert(vim.fn.jobwait({ first_client }, 1000)[1] ~= -1)
    assert(api.session.load("owner"))
    fixture.equal(count, #vim.api.nvim_list_tabpages())
    assert(assert(tmux.resolve(running)).running)
    local live_win = vim.api.nvim_list_tabpages()[2]
    live = vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_get_win(live_win))
    assert(vim.b[live].terminal_job_id ~= first_client)
    assert(api.session.save())
    fixture.equal(history, vim.api.nvim_get_current_buf())
    fixture.equal(count, #vim.api.nvim_list_tabpages())
    local snapshot = assert(storage.read_session("owner"))
    assert(
        not snapshot:find("sess%-v1")
            and not snapshot:find("Sess history")
            and not snapshot:find("MANAGED READY")
    )

    -- A file and an ordinary terminal still round-trip when managed windows
    -- appear both in their own tabs and beside an ordinary buffer.
    vim.opt.sessionoptions:append({ "blank", "terminal" })
    vim.cmd.tabfirst()
    local file = cwd .. "/ordinary.txt"
    vim.fn.writefile({ "preserve this file" }, file)
    vim.cmd({ cmd = "edit", args = { file }, magic = { file = false, bar = false } })
    local file_buf = vim.api.nvim_get_current_buf()
    local file_tab = vim.api.nvim_get_current_tabpage()
    local file_win = vim.api.nvim_get_current_win()
    vim.t[file_tab].persistent_snapshot = "tab state"
    vim.w[file_win].persistent_snapshot = "window state"
    vim.wo[file_win].number = true
    local scoped = fixture.directory("window cwd")
    vim.cmd({ cmd = "lcd", args = { scoped }, magic = { file = false, bar = false } })
    local split = vim.api.nvim_open_win(live, false, { split = "right", win = 0 })
    local other_file = fixture.root .. "/nested.txt"
    vim.fn.writefile({ "nested window" }, other_file)
    local other_buf = vim.fn.bufadd(other_file)
    vim.fn.bufload(other_buf)
    local nested = vim.api.nvim_open_win(other_buf, false, { split = "below", win = split })
    local original_layout = vim.fn.winlayout()
    vim.cmd.tabnew()
    local ordinary = vim.api.nvim_get_current_buf()
    local ordinary_job = vim.fn.jobstart(
        { "/bin/sh", "-c", "printf 'ORDINARY TERMINAL'; sleep 60" },
        { term = true }
    )
    assert(ordinary_job > 0)
    assert(api.session.save())
    fixture.equal(ordinary, vim.api.nvim_get_current_buf())
    fixture.equal(-1, vim.fn.jobwait({ ordinary_job }, 0)[1])
    fixture.equal("tab state", vim.t[file_tab].persistent_snapshot)
    fixture.equal("window state", vim.w[file_win].persistent_snapshot)
    assert(vim.wo[file_win].number and vim.api.nvim_win_is_valid(nested))
    fixture.equal(original_layout, vim.api.nvim_win_call(file_win, vim.fn.winlayout))
    fixture.equal(scoped, vim.api.nvim_win_call(file_win, vim.fn.getcwd))
    local path = fixture.root .. "/missing-parent/session.vim"
    local written = require("sess.editor").write_snapshot(path)
    assert(not written)
    fixture.equal(ordinary, vim.api.nvim_get_current_buf())
    fixture.equal(original_layout, vim.api.nvim_win_call(file_win, vim.fn.winlayout))
    fixture.equal("window state", vim.w[file_win].persistent_snapshot)
    local mixed = assert(storage.read_session("owner"))
    assert(mixed:find("ordinary.txt", 1, true) and mixed:find("/bin/sh", 1, true))
    assert(not mixed:find("sess%-v1") and not mixed:find("Sess history", 1, true))
    fixture.startup([[
check(function()
    assert(require("sess").setup({
        store_path = vim.env.SESS_TEST_ROOT .. "/store", smart_auto_load = "none", auto_save = false,
    }))
    local ok, err, _, diagnostics = require("sess.api").session.load("owner")
    assert(ok, err)
    assert(#diagnostics == 0, vim.inspect(diagnostics))
    assert(#vim.api.nvim_list_tabpages() == 3)
    local found = false
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
        assert(not name:find("Sess history", 1, true))
        if name:match("ordinary%.txt$") then
            assert(vim.api.nvim_win_call(win, vim.fn.getcwd) == vim.env.SESS_TEST_ROOT .. "/window cwd")
            found = true
        end
    end
    assert(found)
end)
    ]])
    vim.api.nvim_buf_delete(ordinary, { force = true })
    local history_window = vim.fn.win_findbuf(history)[1]
    vim.api.nvim_set_current_win(history_window)

    -- A snapshot of a terminal-only editor still has a valid session envelope.
    vim.cmd.tabonly()
    assert(api.session.save())
    assert(storage.validate_snapshot("owner"))
    fixture.equal(history, vim.api.nvim_get_current_buf())

    local stopped, unload_err = api.session.unload("owner", {
        confirm = function(request)
            fixture.equal("persistent_terminals", request.kind)
            fixture.equal("unload", request.operation)
            return "cancel"
        end,
    })
    assert(not stopped and unload_err == "unload cancelled", unload_err)
    fixture.equal(history, vim.api.nvim_get_current_buf())
    assert(assert(tmux.resolve(running)).running)
    if vim.uv.os_uname().sysname == "Linux" then
        assert(api.session.unload("owner", {
            confirm = function()
                return "stop"
            end,
        }))
        assert(not vim.api.nvim_buf_is_valid(live) and not vim.api.nvim_buf_is_valid(history))
        local retained = assert(tmux.resolve(running))
        assert(not retained.running and retained.signal == 9, vim.inspect(retained))
        local deleted, delete_err = api.session.delete("owner")
        assert(not deleted and delete_err:match("confirmation required"), delete_err)
        assert(api.session.delete("owner", {
            confirm = function(request)
                fixture.equal("delete", request.operation)
                fixture.equal(running.id, request.terminals[1].id)
                return "stop"
            end,
        }))
        fixture.equal({}, tmux.discover("owner"))
    end
end, debug.traceback)

if vim.uv.fs_lstat(socket) then
    vim.system({ "tmux", "-S", socket, "kill-server" }):wait(1000)
end
assert(ok, err)
