if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

fixture.setup()
local api = require("sess.api")
local storage = require("sess.storage")
local tmux = require("sess.terminal.tmux")
local operations = require("sess.terminal.operations")
local start, system, executable = vim.fn.jobstart, vim.system, vim.fn.executable

local function fail_tmux_when(predicate)
    vim.system = function(args, ...)
        if args[1] == "tmux" and vim.iter(args):any(predicate) then
            return {
                wait = function()
                    return { code = 1, stderr = "injected tmux failure", stdout = "" }
                end,
            }
        end
        return system(args, ...)
    end
end

local ok, err = xpcall(function()
    local cwd = fixture.directory("cwd")
    assert(api.session.create(cwd, { id = "owner" }))
    vim.fn.executable = function(name)
        return name == "tmux" and 0 or executable(name)
    end
    local created, create_err = operations.create("echo should-not-run")
    assert(not created and create_err:match("tmux is required"), create_err)
    local listed, list_err = operations.list()
    assert(not listed and list_err:match("tmux is required"), list_err)
    assert(api.session.load("owner"))
    vim.fn.executable = executable

    fail_tmux_when(function(arg)
        return arg == "new-session"
    end)
    created, create_err = operations.create("exit 23")
    assert(not created and create_err:match("injected tmux failure"), create_err)
    fixture.equal({}, tmux.discover("owner"))
    vim.system = system

    vim.system = function(args, ...)
        if args[1] == "tmux" and vim.list_contains(args, "new-session") then
            args = vim.deepcopy(args)
            for index, value in ipairs(args) do
                if value == "history-limit" then
                    args[index] = "invalid-sess-option"
                    break
                end
            end
        end
        return system(args, ...)
    end
    created, create_err = operations.create("echo should-not-run > partial-workload")
    vim.system = system
    assert(not created and create_err:match("invalid%-sess%-option"), create_err)
    local records, _, diagnostics = tmux.discover("owner")
    fixture.equal({}, records)
    fixture.equal(1, #diagnostics)
    assert(vim.fn.filereadable(cwd .. "/partial-workload") == 0)
    fixture.equal(0, system({ "tmux", "-L", "default", "kill-server" }):wait(1000).code)
    -- kill-server can acknowledge the command before the server stops accepting
    -- connections. Do not send new-session to the server that is shutting down.
    assert(
        vim.wait(1000, function()
            local result =
                system({ "tmux", "-L", "default", "display-message", "-p", "#{pid}" }):wait(100)
            local message = result.stderr or ""
            return result.code ~= 0
                and (
                    message:find("no server running", 1, true)
                    or message:find("error connecting", 1, true)
                )
        end, 10),
        "tmux test server still accepts connections after kill-server"
    )

    vim.fn.jobstart = function(args, ...)
        return args[1] == "tmux" and -1 or start(args, ...)
    end
    local original = vim.api.nvim_get_current_buf()
    local record
    created, create_err, record =
        operations.create("while [ ! -f exit-trigger ]; do sleep 0.02; done; exit 23")
    assert(not created and record and create_err:match("reopen it"), create_err)
    fixture.equal(original, vim.api.nvim_get_current_buf())
    fixture.equal(1, #vim.api.nvim_list_tabpages())
    vim.fn.writefile({}, cwd .. "/exit-trigger")
    assert(vim.wait(1000, function()
        return assert(tmux.resolve(record)).status == 23
    end))
    vim.fn.jobstart = start
    assert(api.session.load("owner"))
    fixture.equal(1, #vim.api.nvim_list_tabpages())
    fixture.equal(record.id, assert(operations.list())[1].id)

    fail_tmux_when(function(arg)
        return arg:find("capture-pane", 1, true) ~= nil
    end)
    local captured, capture_err = operations.act("history", record)
    assert(not captured and capture_err:match("injected tmux failure"), capture_err)
    fixture.equal(1, #vim.api.nvim_list_tabpages())
    vim.system = system

    fail_tmux_when(function(arg)
        return arg == "list-panes"
    end)
    local deleted, delete_err = api.session.delete("owner")
    assert(
        not deleted and delete_err:match("cannot establish persistent terminal ownership"),
        delete_err
    )
    local loaded, load_err, _, warnings = api.session.load("owner")
    assert(loaded and warnings[1]:match("discovery failed"), load_err)
    vim.system = system

    local count
    deleted, delete_err, count = api.session.delete_all()
    assert(
        not deleted and delete_err:match("persistent terminal confirmation required"),
        delete_err
    )
    fixture.equal(0, count)
    deleted, delete_err, count = api.session.delete_all({
        confirm = function(request)
            fixture.equal("delete", request.operation)
            fixture.equal(record.id, request.terminals[1].id)
            return "cancel"
        end,
    })
    assert(not deleted and delete_err == "delete cancelled", delete_err)
    fixture.equal(0, count)
    assert(api.session.get("owner") and tmux.resolve(record))

    local added
    deleted, delete_err = api.session.delete("owner", {
        confirm = function()
            fixture.startup([[
check(function()
    assert(require("sess").setup({
        store_path = vim.env.SESS_TEST_ROOT .. "/store", auto_resume = false, auto_save = false,
    }))
    assert(require("sess.api").session.load("owner"))
    assert(require("sess.terminal.operations").create("exit 24"))
end)
        ]])
            for _, terminal in ipairs(assert(tmux.discover("owner"))) do
                if terminal.id ~= record.id then
                    added = terminal
                end
            end
            assert(added)
            return "stop"
        end,
    })
    assert(not deleted and delete_err:match("persistent terminals changed"), delete_err)
    assert(tmux.resolve(record) and tmux.resolve(added))
    assert(vim.wait(1000, function()
        return assert(tmux.resolve(added)).status == 24
    end))

    local trash = storage.root() .. "/trash"
    assert(vim.uv.fs_rename(trash, trash .. "-saved"))
    assert(vim.uv.fs_symlink(fixture.directory("foreign-trash"), trash))
    deleted, delete_err = api.session.delete("owner", {
        confirm = function()
            return "stop"
        end,
    })
    assert(not deleted and delete_err:match("trash directory"), delete_err)
    assert(tmux.resolve(record) and tmux.resolve(added))
    assert(vim.uv.fs_unlink(trash))
    assert(vim.uv.fs_rename(trash .. "-saved", trash))

    local removals = 0
    fail_tmux_when(function(arg)
        if arg:find("^kill%-session") then
            removals = removals + 1
            return removals == 2
        end
        return false
    end)
    deleted, delete_err = api.session.delete("owner", {
        confirm = function()
            return "stop"
        end,
    })
    assert(
        not deleted
            and delete_err:match("removed terminal")
            and delete_err:match("injected tmux failure"),
        delete_err
    )
    assert(api.state.current().id == "owner")
    fixture.equal(1, #assert(tmux.discover("owner")))
    vim.system = system
    assert(api.session.delete("owner", {
        confirm = function(request)
            fixture.equal(1, #request.terminals)
            return "stop"
        end,
    }))
    fixture.equal({}, tmux.discover("owner"))

    local ending = assert(tmux.create("ending", cwd, "/bin/sh", "exec sleep 60"))
    local tabs_before = #vim.api.nvim_list_tabpages()
    local ended = false
    vim.fn.jobstart = function(args, ...)
        if args[1] == "tmux" and not ended then
            ended = true
            assert(vim.uv.kill(ending.pid, vim.uv.constants.SIGKILL))
            assert(vim.wait(1000, function()
                return not assert(tmux.resolve(ending)).running
            end))
        end
        return start(args, ...)
    end
    assert(require("sess.terminal.views").open(ending, { focus = true }))
    vim.fn.jobstart = start
    assert(ended)
    assert(vim.wait(3000, function()
        return #vim.api.nvim_list_tabpages() == tabs_before
    end))
    assert(tmux.remove(ending))

    local original_pane = assert(tmux.create("foreign", cwd, "/bin/sh", "exec sleep 60"))
    vim.system = function(args, ...)
        if args[1] == "tmux" and vim.list_contains(args, "if-shell") then
            local replacement = system({
                "tmux",
                "-L",
                "default",
                "respawn-pane",
                "-k",
                "-t",
                original_pane.pane,
                "printf REPLACEMENT; exec sleep 60",
            }):wait(1000)
            assert(replacement.code == 0, replacement.stderr)
        end
        return system(args, ...)
    end
    local replacement, replacement_err = tmux.capture(original_pane)
    vim.system = system
    assert(not replacement and replacement_err:match("terminal changed"), replacement_err)

    local split = system({
        "tmux",
        "-L",
        "default",
        "split-window",
        "-d",
        "-t",
        original_pane.pane,
        "exec sleep 60",
    }):wait(1000)
    assert(split.code == 0, split.stderr)
    local _, _, foreign_warnings = tmux.discover("foreign")
    local _, _, owner_warnings = tmux.discover("owner")
    assert(#foreign_warnings > 0)
    fixture.equal({}, owner_warnings)

    assert(api.session.create(cwd, { id = "owner" }))
    local old_terminal = assert(tmux.create("owner", cwd, "/bin/sh", "exit 25"))
    deleted, delete_err = api.session.delete("owner", {
        confirm = function()
            assert(storage.delete("owner"))
            assert(require("sess.session").create({ cwd = cwd, id = "owner" }))
            return "stop"
        end,
    })
    assert(not deleted and delete_err:match("session changed"), delete_err)
    assert(tmux.resolve(old_terminal))
end, debug.traceback)

vim.fn.jobstart, vim.system, vim.fn.executable = start, system, executable
system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
