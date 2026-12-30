if vim.uv.os_uname().sysname ~= "Linux" or vim.fn.executable("tmux") ~= 1 then
    return
end

assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    tabline = { show_agent_status = true },
}))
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

    local launch = table.concat({
        "stty -echo",
        vim.fn.shellescape(executable) .. " 30 &",
        "printf 'PRIMARY SCREEN\\n\\033[?1049h\\033[HAGENT READY\\n› \\n'",
        "read -r input || exit",
        "printf '\\033[2J\\033[H◦ Working (2s • esc to interrupt)\\n\\n› Ask Codex to do anything\\n  Plan mode\\n'",
        "read -r input || exit",
        "printf '\\033[2J\\033[H› Ask Codex to do anything\\n  Plan mode (⇧tab to cycle)\\n'",
        "read -r input || exit",
        "printf '\\033[2J\\033[H\\033]2;⠋ project | work\\007'",
        "read -r input || exit",
        "printf '\\033]2;Action Required\\007'",
        "read -r input || exit",
        "printf '\\033]2;project\\007AGENT READY\\n› \\n'",
        "wait",
    }, "\n")
    local sidebar = require("sess.ui.sidebar")
    sidebar.configure({ refresh_interval = 60000 })
    assert(sidebar.open())
    local sidebar_buf = vim.api.nvim_get_current_buf()
    -- Require terminal events to update the existing sidebar.
    sidebar.stop()
    local function sidebar_has(label)
        for _, line in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
            if line:find("󰚩 codex", 1, true) and (not label or line:find(label, 1, true)) then
                return true
            end
        end
        return false
    end
    local function wait_for_sidebar(label)
        assert(
            vim.wait(2000, function()
                return sidebar_has(label)
            end, 20),
            "the sidebar did not show codex" .. (label and " with " .. label or "")
        )
    end
    require("sess.ui.command").setup()
    local script = fixture.root .. "/agent.sh"
    assert(vim.fn.writefile(vim.split(launch, "\n", { plain = true }), script) == 0)
    local background_tab = vim.api.nvim_get_current_tabpage()
    vim.cmd("Sess term /bin/sh " .. vim.fn.shellescape(script))
    local first = vim.api.nvim_get_current_buf()
    local agent_tab = vim.api.nvim_get_current_tabpage()
    local agent_number = vim.api.nvim_tabpage_get_number(agent_tab)
    local managed = assert(tmux.discover(session.id))[1]
    wait_for_sidebar()
    vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true })
    assert(
        vim.wait(2500, function()
            return tabline.tab_name(agent_tab) == "󰚩 codex"
        end, 20),
        "managed agent tab kept the tmux label"
    )
    wait_for_agent(first, managed.pid, "tmux-pane-process-tree")
    wait_for_pane_output(first)

    local function wait_for_status(expected)
        assert(
            vim.wait(1500, function()
                local listed, list_err, agents = api.agent.snapshot_active(session.id)
                assert(listed, list_err)
                return #agents == 1 and agents[1].status == expected
            end, 20),
            "expected managed agent status " .. expected
        )
    end
    wait_for_status("idle")
    command({ "tmux", "-L", "default", "send-keys", "-t", managed.pane, "Enter" })
    wait_for_sidebar("● working")
    local working_labels = vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str
    assert(working_labels:find(agent_number .. ": 󰚩 codex ● working", 1, true), working_labels)
    wait_for_status("working")
    vim.api.nvim_set_current_tabpage(background_tab)
    command({ "tmux", "-L", "default", "send-keys", "-t", managed.pane, "Enter" })
    -- A quiet wait keeps the composer visible even when the view is hidden.
    wait_for_sidebar("  ?")
    wait_for_status("unknown")
    vim.api.nvim_set_current_tabpage(agent_tab)
    wait_for_status("unknown")
    -- Codex title hints remain available when the grid has no composer.
    command({ "tmux", "-L", "default", "send-keys", "-t", managed.pane, "Enter" })
    wait_for_status("working")
    command({ "tmux", "-L", "default", "send-keys", "-t", managed.pane, "Enter" })
    wait_for_sidebar("! needs input")
    wait_for_status("blocked")
    command({ "tmux", "-L", "default", "send-keys", "-t", managed.pane, "Enter" })
    wait_for_status("unknown")
    assert(sidebar.close())

    local agent_win = vim.api.nvim_get_current_win()
    vim.fn.maparg("<Plug>(SessTerminalScrollback)", "n", false, true).callback()
    assert(
        vim.wait(1000, function()
            return vim.api.nvim_get_current_buf() ~= first
        end),
        "the scrollback capture did not open"
    )
    local history = vim.api.nvim_get_current_buf()
    assert(history ~= first and views.live_buffer(history) == first)
    wait_for_agent(first, managed.pid, "tmux-pane-process-tree")
    assert(sidebar.open())
    sidebar_buf = vim.api.nvim_get_current_buf()
    wait_for_sidebar("? unknown")
    local labels = vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str
    assert(labels:find(agent_number .. ": 󰚩 codex ? unknown", 1, true), labels)
    fixture.equal("󰚩 codex", tabline.tab_name(agent_tab))
    assert(sidebar.close())
    local focused, focus_err, focused_agent =
        api.agent._focus_in_window(session.id, "terminal:" .. first, agent_win)
    assert(focused, focus_err)
    fixture.equal(agent_win, focused_agent.target.winid)
    fixture.equal(first, vim.api.nvim_get_current_buf())
    assert(not vim.api.nvim_buf_is_valid(history))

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
    assert(views.open(managed, { focus = true }))
    local reattached = vim.api.nvim_get_current_buf()
    assert(reattached ~= first)
    wait_for_agent(reattached, managed.pid, "tmux-pane-process-tree")
    wait_for_pane_output(reattached)

    assert(sidebar.open())
    wait_for_sidebar()
    command({ "tmux", "-L", "default", "send-keys", "-t", managed.pane, "C-c" })
    assert(vim.wait(2000, function()
        return views.agent_workload(reattached, probe.job_id(reattached)) == false
    end, 20))
    assert(
        vim.wait(2000, function()
            return not sidebar_has()
        end, 20),
        "the sidebar kept the agent after its workload exited"
    )
    assert(vim.api.nvim_buf_is_valid(reattached))
    assert(sidebar.close())
    no_agents()
    assert(views.history(assert(tmux.resolve(managed))))

    local waiting = assert(
        tmux.create(
            session.id,
            cwd,
            "/bin/sh",
            "read -r input || exit; " .. vim.fn.shellescape(executable) .. " 30 & wait"
        )
    )
    assert(views.open(waiting, { focus = true }))
    sidebar.configure({ refresh_interval = 100 })
    local listed_waiting, waiting_err, waiting_agents = api.agent.snapshot_active(session.id)
    assert(listed_waiting, waiting_err)
    fixture.equal({}, waiting_agents)
    assert(sidebar.open())
    local sidebar_buf = vim.api.nvim_get_current_buf()
    command({ "tmux", "-L", "default", "send-keys", "-t", waiting.pane, "Enter" })
    assert(
        vim.wait(2000, function()
            local lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
            return table.concat(lines, "\n"):find("codex", 1, true)
        end, 20),
        "the open sidebar did not discover the newly started managed agent"
    )
    assert(sidebar.close())
    command({ "tmux", "-L", "default", "kill-pane", "-t", waiting.pane })
    assert(vim.wait(1500, function()
        local ok, _, agents = api.agent.snapshot_active(session.id)
        return ok and #agents == 0
    end, 20))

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
    command({
        "tmux",
        "-S",
        socket,
        "select-pane",
        "-t",
        "external:0.0",
        "-T",
        "⠋ project | work",
    })
    assert(vim.wait(1000, function()
        local external_ok, external_err, external_agents = api.agent.list(session.id)
        assert(external_ok, external_err)
        return external_agents[1].status == "working"
    end, 20))
end, debug.traceback)

vim.system({ "tmux", "-S", socket, "kill-server" }):wait(1000)
vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
