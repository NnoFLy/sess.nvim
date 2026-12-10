if vim.uv.os_uname().sysname ~= "Linux" or vim.fn.executable("tmux") ~= 1 then
    return
end

fixture.setup()
local api = require("sess.api")
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")
local probe = require("sess.agent.terminal_probe")
local tabline = require("sess.ui.tabline")
vim.o.showtabline = 2
local cwd = fixture.directory("project")
local socket = fixture.root .. "/external socket"
local executable = fixture.directory("tools with spaces") .. "/codex-x86_64-unknown-linux-musl"
assert(vim.uv.fs_symlink(vim.fn.exepath("sleep"), executable))
local created, create_err, session = api.session.create(cwd)
assert(created, create_err)
assert(api.session.load(session.id))

local function command(args)
    local result = vim.system(args, { text = true }):wait(1000)
    assert(result.code == 0, result.stderr)
end

local function wait_for_agent(buf, pid, source)
    assert(vim.wait(1500, function()
        local ok, err, agents = api.agent.list(session.id)
        assert(ok, err)
        return #agents == 1 and agents[1].name == "codex" and agents[1].target.bufnr == buf
    end, 20))
    local ok, err, explanation = api.agent.explain(session.id, "terminal:" .. buf)
    assert(ok, err)
    fixture.equal(source, explanation.identity.source)
    fixture.equal(pid, explanation.identity.pid)
end

local function no_agents()
    local ok, err, agents = api.agent.list(session.id)
    assert(ok, err)
    fixture.equal({}, agents)
end

local function wait_for_pane_output(buf)
    assert(vim.wait(1000, function()
        return table
            .concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
            :find("AGENT READY", 1, true)
    end, 20))
end

local ok, err = xpcall(function()
    vim.cmd.tabnew()
    local ordinary = vim.api.nvim_get_current_buf()
    local job = vim.fn.jobstart({ executable, "30" }, { term = true })
    assert(job > 0)
    wait_for_agent(ordinary, vim.fn.jobpid(job), "job-process-tree")
    vim.api.nvim_buf_delete(ordinary, { force = true })

    local launch = "printf 'AGENT READY\\n'; exec " .. vim.fn.shellescape(executable) .. " 30"
    local managed = assert(tmux.create(session.id, cwd, "/bin/sh", launch))
    assert(views.open(managed, true))
    local first = vim.api.nvim_get_current_buf()
    local agent_tab = vim.api.nvim_get_current_tabpage()
    vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true })
    assert(
        vim.wait(2500, function()
            return tabline.tab_name(agent_tab) == "codex"
        end, 20),
        "managed agent tab kept the tmux label"
    )
    wait_for_agent(first, managed.pid, "tmux-pane-process-tree")
    wait_for_pane_output(first)

    local function pane_check_returns(result)
        local system = vim.system
        local checked = false
        vim.system = function(args, options, on_exit)
            if args[1] == "tmux" and args[6] == "display-message" and on_exit then
                on_exit(result)
                vim.schedule(function()
                    checked = true
                end)
                return {}
            end
            return system(args, options, on_exit)
        end
        local ran = vim.wait(1500, function()
            return checked
        end, 20)
        vim.system = system
        assert(ran, "the managed pane check did not run")
    end

    pane_check_returns({ code = 124, stdout = "" })
    local listed, list_err, agents = api.agent.list(session.id)
    assert(listed, list_err)
    fixture.equal(1, #agents)
    fixture.equal(first, agents[1].target.bufnr)

    assert(
        api.agent.register(
            session.id,
            { id = "manual", name = "codex", bufnr = first, status = "working" }
        )
    )
    pane_check_returns({ code = 1, stderr = "can't find pane: " .. managed.pane .. "\n" })
    listed, list_err, agents = api.agent.list(session.id)
    assert(listed, list_err)
    fixture.equal(1, #agents)
    fixture.equal("manual", agents[1].id)
    fixture.equal("unknown", agents[1].status)
    fixture.equal("none", agents[1].authority)
    assert(api.agent.unregister(session.id, "manual"))
    no_agents()

    local client = probe.job_id(first)
    assert(vim.fn.jobstop(client) == 1)
    assert(vim.fn.jobwait({ client }, 1000)[1] ~= -1)
    no_agents()
    assert(views.open(managed, true))
    local reattached = vim.api.nvim_get_current_buf()
    assert(reattached ~= first)
    wait_for_agent(reattached, managed.pid, "tmux-pane-process-tree")
    wait_for_pane_output(reattached)

    command({ "tmux", "-L", "default", "send-keys", "-t", managed.pane, "C-c" })
    assert(vim.wait(2000, function()
        return not vim.api.nvim_buf_is_valid(reattached)
    end, 20))
    assert(views.history(assert(tmux.resolve(managed))))
    no_agents()

    command({ "tmux", "-S", socket, "new-session", "-d", "-s", "external", executable, "30" })
    local pane = vim.system({
        "tmux",
        "-S",
        socket,
        "display-message",
        "-p",
        "-t",
        "external:0.0",
        "#{pane_pid}",
    }, { text = true }):wait(1000)
    assert(pane.code == 0, pane.stderr)
    vim.cmd.tabnew()
    local external = vim.api.nvim_get_current_buf()
    local external_job = vim.fn.jobstart(
        { "tmux", "-uS", "external socket", "attach-session", "-t", "=external" },
        {
            cwd = fixture.root,
            term = true,
            env = { TMUX = "", TMUX_PANE = "" },
        }
    )
    assert(external_job > 0)
    wait_for_agent(external, tonumber(pane.stdout), "tmux-pane-process-tree")
end, debug.traceback)

vim.system({ "tmux", "-S", socket, "kill-server" }):wait(1000)
vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
