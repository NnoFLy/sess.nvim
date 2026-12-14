if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

local function tmux(server, ...)
    local result = vim.system({ "tmux", "-L", server, ... }, { text = true }):wait(1000)
    assert(result.code == 0, result.stderr)
    return vim.trim(result.stdout)
end

local ok, err = xpcall(function()
    local opts = require("sess.api.opts")
    local accepted, config_err = opts.setup({ integrations = { tmux = { server = "old" } } })
    assert(not accepted and config_err == "unknown tmux integration option: server", config_err)
    for _, invalid in ipairs({ false, "", ".", "..", "../other", "x/y", "x\0y" }) do
        local configured, setup_err =
            opts.setup({ integrations = { tmux = { server_name = invalid } } })
        assert(not configured and setup_err:match("integrations%.tmux%.server_name"), setup_err)
    end
    for _, invalid in ipairs({ false, "2000", -1, 0.5, 100001, math.huge, 0 / 0 }) do
        local configured, setup_err =
            opts.setup({ integrations = { tmux = { history_limit = invalid } } })
        assert(not configured and setup_err:match("integrations%.tmux%.history_limit"), setup_err)
    end
    fixture.setup()
    local backend = require("sess.terminal.tmux")

    tmux("named", "new-session", "-ds", "other", "/bin/sleep", "60")
    local named_socket = tmux("named", "display-message", "-p", "#{socket_path}")
    vim.env.TMUX = named_socket .. ",0,0"
    local empty, discovery_err, warnings = backend.discover("owner", true)
    assert(empty, discovery_err)
    fixture.equal({}, empty)
    fixture.equal({}, warnings)

    tmux("default", "new-session", "-ds", "ordinary", "/bin/sleep", "60")
    tmux("default", "set-option", "-g", "status", "on")
    tmux("default", "set-option", "-g", "history-limit", "1")
    local terminal = assert(backend.create("owner", fixture.root, "/bin/sh", "exit 37"))
    assert(vim.wait(1000, function()
        return assert(backend.resolve(terminal)).status == 37
    end))
    local records, _, diagnostics = backend.discover("owner", true)
    fixture.equal(terminal.id, records[1].id)
    fixture.equal({}, diagnostics)
    fixture.equal("on", tmux("default", "show-option", "-gv", "status"))
    fixture.equal("1", tmux("default", "show-option", "-gv", "history-limit"))
    fixture.equal(
        "2000",
        tmux("default", "display-message", "-p", "-t", terminal.pane, "#{history_limit}")
    )
    fixture.equal("other", tmux("named", "list-sessions", "-F", "#{session_name}"))

    fixture.startup([[
check(function()
    local backend = require("sess.terminal.tmux")
    assert(require("sess").setup({
        integrations = { tmux = { server_name = "named", history_limit = 0 } },
        store_path = vim.env.SESS_TEST_ROOT .. "/store",
        smart_auto_load = "none",
    }))
    local records, err, warnings = backend.discover("owner", true)
    assert(records, err)
    assert(#records == 0 and #warnings == 0)
    local terminal = assert(backend.create(
        "owner", vim.fn.getcwd(), "/bin/sh",
        "printf named; while [ ! -f named-finish ]; do sleep 0.02; done; exit 42"
    ))
    assert(vim.wait(1000, function()
        return assert(backend.capture(terminal)):find("named", 1, true)
    end))
    local result = vim.system({
        "tmux", "-L", "named", "display-message", "-p", "-t", terminal.pane, "#{history_limit}",
    }, { text = true }):wait(1000)
    assert(result.code == 0 and vim.trim(result.stdout) == "0", result.stderr)
    assert(vim.fn.writefile({}, "named-finish") == 0)
    assert(vim.wait(1000, function()
        return assert(backend.resolve(terminal)).status == 42
    end))

    -- Replay a tmux 3.8a snapshot seen between reaping the child and marking
    -- its pane dead. Only a matching transition is eligible for another read.
    local system = vim.system
    for _, mismatch in ipairs({ false, true }) do
        local queries = 0
        vim.system = function(args, ...)
            local process = system(args, ...)
            if args[1] == "tmux" and args[6] == "display-message" and args[9] == terminal.pane then
                queries = queries + 1
                if queries == 1 then
                    return { wait = function(_, ...)
                        local answer = process:wait(...)
                        local line, rest = answer.stdout:match("^([^\n]+)(\n.*)$")
                        local fields = vim.split(line, "|", { plain = true })
                        fields[8], fields[9], fields[10], fields[11], fields[12] = "", "0", "", "", ""
                        if mismatch then
                            fields[4] = "@999999"
                        end
                        answer.stdout = table.concat(fields, "|") .. rest
                        return answer
                    end }
                end
            end
            return process
        end
        local record, err = backend.resolve(terminal)
        vim.system = system
        if mismatch then
            assert(not record and err:find("missing or changed", 1, true) and queries == 1, err)
        else
            assert(record and record.status == 42 and queries == 2, err)
        end
    end
end)
    ]])
    assert(tmux("named", "list-sessions", "-F", "#{session_name}"):match("sess%-v2%-"))
    local original_lstat = vim.uv.fs_lstat
    vim.uv.fs_lstat = function(path, ...)
        if path == "/tmp/sess.nvim-" .. vim.uv.getuid() then
            return nil, "inaccessible private socket directory", "EACCES"
        end
        return original_lstat(path, ...)
    end
    local selected, selected_err = backend.discover("owner", true)
    vim.uv.fs_lstat = original_lstat
    assert(selected, selected_err)
    fixture.equal(1, #selected)
    fixture.equal(terminal.id, selected[1].id)

    fixture.startup([[
check(function()
    assert(require("sess").setup({
        store_path = vim.env.SESS_TEST_ROOT .. "/another-store",
        smart_auto_load = "none",
    }))
    local records, err, warnings = require("sess.terminal.tmux").discover("owner", true)
    assert(records, err)
    assert(#records == 0 and #warnings == 0)
end)
    ]])
    assert(backend.remove(assert(backend.resolve(terminal))))
    fixture.equal("ordinary", tmux("default", "list-sessions", "-F", "#{session_name}"))

    local api = require("sess.api")
    assert(api.session.create(fixture.directory("project"), { id = "owner" }))
    local legacy_name = "sess-v1-" .. string.rep("a", 32) .. "-owner"
    tmux(
        "legacy",
        "new-session",
        "-ds",
        legacy_name,
        "sleep 0.1; printf 'legacy output'; exit 19",
        ";",
        "set-option",
        "-w",
        "-t",
        "=" .. legacy_name .. ":",
        "remain-on-exit",
        "on"
    )
    local uid = vim.uv.getuid()
    local dir = "/tmp/sess.nvim-" .. uid
    local store = assert(vim.uv.fs_realpath(require("sess.storage").root()))
    local socket = dir .. "/" .. vim.fn.sha256(store):sub(1, 32)
    local test_dir = vim.env.TMUX_TMPDIR .. "/tmux-" .. uid
    local system = vim.system
    vim.uv.fs_lstat = function(path, ...)
        if path == socket then
            path = test_dir .. "/legacy"
        elseif path == dir then
            path = test_dir
        end
        return original_lstat(path, ...)
    end
    vim.system = function(args, ...)
        if args[1] == "tmux" and args[2] == "-S" and args[3] == socket then
            args = vim.list_extend({ "tmux", "-S", test_dir .. "/legacy" }, vim.list_slice(args, 4))
        end
        return system(args, ...)
    end
    local legacy_ok, legacy_err = xpcall(function()
        local legacy = assert(assert(backend.discover("owner"))[1])
        fixture.equal(legacy_name, legacy.name)
        assert(vim.wait(1000, function()
            return assert(backend.resolve(legacy)).status == 19
        end))
        assert(assert(backend.capture(legacy)):find("legacy output", 1, true))
        local deleted, delete_err = api.session.delete("owner")
        assert(not deleted and delete_err:match("confirmation required"), delete_err)
        assert(api.session.delete("owner", {
            confirm = function(request)
                fixture.equal(legacy.id, request.terminals[1].id)
                return "stop"
            end,
        }))
        fixture.equal({}, backend.discover("owner"))
    end, debug.traceback)
    vim.uv.fs_lstat, vim.system = original_lstat, system
    assert(legacy_ok, legacy_err)
end, debug.traceback)

for _, server in ipairs({ "default", "named", "legacy" }) do
    vim.system({ "tmux", "-L", server, "kill-server" }):wait(1000)
end
assert(ok, err)
