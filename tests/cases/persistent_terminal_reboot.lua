if
    vim.uv.os_uname().sysname ~= "Linux"
    or vim.fn.executable("tmux") ~= 1
    or not vim.uv.fs_access("/etc/machine-id", "r")
then
    return
end

local root = fixture.root
local initial = fixture.directory("project")
local next_cwd = fixture.directory("project/moved here")
local store = root .. "/store"
local owner = "reboot"
local ledger = store .. "/agent-recovery.json"
vim.o.shell = "/bin/sh"
assert(require("sess").setup({
    store_path = store,
    smart_auto_load = "none",
    auto_save = false,
    integrations = { tmux = { server_name = "reboot" } },
}))

local api = require("sess.api")
local operations = require("sess.terminal.operations")
local recovery = require("sess.terminal.agent_resume")
local function tmux(...)
    local result = vim.system({ "tmux", "-L", "reboot", ... }, { text = true }):wait(1500)
    assert(result.code == 0, result.stderr)
    return result.stdout
end

local function create(command)
    local ok, err, pane = operations.create(command)
    assert(ok, err)
    return pane
end

local function type_line(pane, text)
    tmux("send-keys", "-t", pane.pane, "-l", text)
    tmux("send-keys", "-t", pane.pane, "Enter")
end

local ok, failure = xpcall(function()
    assert(api.session.create(initial, { id = owner }))
    assert(api.session.load(owner))
    local shell = create("")
    type_line(shell, "cd " .. vim.fn.shellescape(next_cwd) .. "; printf 'COLD HISTORY MARKER\\n'")
    assert(
        vim.wait(4000, function()
            return assert(recovery.read()).entries[shell.id].cwd == next_cwd
        end),
        "the live cwd was not checkpointed"
    )

    local counter = vim.fn.shellescape(root .. "/launches")
    local command = create("printf 'ran\\n' >> " .. counter .. "; read input")
    assert(vim.wait(2000, function()
        return vim.fn.filereadable(root .. "/launches") == 1
    end))
    local closed = create("")
    vim.api.nvim_buf_delete(vim.api.nvim_get_current_buf(), { force = true })
    type_line(closed, "exit")
    assert(
        vim.wait(4000, function()
            return not assert(recovery.read()).entries[closed.id]
        end),
        "a shell that exited while detached was not retired"
    )
    local stopped = create("")
    assert(operations.act("stop", stopped, function()
        return true
    end))

    -- On a clean shutdown the workload can receive TERM before tmux dies.
    assert(vim.uv.kill(command.pid, "sigterm"))
    assert(vim.wait(4000, function()
        return vim.trim(tmux("display-message", "-p", "-t", command.pane, "#{pane_dead}")) == "1"
    end))
    assert(
        require("sess.terminal.agent_report").finish(
            require("sess.terminal.tmux").server_socket(),
            command.pane,
            false
        )
    )
    tmux("kill-server")
    local saved = assert(recovery.read())
    assert(saved.entries[shell.id] and saved.entries[command.id])
    assert(not saved.entries[closed.id] and not saved.entries[stopped.id])

    local function load(assertions)
        fixture.startup(([[
check(function()
    vim.o.shell = "/bin/sh"
    assert(require("sess").setup({
        store_path = %q,
        smart_auto_load = "none",
        auto_save = false,
        integrations = { tmux = { server_name = "reboot" } },
    }))
    local api = require("sess.api")
    local ok, load_err, _, diagnostics = api.session.load("reboot")
    assert(ok, load_err)
    assert(#diagnostics == 0, table.concat(diagnostics, "; "))
    local tmux = require("sess.terminal.tmux")
    local records = assert(tmux.discover("reboot", true))
    %s
end)
]]):format(store, assertions))
    end
    load("assert(#records == 0, 'same-boot server loss must not start a shell')")
    for _, entry in pairs(saved.entries) do
        entry.host.boot = "00000000-0000-0000-0000-000000000000"
    end
    -- Old conversation records are neither relaunched nor overwritten with fresh shells.
    local legacy_id = ("a"):rep(32)
    local legacy = vim.deepcopy(saved.entries[shell.id])
    legacy.physical, legacy.state = legacy_id, "active"
    legacy.agent =
        { provider = "claude", reference = { id = "old-chat" }, cwd = initial, reported_at = 1 }
    local process = { pid = 2, start = "1" }
    legacy.workload = {
        server = process,
        leader = process,
        agent = process,
        pane = "%0",
        session = "$0",
        window = "@0",
    }
    saved.entries[legacy_id] = legacy
    assert(vim.fn.writefile({ vim.json.encode(saved) }, ledger) == 0)
    load(([[
    assert(#records == 2 and #vim.api.nvim_list_tabpages() == 3)
    local expected = { [%q] = %q, [%q] = %q }
    for _, pane in ipairs(records) do
        assert(pane.id ~= pane.agent_terminal and pane.interactive and pane.running)
        assert(pane.start_cwd == expected[pane.agent_terminal])
        assert(not assert(tmux.capture(pane)):find("COLD HISTORY MARKER", 1, true))
    end
    assert(vim.bo.buftype ~= "terminal", "terminal restore stole editor focus")
    assert(api.session.load("reboot"))
    assert(#assert(tmux.discover("reboot", true)) == 2)
]]):format(shell.id, next_cwd, command.id, initial))
    fixture.equal({ "ran" }, vim.fn.readfile(root .. "/launches"))
    fixture.equal(legacy, assert(recovery.read()).entries[legacy_id])
    load("assert(#records == 2, 'a second editor duplicated terminal panes')")
end, debug.traceback)
vim.system({ "tmux", "-L", "reboot", "kill-server" }):wait(1500)
assert(ok, failure)
