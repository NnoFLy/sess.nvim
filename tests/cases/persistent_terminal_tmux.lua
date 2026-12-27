if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

fixture.setup()
local storage = require("sess.storage")
local tmux = require("sess.terminal.tmux")

local ok, err = xpcall(function()
    -- tmux 3.8 can pass its deleted cwd on to new panes, even with a valid client cwd.
    local server_cwd = fixture.directory("server-cwd")
    local server = vim.system({
        "tmux",
        "-L",
        "default",
        "new-session",
        "-d",
        "-s",
        "test-server",
        "/bin/sh",
        "-c",
        "exec sleep 60",
    }, { cwd = server_cwd, text = true }):wait()
    assert(server.code == 0, server.stderr)
    local env = vim.system({ "/usr/bin/env", "-C", "/", "/bin/sh", "-c", ":" }):wait()
    if env.code == 0 then
        assert(vim.uv.fs_rmdir(server_cwd))
    end

    local cwd = fixture.directory("cwd with spaces #{pane_pid};")
    local child = fixture.directory("cwd with spaces #{pane_pid};/work|%")
    local outside = fixture.directory("cwd with spaces #{pane_pid};-outside")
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
    fixture.equal(cwd, created.start_cwd)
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
    local output = assert(tmux.capture(completed))
    assert(output:find("QUOTED ; kill-server", 1, true), output)
    assert(not output:find("getcwd", 1, true), output)
    local stale = vim.tbl_extend("force", completed, { id = string.rep("0", 32) })
    assert(not tmux.capture(stale))
    assert(not tmux.remove(stale))
    assert(tmux.remove(completed))
    fixture.equal({}, tmux.discover("owner"))

    local api = require("sess.api")
    require("sess.ui.command").setup()
    assert(api.session.create(cwd, { id = "owner" }))
    local sidebar = require("sess.ui.sidebar")
    assert(sidebar.open())
    local sidebar_buf = vim.api.nvim_get_current_buf()
    local sidebar_win = vim.api.nvim_get_current_win()
    local origin_tab = vim.api.nvim_get_current_tabpage()
    -- The terminal tab must get the sidebar even without a polling tick.
    sidebar.stop()
    local original_tab_count = #vim.api.nvim_list_tabpages()
    vim.cmd(
        [[Sess term printf '%s\n' 'MANAGED READY' | cat; while IFS= read -r dir; do cd -- "$dir" || exit; done]]
    )
    local running = assert(tmux.discover("owner"))[1]
    assert(running and running.running)
    assert(not tmux.capture(completed))
    fixture.equal(original_tab_count + 1, #vim.api.nvim_list_tabpages())
    local live = vim.api.nvim_get_current_buf()
    fixture.equal("terminal", vim.bo[live].buftype)
    local tabline = require("sess.ui.tabline")
    local short_id = running.id:sub(1, 8)
    local live_tab = vim.api.nvim_get_current_tabpage()
    assert(
        vim.wait(1000, function()
            return vim.fn.bufwinid(sidebar_buf) ~= -1
        end),
        "the sidebar did not follow the new terminal tab"
    )
    assert(vim.api.nvim_win_is_valid(sidebar_win))
    fixture.equal(live, vim.api.nvim_get_current_buf())
    local live_win = vim.api.nvim_get_current_win()
    local live_sidebar = vim.fn.bufwinid(sidebar_buf)
    local live_width = vim.api.nvim_win_get_width(live_win)
    vim.api.nvim_set_current_tabpage(origin_tab)
    fixture.equal(live_width, vim.api.nvim_win_get_width(live_win))
    vim.api.nvim_set_current_tabpage(live_tab)
    fixture.equal(live_win, vim.api.nvim_get_current_win())
    fixture.equal(live_sidebar, vim.fn.bufwinid(sidebar_buf))
    fixture.equal(live_width, vim.api.nvim_win_get_width(live_win))
    local root_label = " ./"
    assert(vim.wait(1000, function()
        return assert(tmux.capture(running)):find("MANAGED READY", 1, true)
    end))
    -- The first pane query can run before the launcher changes directory.
    assert(vim.wait(1500, function()
        return tabline.tab_name(live_tab) == root_label
    end))
    vim.b[live].term_title = "Client title"
    fixture.equal(root_label, tabline.tab_name(live_tab))

    local function sidebar_has(text, plain)
        return table
            .concat(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false), "\n")
            :find(text, 1, plain ~= false)
    end
    assert(vim.wait(1000, function()
        return sidebar_has(" [^\n]+  ●", false)
    end))
    local job = vim.b[live].terminal_job_id
    local directory_observed = false
    vim.api.nvim_create_autocmd("User", {
        pattern = "SessTerminalViewDirectoryChanged",
        once = true,
        callback = function()
            directory_observed = true
            error("injected directory observer failure")
        end,
    })
    vim.fn.chansend(job, child .. "\r")
    assert(vim.wait(2000, function()
        return sidebar_has("work|%")
    end))
    assert(directory_observed)
    fixture.equal(" ./work|%%", tabline.label(live_tab))
    vim.fn.chansend(job, vim.uv.os_homedir() .. "\r")
    assert(vim.wait(2000, function()
        return sidebar_has(" [^\n]+  ●  ~", false)
    end))
    fixture.equal(" ~", tabline.tab_name(live_tab))
    vim.fn.chansend(job, outside .. "\r")
    assert(vim.wait(2000, function()
        return tabline.tab_name(live_tab) == " " .. outside
    end))
    assert(sidebar.close())

    assert(require("sess.terminal.operations").act("history", running))
    local history = vim.api.nvim_get_current_buf()
    assert(history ~= live and vim.bo[history].buftype == "terminal")
    fixture.equal(" " .. short_id .. " · ./", tabline.tab_name())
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
    live = vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_get_win(live_tab))
    fixture.equal(" " .. outside, tabline.tab_name(live_tab))
    local reconnected_job = vim.b[live].terminal_job_id
    assert(reconnected_job ~= first_client)
    vim.fn.chansend(reconnected_job, cwd .. "\r")
    assert(vim.wait(2000, function()
        return tabline.tab_name(live_tab) == root_label
    end))
    assert(api.session.save())
    fixture.equal(history, vim.api.nvim_get_current_buf())
    fixture.equal(count, #vim.api.nvim_list_tabpages())
    local snapshot = assert(storage.read_session("owner"))
    assert(
        not snapshot:find("sess%-v2")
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
    assert(not mixed:find("sess%-v2") and not mixed:find("Sess history", 1, true))
    fixture.startup([[
check(function()
    assert(require("sess").setup({
        store_path = vim.env.SESS_TEST_ROOT .. "/store", auto_resume = false, auto_save = false,
    }))
    local ok, err, _, diagnostics = require("sess.api").session.load("owner")
    assert(ok, err)
    assert(#diagnostics == 0, vim.inspect(diagnostics))
    assert(#vim.api.nvim_list_tabpages() == 3)
    assert(vim.bo.buftype == "terminal")
    assert(not require("sess.terminal.views").is_managed(vim.api.nvim_get_current_buf()))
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
    for _, win in ipairs(vim.fn.win_findbuf(live)) do
        if vim.api.nvim_win_get_tabpage(win) ~= file_tab then
            vim.api.nvim_set_current_win(win)
            break
        end
    end
    fixture.equal(live, vim.api.nvim_get_current_buf())
    vim.cmd.tabmove(1)
    assert(api.session.save())
    fixture.equal(live, vim.api.nvim_get_current_buf())
    fixture.equal(2, vim.fn.tabpagenr())
    fixture.startup(([[
check(function()
    assert(require("sess").setup({
        store_path = vim.env.SESS_TEST_ROOT .. "/store", auto_resume = false, auto_save = false,
    }))
    local ok, err, _, diagnostics = require("sess.api").session.load("owner")
    assert(ok, err)
    assert(#diagnostics == 0, vim.inspect(diagnostics))
    local views = require("sess.terminal.views")
    assert(views.focus_identity(vim.api.nvim_get_current_buf(), "owner") == %q)
    assert(vim.bo.buftype == "terminal")
    assert(vim.fn.tabpagenr() == 2, vim.inspect(vim.api.nvim_list_tabpages()))
    assert(#vim.api.nvim_list_tabpages() == 3)
end)
    ]]):format(running.agent_terminal or running.id))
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

vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
