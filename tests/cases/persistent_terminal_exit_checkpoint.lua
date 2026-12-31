if
    vim.uv.os_uname().sysname ~= "Linux"
    or vim.fn.executable("tmux") ~= 1
    or not vim.uv.fs_access("/etc/machine-id", "r")
then
    return
end

local root = fixture.root
local bin = fixture.directory("bin")
local project = fixture.directory("project")
local store = root .. "/store"
local ledger = store .. "/agent-recovery.json"
local server = "exit-checkpoint"
local programs = { "pi", "opencode" }
local stale_ids = { ("1"):rep(32), ("2"):rep(32), ("3"):rep(32), ("4"):rep(32) }
local setup = ([=[
local root = %q
vim.env.PATH = %q .. ":" .. vim.env.PATH
vim.o.shell = "/bin/sh"
assert(require("sess").setup({
    store_path = %q,
    auto_resume = false,
    auto_save = false,
    sidebar = { enabled = false },
    integrations = { tmux = { server_name = %q, restore_on_reboot = true } },
}))
local api = require("sess.api")
local tmux = require("sess.terminal.tmux")
]=]):format(root, bin, store, server)

local function kill_server()
    return vim.system({ "tmux", "-L", server, "kill-server" }, { text = true }):wait(1500)
end

local ok, failure = xpcall(function()
    for _, program in ipairs(programs) do
        local executable = bin .. "/" .. program
        assert(vim.fn.writefile({
            "#!/bin/sh",
            'printf "%s\\n" "$#" >> ' .. vim.fn.shellescape(root .. "/" .. program),
            "read -r line",
        }, executable) == 0)
        assert(vim.uv.fs_chmod(executable, tonumber("700", 8)))
    end

    fixture.startup(setup .. ([=[
after_startup(function()
    assert(api.session.create(%q, { id = "agents" }))
    assert(api.session.load("agents"))
    local operations = require("sess.terminal.operations")
    local recovery = require("sess.terminal.agent_resume")
    local probe = require("sess.agent.process_probe")
    local panes = {}
    for _, program in ipairs(%s) do
        local created, err, pane = operations.create("exec " .. program .. " --session old-chat")
        assert(created, err)
        panes[program] = pane
    end
    assert(vim.wait(4000, function()
        for program, pane in pairs(panes) do
            if probe.foreground_agent(pane.pid) ~= program or vim.fn.filereadable(root .. "/" .. program) ~= 1 then
                return false
            end
        end
        return true
    end), "both agent processes must be running before clean exit")
    assert(#assert(tmux.discover("agents", true)) == 2)

    -- Leave two real claims that need a fresh probe and four otherwise eligible claims with no pane.
    assert(require("sess.storage").with_create_lock(function()
        local data = assert(recovery.read())
        assert(vim.tbl_count(data.entries) == 2)
        for program, pane in pairs(panes) do
            local entry = assert(data.entries[pane.id])
            assert(entry.terminal == "open" and entry.session_token and not entry.agent)
            if program == "pi" then
                for _, id in ipairs(%s) do
                    assert(not data.entries[id])
                    local stale = vim.deepcopy(entry)
                    stale.physical, stale.program, stale.missing_at_exit = id, program, nil
                    data.entries[id] = stale
                end
            end
            entry.program, entry.missing_at_exit = nil, nil
        end
        return recovery.write(data)
    end))
    -- The harness now quits via :qa!, running the real VimLeavePre exit adapter.
end)
]=]):format(project, vim.inspect(programs), vim.inspect(stale_ids)))

    local data = vim.json.decode(table.concat(vim.fn.readfile(ledger), "\n"))
    fixture.equal(6, vim.tbl_count(data.entries))
    for _, id in ipairs(stale_ids) do
        assert(
            data.entries[id].missing_at_exit == true,
            "exit did not mark the absent terminal " .. id
        )
    end
    local live = {}
    for id, entry in pairs(data.entries) do
        assert(entry.terminal == "open" and entry.session_token and not entry.agent)
        if not vim.tbl_contains(stale_ids, id) then
            assert(not entry.missing_at_exit and entry.program, vim.inspect(entry))
            live[entry.program] = id
        end
        entry.host.boot = "00000000-0000-0000-0000-000000000000"
        entry.identity.dev = entry.identity.dev + 1
    end
    for _, program in ipairs(programs) do
        assert(live[program], "exit did not recognize " .. program)
        fixture.equal({ "2" }, vim.fn.readfile(root .. "/" .. program))
    end
    local stopped = kill_server()
    assert(stopped.code == 0, stopped.stderr)
    assert(vim.fn.writefile({ vim.json.encode(data) }, ledger) == 0)

    fixture.startup(setup .. ([=[
after_startup(function()
    local loaded, err, _, diagnostics = api.session.load("agents")
    assert(loaded, err)
    assert(#diagnostics == 0, vim.inspect(diagnostics))
    local records = assert(tmux.discover("agents", true))
    assert(#records == 2, vim.inspect(records))
    local expected = %s
    for _, pane in ipairs(records) do
        assert(pane.running and pane.id ~= pane.agent_terminal)
        assert(expected[pane.agent_terminal], "restored an unexpected logical terminal")
        expected[pane.agent_terminal] = nil
    end
    assert(not next(expected), "did not restore both live-at-exit terminals")
    assert(vim.wait(4000, function()
        for _, program in ipairs(%s) do
            if #vim.fn.readfile(root .. "/" .. program) < 2 then return false end
        end
        return true
    end), "both agents must launch fresh after simulated reboot")
end)
]=]):format(vim.inspect({ [live.pi] = true, [live.opencode] = true }), vim.inspect(programs)))
    for _, program in ipairs(programs) do
        fixture.equal({ "2", "0" }, vim.fn.readfile(root .. "/" .. program))
    end
end, debug.traceback)
kill_server()
assert(ok, failure)
