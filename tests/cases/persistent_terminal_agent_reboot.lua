if
    vim.uv.os_uname().sysname ~= "Linux"
    or vim.fn.executable("tmux") ~= 1
    or not vim.uv.fs_access("/etc/machine-id", "r")
then
    return
end

local root = fixture.root
local project = fixture.directory("project")
local pane_cwd = fixture.directory("project/pane cwd")
local window_cwd = fixture.directory("project/window cwd")
local bin = fixture.directory("tools with spaces;")
local names =
    { "pi", "claude", "codex", "cursor-agent", "local-agent", "broken-agent", "missing-agent" }
local options = {
    store_path = root .. "/store",
    agent_programs = {
        ["local-agent"] = "local",
        ["broken-agent"] = "broken",
        ["missing-agent"] = "missing",
    },
    integrations = { tmux = { server_name = "agent-reboot" } },
    sidebar = { enabled = false },
}
vim.env.PATH = bin .. ":" .. vim.fs.dirname(vim.fn.exepath("tmux")) .. ":/usr/bin:/bin"
vim.o.shell = "/bin/sh"
assert(require("sess").setup(vim.tbl_extend("force", options, { auto_resume = false })))

local api = require("sess.api")
local operations = require("sess.terminal.operations")
local recovery = require("sess.terminal.agent_resume")
local storage = require("sess.storage")
local tmux = require("sess.terminal.tmux")
local function command(...)
    local result = vim.system({ "tmux", "-L", "agent-reboot", ... }, { text = true }):wait(1500)
    assert(result.code == 0, result.stderr)
    return result.stdout
end
local function enter(pane, text)
    command("send-keys", "-t", pane.pane, "-l", text)
    command("send-keys", "-t", pane.pane, "Enter")
end
local function create(payload, placement)
    local ok, err, pane = operations.create(payload, placement)
    assert(ok, err)
    return pane
end
local function await_program(pane, name)
    assert(
        vim.wait(4000, function()
            local entry = assert(recovery.read()).entries[pane.id]
            return entry and entry.program == name
        end),
        "did not checkpoint " .. (name or "the shell")
    )
end

local ok, failure = xpcall(function()
    for _, name in ipairs(names) do
        local path = bin .. "/" .. name
        assert(vim.fn.writefile({
            "#!/bin/sh",
            'printf \'%s|%s\\n\' "$PWD" "$#" >> ' .. vim.fn.shellescape(root .. "/" .. name),
            name == "broken-agent" and '[ "$#" -gt 0 ] || exit 42' or ":",
            "read -r line",
        }, path) == 0)
        assert(vim.uv.fs_chmod(path, tonumber("700", 8)))
    end
    assert(api.session.create(project, { id = "agents" }))
    assert(api.session.load("agents"))
    local origin = vim.api.nvim_get_current_win()
    local first_tab = vim.api.nvim_get_current_tabpage()
    local panes = { pi = create("", { vertical = true, split = "rightbelow" }) }
    local pi_win = vim.api.nvim_get_current_win()
    enter(panes.pi, "cd " .. vim.fn.shellescape(pane_cwd) .. "; pi --session do-not-reuse")
    await_program(panes.pi, "pi")
    for _, name in ipairs(vim.list_slice(names, 2)) do
        panes[name] = create("exec " .. name .. " --original-arg")
        await_program(panes[name], name == "cursor-agent" and "cursor" or name)
    end
    local finished = create("")
    enter(finished, "codex --done")
    await_program(finished, "codex")
    enter(finished, "quit")
    await_program(finished, nil)

    local stopped = create("")
    enter(stopped, "pi --stop-me")
    await_program(stopped, "pi")
    assert(operations.act("stop", stopped, function()
        return true
    end))
    assert(
        vim.wait(2500, function()
            return #vim.api.nvim_list_tabpages() == #names + 1
        end),
        "stopped terminal still has a view"
    )

    vim.api.nvim_set_current_win(origin)
    vim.cmd.tcd({ args = { pane_cwd } })
    vim.cmd.lcd({ args = { window_cwd } })
    vim.api.nvim_win_set_width(pi_win, 25)
    vim.api.nvim_set_current_win(pi_win)
    local layout = require("sess.snapshot").project(require("sess.editor").capture(), "agents")
    assert(
        vim.wait(3500, function()
            return vim.deep_equal(layout, storage.read_session("agents"))
        end),
        "terminal layout was not checkpointed without :Sess save or quitting"
    )
    assert(vim.api.nvim_get_current_tabpage() == first_tab)

    local saved = assert(recovery.read())
    assert(saved.entries[panes.pi.id].cwd == pane_cwd)
    assert(not saved.entries[stopped.id])
    for _, entry in pairs(saved.entries) do
        entry.host.boot = "00000000-0000-0000-0000-000000000000"
    end
    local function boot(assertions)
        fixture.startup(
            ([=[
vim.o.shell = "/bin/sh"
local options = %s
options.auto_save = false
assert(require("sess").setup(options))
after_startup(function()
    local tmux = require("sess.terminal.tmux")
    local views = require("sess.terminal.views")
    local api = vim.api
    assert(require("sess.api").state.current().id == "agents")
    local by_id = {}
    for _, pane in ipairs(assert(tmux.discover("agents"))) do
        if pane.running then by_id[pane.agent_terminal] = pane end
    end
    local ids = %s
    assert(vim.tbl_count(by_id) == vim.tbl_count(ids))
    assert(#api.nvim_list_tabpages() == %d)
    assert(views.focus_identity(api.nvim_get_current_buf(), "agents") == ids.pi)
    assert(api.nvim_win_get_width(0) == 25)
    assert(vim.fn.getcwd(-1, 0) == %q)
    local left = vim.fn.winlayout()[2][1][2]
    assert(vim.fn.getcwd(left, 0) == %q)
    for i, id in ipairs(%s) do
        local win = api.nvim_tabpage_get_win(api.nvim_list_tabpages()[i + 1])
        assert(views.focus_identity(api.nvim_win_get_buf(win), "agents") == id)
    end
    %s
end)
]=]):format(
                vim.inspect(options),
                vim.inspect(vim.tbl_extend(
                    "force",
                    vim.tbl_map(function(pane)
                        return pane.id
                    end, panes),
                    { finished = finished.id }
                )),
                #names + 1,
                pane_cwd,
                window_cwd,
                vim.inspect(vim.list_extend(
                    vim.tbl_map(function(name)
                        return panes[name].id
                    end, vim.list_slice(names, 2)),
                    { finished.id }
                )),
                assertions
            ),
            nil,
            nil,
            { cwd = project }
        )
    end

    assert(storage.with_create_lock(function()
        return recovery.write(saved)
    end))
    boot("for _, pane in pairs(by_id) do assert(pane.id == pane.agent_terminal) end")
    command("kill-server")
    assert(vim.uv.fs_unlink(bin .. "/missing-agent"))
    boot(([=[
    for _, pane in pairs(by_id) do assert(pane.id ~= pane.agent_terminal) end
    assert(by_id[ids.pi].start_cwd == %q)
    assert(vim.wait(3000, function()
        return assert(tmux.capture(by_id[ids['broken-agent']])):find('opening a shell', 1, true)
    end))
    for _, name in ipairs({ 'broken-agent', 'missing-agent', 'finished' }) do
        assert(tmux.resolve(by_id[ids[name]]).command == 'sh')
    end
]=]):format(pane_cwd))
    fixture.equal(
        { pane_cwd .. "|2", project .. "|1", pane_cwd .. "|0" },
        vim.fn.readfile(root .. "/pi")
    )
    fixture.equal({ project .. "|1", project .. "|0" }, vim.fn.readfile(root .. "/claude"))
    fixture.equal(
        { project .. "|1", project .. "|1", project .. "|0" },
        vim.fn.readfile(root .. "/codex")
    )
    fixture.equal({ project .. "|1", project .. "|0" }, vim.fn.readfile(root .. "/cursor-agent"))
    fixture.equal({ project .. "|1", project .. "|0" }, vim.fn.readfile(root .. "/local-agent"))
    fixture.equal({ project .. "|1", project .. "|0" }, vim.fn.readfile(root .. "/broken-agent"))
    fixture.equal({ project .. "|1" }, vim.fn.readfile(root .. "/missing-agent"))
end, debug.traceback)
vim.system({ "tmux", "-L", "agent-reboot", "kill-server" }):wait(1500)
assert(ok, failure)
