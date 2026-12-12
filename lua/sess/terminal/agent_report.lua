local probe = require("sess.agent.process_probe")
local linux = require("sess.terminal.linux")
local recovery = require("sess.terminal.agent_resume")
local storage = require("sess.storage")
local tmux = require("sess.terminal.tmux")

local M = {}
local uv = vim.uv

local function with_lock(callback)
    local result, err, warning
    vim.wait(2000, function()
        local _
        result, err, _, warning = storage.with_create_lock(callback)
        return result or not (err and err:match("^session creation is already in progress:"))
    end, 25)
    return result, err or warning
end

local function no_daemon(process)
    local fd = uv.fs_open("/proc/" .. process.pid .. "/cmdline", "r", 0)
    if not fd then
        return false
    end
    local args = uv.fs_read(fd, 32768, 0)
    uv.fs_close(fd)
    if not args then
        return false
    end
    for arg in args:gmatch("[^%z]+") do
        if arg == "--" then
            return false
        elseif arg == "--no-daemon" then
            return true
        end
    end
    return false
end

local function codex_launcher(process)
    local record = probe.process(process.pid)
    local argv = record and record.cmdline
    local script = argv and argv[2] and uv.fs_realpath(argv[2])
    return record
        and record.executable
        and vim.fs.basename(record.executable) == "node"
        and script
        and vim.endswith(script, "/@openai/codex/bin/codex.js")
end

local function descends_from(pid, ancestor, session)
    local hook_session, child
    for _ = 1, 32 do
        local process = linux.process(pid)
        if not process then
            return false
        end
        if process.pid == ancestor.pid and process.start == ancestor.start then
            return not hook_session or child == hook_session
        end
        if process.session ~= session then
            -- Codex runs command hooks in a new tty-less session. The
            -- session leader must be a direct child of the foreground agent.
            if
                process.tty ~= 0
                or process.group ~= process.session
                or hook_session and hook_session ~= process.session
            then
                return false
            end
            hook_session = process.session
        elseif hook_session then
            return false
        end
        local inspected = probe.process(pid)
        local exe = inspected and inspected.executable and vim.fs.basename(inspected.executable)
        if exe then
            local provider = probe.identify(exe)
            if exe == "node" or exe == "bun" or exe == "deno" then
                provider = probe.command_agent(inspected.cmdline) or provider
            end
            -- The official npm launcher starts the native binary as a direct
            -- child. Other intervening provider processes are nested reports.
            if
                provider
                and not (
                    provider == "codex"
                    and process.parent == ancestor.pid
                    and no_daemon(process)
                    and codex_launcher(ancestor)
                )
            then
                return false
            end
        end
        child, pid = process.pid, process.parent
    end
    return false
end

local function workload(pane, provider)
    local server = linux.process(pane.server)
    local leader = pane.pid and linux.process(pane.pid)
    if
        not server
        or not leader
        or leader.parent ~= server.pid
        or leader.session ~= leader.pid
        or leader.tty == 0
    then
        return nil, "cannot verify the Sess pane process and its tmux parent"
    end
    local active, run = probe.foreground_agent(leader.pid)
    local pid, start
    if run then
        pid, start = run:match("^(%d+):(%d+)$")
    end
    local agent = pid and linux.process(tonumber(pid))
    local group = leader.foreground and linux.process(leader.foreground)
    if
        active ~= provider
        or not agent
        or agent.start ~= start
        or not group
        or group.pid ~= leader.pid and group.parent ~= leader.pid
        or pane.interactive and group.pid == leader.pid and agent.pid ~= leader.pid
        or group.group ~= agent.group
        or group.tty ~= leader.tty
        or group.session ~= leader.session
        or not descends_from(uv.getpid(), agent, leader.session)
    then
        return nil,
            "the report did not come from the verified foreground " .. provider .. " process"
    end
    if provider == "codex" and not no_daemon(agent) then
        return nil, "Codex reports require an interactive codex --no-daemon process"
    end
    return {
        server = { pid = server.pid, start = server.start },
        leader = { pid = leader.pid, start = leader.start },
        agent = { pid = agent.pid, start = agent.start },
        pane = pane.pane,
        session = pane.session,
        window = pane.window,
    }
end

local function watch_script(logical, physical, work)
    local process, err = uv.spawn(vim.v.progpath, {
        args = {
            "--headless",
            "-u",
            "NONE",
            "-i",
            "NONE",
            "--noplugin",
            "-n",
            "-l",
            vim.env.SESS_AGENT_REPORT .. ".lua",
            "watch",
            logical,
            physical,
            tostring(work.agent.pid),
            work.agent.start,
            tostring(work.server.pid),
            work.server.start,
        },
        detached = true,
        cwd = "/",
    }, function() end)
    if not process then
        return false, "cannot start the agent exit observer: " .. tostring(err)
    end
    process:unref()
    -- The process is detached. Closing this handle releases the reporting
    -- editor's handle without sending the observer a signal.
    process:close()
    return true
end

local function event(provider, input)
    if type(input) ~= "table" then
        return nil, "invalid provider report"
    end
    local name = input.hook_event_name
    if provider == "pi" then
        if name == "session_start" then
            return "start"
        elseif name == "session_shutdown" and input.reason == "quit" then
            return "exit"
        end
    elseif provider == "claude" or provider == "codex" then
        if name == "SessionStart" then
            return "start"
        elseif name == "SessionEnd" then
            return provider == "claude"
                    and (input.reason == "prompt_input_exit" or input.reason == "logout")
                    and "complete"
                or "exit"
        end
    else
        return nil, "unknown agent provider"
    end
    return "ignore"
end

function M.report(provider, input)
    local started = math.floor(uv.hrtime() / 1000)
    local kind, kind_err = event(provider, input)
    if not kind then
        return false, kind_err
    end
    if kind == "ignore" then
        return true
    end
    local ref
    local ephemeral = provider == "pi"
        and (input.session_file == nil or input.session_file == vim.NIL)
    if not ephemeral then
        ref = { id = input.session_id, path = provider == "pi" and input.session_file or nil }
        if not recovery.reference(provider, ref) then
            return false, "invalid provider conversation reference"
        end
    end
    if not recovery.path(input.cwd) then
        return false, "invalid reported provider directory"
    end
    local socket, server = (vim.env.TMUX or ""):match("^(.*),(%d+),%d+$")
    local target = vim.env.TMUX_PANE
    if not recovery.path(socket) or not target then
        return false, "no tmux pane identity in the provider environment"
    end
    socket = uv.fs_realpath(socket)
    if not socket then
        return false, "the reported tmux socket is unavailable"
    end
    local host, host_err = recovery.host()
    if not host then
        return false, host_err
    end
    return with_lock(function()
        local data, err = recovery.read()
        if not data then
            return false, err
        end
        local pane, pane_err = tmux.report_pane(socket, target)
        if not pane or not pane.running or pane.server ~= tonumber(server) then
            return false, pane_err or "the reported tmux pane or server changed"
        end
        local entry = data.entries[pane.agent_terminal]
        if
            not entry
            or not recovery.matches_pane(entry, pane, pane.agent_terminal)
            or not vim.deep_equal(entry.host, host)
            or entry.socket ~= socket
        then
            return false, "the pane has no current Sess agent capture claim"
        end
        local valid, identity_err = recovery.identity(entry)
        if not valid then
            return false, identity_err
        end
        if entry.report_started and entry.report_started > started then
            return false, "a newer provider report is already recorded"
        end
        local work, work_err = workload(pane, provider)
        if not work then
            return false, work_err
        end
        if entry.workload and not recovery.matches_workload(entry, pane) then
            return false, "the original pane workload changed"
        end
        local same_agent = entry.workload and vim.deep_equal(entry.workload.agent, work.agent)
        if kind ~= "start" then
            if
                kind == "complete"
                and entry.state == "active"
                and same_agent
                and entry.agent.provider == provider
                and vim.deep_equal(entry.agent.reference, ref)
            then
                entry.state = "ended"
                entry.report_started = started
                return recovery.write(data)
            end
            -- Pi can send quit on SIGHUP, and Codex can send SessionEnd when
            -- switching threads. The observer settles process completion.
            return true
        end
        if entry.state == "reserved" then
            local old = entry.agent.reference
            if
                not ref
                or entry.agent.provider ~= provider
                or old.id ~= ref.id
                or provider == "pi"
                    and (uv.fs_realpath(old.path) ~= uv.fs_realpath(ref.path) or not recovery.pi_file(
                        ref
                    ))
            then
                return false, "the replacement did not report the reserved conversation"
            end
        elseif entry.workload and not same_agent then
            local live, probe_err = recovery.same_process(entry.workload.agent)
            if live or probe_err then
                return false,
                    probe_err or "another reported agent process still belongs to this pane"
            end
        elseif same_agent and entry.state == "ended" then
            return false, "the reporting agent already completed"
        end
        local again, again_err = tmux.report_pane(socket, target)
        if
            not again
            or not again.running
            or not tmux.same(pane, again)
            or not vim.deep_equal(work, workload(again, provider))
        then
            return false, again_err or "the foreground provider changed during the report"
        end
        if not same_agent or entry.state == "reserved" or pane.agent_observer_failed then
            local watching, watch_err = watch_script(pane.agent_terminal, pane.id, work)
            if not watching then
                return false, watch_err
            end
        end
        entry.workload = work
        entry.report_started = started
        entry.state = ref and "active" or "idle"
        entry.agent = ref
                and {
                    provider = provider,
                    reference = ref,
                    cwd = input.cwd,
                    reported_at = os.time(),
                }
            or nil
        local written, write_err = recovery.write(data)
        if written and pane.agent_observer_failed then
            tmux.observer_status(pane, socket, false)
        end
        return written, write_err
    end)
end

local function looks_like_shutdown(pane)
    -- A clean reboot may signal the workload before terminating the server.
    return pane.signal == 1 or pane.signal == 15 or pane.status == 129 or pane.status == 143
end

function M.finish(socket, target, dismiss)
    local initial, pane_err = tmux.report_pane(socket, target)
    if not initial or initial.running then
        return not pane_err, pane_err
    end
    local before, read_err = recovery.read()
    if not before then
        return false, read_err
    end
    if not before.entries[initial.agent_terminal] then
        return true -- a confirmed Stop already invalidated the claim
    end
    return with_lock(function()
        local pane, pane_err = tmux.report_pane(socket, target)
        if not pane or pane.running then
            return not pane_err, pane_err
        end
        if not tmux.same(pane, initial) then
            return false, "the completed terminal changed"
        end
        local data, err = recovery.read()
        if not data then
            return false, err
        end
        local logical = pane.agent_terminal
        local entry = data.entries[logical]
        if not entry or not recovery.matches_pane(entry, pane, logical) then
            return true
        end
        local host, host_err = recovery.host()
        if not host or not vim.deep_equal(host, entry.host) or entry.socket ~= socket then
            return false, host_err or "the terminal recovery host or socket changed"
        end
        local valid, identity_err = recovery.identity(entry)
        if not valid then
            return false, identity_err
        end
        if not looks_like_shutdown(pane) then
            data.entries[logical] = nil
            local written, write_err = recovery.write(data)
            if not written then
                return false, write_err
            end
        end
        if dismiss and pane.interactive then
            return tmux.dismiss_completed_shell(pane, socket)
        end
        return true
    end)
end

local function observe(logical, physical, agent, server)
    while true do
        local running, err = recovery.same_process(agent)
        if err then
            return false, err
        elseif not running then
            break
        end
        local alive, server_err = recovery.same_process(server)
        if not alive then
            return not server_err, server_err
        end
        vim.wait(250)
    end
    -- During tmux teardown a provider may exit just before its server. Require
    -- the original server and pane to survive this observation.
    local alive, server_err = recovery.same_process(server)
    if not alive then
        return not server_err, server_err
    end
    vim.wait(1000)
    return with_lock(function()
        local data, err = recovery.read()
        if not data then
            return false, err
        end
        local entry = data.entries[logical]
        if
            not entry
            or entry.physical ~= physical
            or (entry.state ~= "active" and entry.state ~= "idle")
            or not vim.deep_equal(entry.workload.agent, agent)
            or not vim.deep_equal(entry.workload.server, server)
        then
            return true
        end
        local target = entry.workload.pane
        local pane, pane_err = tmux.report_pane(entry.socket, target)
        if not pane then
            if
                pane_err ~= "tmux: can't find pane: " .. target
                or tmux.report_server(entry.socket) ~= server.pid
                or not recovery.same_process(server)
            then
                return true
            end
        elseif
            not recovery.matches_pane(entry, pane, logical)
            or not recovery.matches_workload(entry, pane)
            or not pane.running and looks_like_shutdown(pane)
        then
            return true
        end
        entry.state = "ended"
        return recovery.write(data)
    end)
end

function M.watch(logical, physical, agent, server)
    local ok, err = observe(logical, physical, agent, server)
    if not ok and recovery.same_process(server) then
        local socket = (vim.env.TMUX or ""):match("^(.*),%d+,%d+$")
        local target = vim.env.TMUX_PANE
        local pane = socket and target and tmux.report_pane(socket, target)
        if
            pane
            and pane.id == physical
            and pane.agent_terminal == logical
            and pane.server == server.pid
        then
            tmux.observer_status(pane, socket, true)
        end
    end
    return ok, err
end

return M
