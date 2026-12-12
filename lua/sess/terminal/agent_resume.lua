local linux = require("sess.terminal.linux")
local opts = require("sess.api.opts")
local storage = require("sess.storage")
local tmux = require("sess.terminal.tmux")

local M = {}
local uv = vim.uv
local providers = { claude = true, codex = true, pi = true }
local states = {
    starting = true,
    active = true,
    idle = true,
    ended = true,
    reserved = true,
    superseded = true,
}

local function matches(value, pattern, limit)
    return type(value) == "string" and #value <= limit and value:match(pattern) ~= nil
end

local function token(value)
    return matches(value, "^[a-f0-9]+$", 32) and #value == 32
end

local function number(value)
    return type(value) == "number" and value >= 0 and value <= 2 ^ 53 and value % 1 == 0
end

function M.path(value)
    return type(value) == "string"
        and #value <= 4096
        and value:sub(1, 1) == "/"
        and not value:find("\0", 1, true)
end

function M.reference(provider, ref)
    return providers[provider]
        and type(ref) == "table"
        and matches(ref.id, "^[%w][%w_.-]*$", 256)
        and (provider == "pi" and M.path(ref.path) or provider ~= "pi" and ref.path == nil)
end

local function text_file(path)
    local file = uv.fs_open(path, "r", 0)
    if not file then
        return nil
    end
    local content = uv.fs_read(file, 128, 0)
    uv.fs_close(file)
    return content and vim.trim(content)
end

local function valid_host(host)
    return type(host) == "table"
        and token(host.machine)
        and matches(host.boot, "^[a-f0-9-]+$", 36)
        and #host.boot == 36
        and matches(host.namespace, "^pid:%[%d+%]$", 32)
end

function M.host()
    if uv.os_uname().sysname ~= "Linux" then
        return nil, "agent recovery requires Linux"
    end
    local host = {
        machine = text_file("/etc/machine-id"),
        boot = text_file("/proc/sys/kernel/random/boot_id"),
        namespace = uv.fs_readlink("/proc/self/ns/pid"),
    }
    if not valid_host(host) then
        return nil, "cannot establish the local Linux host and boot identity"
    end
    return host
end

local function valid_process(process)
    return type(process) == "table"
        and number(process.pid)
        and process.pid > 0
        and process.pid < 2 ^ 31
        and matches(process.start, "^%d+$", 24)
end

local function valid_workload(work)
    return type(work) == "table"
        and valid_process(work.server)
        and valid_process(work.leader)
        and valid_process(work.agent)
        and matches(work.pane, "^%%%d+$", 24)
        and matches(work.session, "^%$%d+$", 24)
        and matches(work.window, "^@%d+$", 24)
end

local function valid_entry(id, entry)
    if type(entry) ~= "table" or not token(id) or not token(entry.physical) then
        return false
    end
    local identity, agent, workload = entry.identity, entry.agent, entry.workload
    return storage.validate_id(entry.owner)
        and type(identity) == "table"
        and number(identity.dev)
        and number(identity.ino)
        and states[entry.state]
        and (entry.report_started == nil or number(entry.report_started))
        and valid_host(entry.host)
        and M.path(entry.socket)
        and (entry.cwd == nil and entry.terminal == nil or M.path(entry.cwd) and (entry.terminal == "pending" or entry.terminal == "open"))
        and (workload == nil or valid_workload(workload))
        and (entry.state ~= "active" and entry.state ~= "idle" and entry.state ~= "ended" or workload)
        and (
            agent == nil and entry.state ~= "active" and entry.state ~= "reserved"
            or type(agent) == "table"
                and M.reference(agent.provider, agent.reference)
                and M.path(agent.cwd)
                and number(agent.reported_at)
        )
end

function M.read()
    local data, err = storage.read_agent_recovery()
    if not data then
        return not err and { version = 1, entries = {} } or nil, err
    end
    if data.version ~= 1 or type(data.entries) ~= "table" then
        return nil, "invalid agent recovery record"
    end
    local physical = {}
    for id, entry in pairs(data.entries) do
        if not valid_entry(id, entry) or physical[entry.physical] then
            return nil, "invalid agent recovery entry: " .. vim.fn.strtrans(tostring(id)):sub(1, 48)
        end
        physical[entry.physical] = true
    end
    return data
end

function M.write(data)
    local ok, err = storage.write_agent_recovery(data)
    return ok, not ok and ("agent recovery: " .. tostring(err)) or nil
end

function M.same_process(expected)
    local actual, err = linux.process(expected.pid)
    if
        actual
        and actual.start == expected.start
        and actual.state ~= "Z"
        and actual.state ~= "X"
    then
        return actual
    end
    return nil, err
end

local function launch_info(logical, physical, track)
    local path = vim.api.nvim_get_runtime_file("lua/sess/terminal/runtime/report", false)[1]
    path = path and uv.fs_realpath(path)
    local root = uv.fs_realpath(storage.root())
    if not root or not path or vim.fn.executable(path) ~= 1 then
        return nil, "terminal recovery helper or session store is unavailable"
    end
    local wrappers
    if opts.get().integrations.tmux.agent_resume then
        wrappers = vim.fs.dirname(path) .. "/bin"
    end
    return {
        logical = logical,
        physical = physical,
        root = root,
        report = path,
        track = track,
        wrappers = wrappers,
    }
end

-- Seed the physical nonce before a shell can invoke any provider hook.
function M.prepare(owner, cwd)
    local host, host_err = M.host()
    if not host then
        return nil, host_err
    end
    local identity, identity_err = storage.session_identity(owner)
    if not identity then
        return nil, identity_err
    end
    local data, err = M.read()
    if not data then
        return nil, err
    end
    local id, id_err = tmux.allocate_id()
    if not id then
        return nil, id_err
    end
    local track = opts.get().integrations.tmux.restore_on_reboot
    if track and not M.path(cwd) then
        return nil, "cannot record the terminal working directory"
    end
    local info, info_err = launch_info(id, id, track)
    if not info then
        return nil, info_err
    end
    local socket = tmux.server_socket()
    if not M.path(socket) then
        return nil, "cannot establish an absolute tmux socket path"
    end
    data.entries[id] = {
        owner = owner,
        identity = identity,
        physical = id,
        host = host,
        socket = socket,
        state = "starting",
        cwd = track and cwd or nil,
        terminal = track and "pending" or nil,
    }
    local written, write_err = M.write(data)
    if not written then
        return nil, write_err
    end
    return info
end

-- A reservation that tmux never confirmed must not trigger another launch.
function M.confirm(pane)
    local data, err = M.read()
    if not data then
        return false, err
    end
    local entry = data.entries[pane.agent_terminal]
    if not entry or not M.matches_pane(entry, pane, pane.agent_terminal) then
        return false, "the terminal recovery record changed"
    end
    if entry.terminal == "pending" and pane.running then
        entry.terminal = "open"
        return M.write(data)
    end
    return true
end

function M.checkpoint(pane)
    if
        not pane.agent_terminal
        or not M.path(pane.cwd)
        or not opts.get().integrations.tmux.restore_on_reboot
    then
        return true
    end
    return storage.with_create_lock(function()
        local data, err = M.read()
        if not data then
            return false, err
        end
        local logical = pane.agent_terminal
        local entry = data.entries[logical]
        if
            not entry
            or entry.terminal ~= "open"
            or entry.cwd == pane.cwd
            or not M.matches_pane(entry, pane, logical)
        then
            return true
        end
        local live = tmux.resolve(pane)
        if not live or not live.running or live.cwd ~= pane.cwd then
            return true
        end
        entry.cwd = live.cwd
        return M.write(data)
    end)
end

function M.identity(entry)
    local actual, err = storage.session_identity(entry.owner)
    if not actual then
        return false, err
    end
    if not vim.deep_equal(actual, entry.identity) then
        return false, "the Sess session identity changed"
    end
    return true
end

function M.matches_pane(entry, pane, logical)
    return pane.owner == entry.owner
        and pane.id == entry.physical
        and pane.agent_terminal == logical
end

function M.matches_workload(entry, pane)
    local work = entry.workload
    return work
        and pane.pane == work.pane
        and pane.session == work.session
        and pane.window == work.window
        and pane.server == work.server.pid
        and (not pane.running or pane.pid == work.leader.pid and M.same_process(work.leader) ~= nil)
        and M.same_process(work.server) ~= nil
end

-- Use only the first JSONL line. Pi writes the header lazily on the first
-- message, so a missing file is a pending reference as long as it is active.
function M.pi_file(ref)
    local stat, err = uv.fs_stat(ref.path)
    if not stat or stat.type ~= "file" then
        return false, "Pi session file is unavailable: " .. (err or ref.path)
    end
    local fd, open_err = uv.fs_open(ref.path, uv.constants.O_NONBLOCK, 0)
    if not fd then
        return false, "cannot open Pi session file: " .. tostring(open_err)
    end
    local current = uv.fs_fstat(fd)
    local raw = current
        and current.type == "file"
        and current.dev == stat.dev
        and current.ino == stat.ino
        and uv.fs_read(fd, 65536, 0)
    uv.fs_close(fd)
    local first = raw and raw:match("^([^\n]+)\n")
    local ok, header = pcall(vim.json.decode, first or "")
    if not ok or type(header) ~= "table" or header.type ~= "session" or header.id ~= ref.id then
        return false, "Pi session file header does not match the saved conversation"
    end
    return true
end

local function lost(entry, host, include_server)
    if entry.host.machine ~= host.machine then
        return false, "agent recovery belongs to a different host"
    end
    if entry.host.boot ~= host.boot then
        return true
    end
    if entry.host.namespace ~= host.namespace then
        return false, "the original PID namespace is unavailable"
    end
    local work = entry.workload
    if not work then
        return false, "the original workload identity is unavailable"
    end
    local processes = { work.leader, work.agent }
    if include_server then
        processes[#processes + 1] = work.server
    end
    for _, identity in ipairs(processes) do
        local present, err = M.same_process(identity)
        if present or err then
            return false,
                err
                    or (
                        "original tmux server or workload still exists (PID "
                        .. identity.pid
                        .. ")"
                    )
        end
    end
    return linux.scan_jobs(work.leader, function()
        return false, "processes remain in the original terminal's Linux session"
    end)
end

local function resume_args(entry)
    local agent = entry.agent
    if vim.fn.isdirectory(agent.cwd) ~= 1 then
        return nil, "the saved provider directory is unavailable: " .. agent.cwd
    end
    if vim.fn.exepath(agent.provider) == "" then
        return nil, "provider executable is unavailable: " .. agent.provider
    end
    local ref = agent.reference
    if agent.provider == "claude" then
        return { agent.provider, "--resume", ref.id }
    elseif agent.provider == "codex" then
        return { agent.provider, "resume", ref.id }
    end
    local valid, err = M.pi_file(ref)
    if not valid then
        return nil, err
    end
    return { agent.provider, "--session", ref.path }
end

local function recovery_identity(entry)
    local valid, err = M.identity(entry)
    if not valid then
        return nil, err
    end
    if entry.socket ~= tmux.server_socket() then
        return nil, "select the original tmux socket to recover this terminal"
    end
    return true
end

local function eligible(entry, host, data)
    local valid, err = recovery_identity(entry)
    if not valid then
        return nil, err
    end
    local absent, absent_err = lost(entry, host, true)
    if not absent then
        return nil, absent_err
    end
    local competing = {}
    for _, other in pairs(data.entries) do
        if
            other ~= entry
            and other.agent
            and other.agent.provider == entry.agent.provider
            and other.agent.reference.id == entry.agent.reference.id
        then
            if
                other.state == "reserved"
                or other.state == "active" and not lost(other, host, true)
            then
                return nil, "the conversation is already claimed by another terminal"
            end
            if other.state == "active" then
                competing[#competing + 1] = other
            end
        end
    end
    local args, args_err = resume_args(entry)
    return args, args_err, competing
end

function M.list(owner, panes, diagnostics)
    if vim.uv.os_uname().sysname ~= "Linux" or not opts.get().integrations.tmux.agent_resume then
        return
    end
    local data, err = M.read()
    local host, host_err = M.host()
    if not data or not host then
        diagnostics[#diagnostics + 1] = "agent recovery: " .. (err or host_err)
        return
    end
    local by_id = {}
    local uncertain = #diagnostics > 0
    for _, pane in ipairs(panes) do
        by_id[pane.id] = pane
        if pane.agent_observer_failed then
            diagnostics[#diagnostics + 1] = "could not record agent completion for terminal "
                .. pane.id
        end
    end
    local ids = vim.tbl_keys(data.entries)
    table.sort(ids)
    for _, id in ipairs(ids) do
        local entry = data.entries[id]
        if entry.owner == owner then
            local pane = by_id[entry.physical]
            if pane and M.matches_pane(entry, pane, id) then
                if
                    entry.agent
                    and entry.socket == tmux.server_socket()
                    and vim.deep_equal(entry.host, host)
                    and (
                        M.matches_workload(entry, pane)
                        or entry.state == "reserved" and not entry.workload
                    )
                then
                    pane.agent = entry.agent
                    if entry.state == "reserved" then
                        pane.recovery_message =
                            "resume reserved, waiting for a verified provider report"
                    end
                end
            elseif entry.state == "active" or entry.state == "reserved" then
                local args, reason
                if entry.state == "reserved" then
                    reason = "prior resume is unconfirmed"
                elseif uncertain then
                    reason = "tmux ownership could not be established"
                else
                    args, reason = eligible(entry, host, data)
                end
                panes[#panes + 1] = {
                    id = id,
                    owner = owner,
                    agent = entry.agent,
                    recovery = args and "resume" or "blocked",
                    recovery_physical = entry.physical,
                    recovery_message = reason,
                }
            end
        end
    end
end

function M.resume(selection, automatic)
    if not opts.get().integrations.tmux.agent_resume then
        return nil, "agent recovery is disabled"
    end
    local data, err = M.read()
    if not data then
        return nil, err
    end
    local entry = data.entries[selection.id]
    if not entry or entry.owner ~= selection.owner then
        return nil, "the agent recovery record changed"
    end
    local panes, discover_err, diagnostics = tmux.discover(entry.owner, true)
    if not panes or #diagnostics > 0 then
        return nil, discover_err or table.concat(diagnostics, "; ")
    end
    local host, host_err = M.host()
    if not host then
        return nil, host_err
    end
    local valid, identity_err = recovery_identity(entry)
    if not valid then
        return nil, identity_err
    end
    for _, pane in ipairs(panes) do
        if M.matches_pane(entry, pane, selection.id) then
            if vim.deep_equal(host, entry.host) and M.matches_workload(entry, pane) then
                return pane
            end
            return nil, "the terminal exists but its recorded workload could not be verified"
        end
    end
    if
        entry.state ~= "active"
        or entry.physical ~= selection.recovery_physical
        or not vim.deep_equal(entry.agent, selection.agent)
    then
        return nil, "the agent recovery record changed or is already reserved"
    end
    local args, args_err, competing = eligible(entry, host, data)
    if not args then
        return nil, args_err
    end
    if automatic and #competing > 0 then
        return nil, "multiple terminals claim this conversation; select Resume in :Sess terms"
    end
    -- Retire other lost claims to this conversation in the same reservation.
    for _, other in ipairs(competing) do
        other.state = "superseded"
    end
    local physical, physical_err = tmux.allocate_id()
    if not physical then
        return nil, physical_err
    end
    local info, info_err = launch_info(selection.id, physical, entry.terminal ~= nil)
    if not info then
        return nil, info_err
    end
    entry.state, entry.physical, entry.host, entry.workload = "reserved", physical, host, nil
    entry.report_started = nil
    local written, write_err = M.write(data)
    if not written then
        return nil, write_err
    end
    if entry.agent.provider == "pi" then
        local readable, file_err = M.pi_file(entry.agent.reference)
        if not readable then
            return nil, "resume reserved; " .. file_err
        end
    end
    args[1] = info.wrappers .. "/" .. args[1]
    local pane, launch_err = tmux.resume(entry.owner, entry.agent.cwd, args, info)
    if not pane then
        return nil, "resume reserved; " .. launch_err
    end
    local server = linux.process(pane.server)
    local leader = pane.pid and linux.process(pane.pid)
    if
        not pane.running
        or not server
        or not leader
        or leader.parent ~= server.pid
        or leader.session ~= leader.pid
    then
        return nil,
            "resume reserved; the provider pane exited or its process identity is unavailable"
    end
    local process = { pid = leader.pid, start = leader.start }
    entry.workload = {
        server = { pid = server.pid, start = server.start },
        leader = process,
        agent = process,
        pane = pane.pane,
        session = pane.session,
        window = pane.window,
    }
    local recorded, record_err = M.write(data)
    if not recorded then
        return nil, "resume pane created; could not record its workload: " .. record_err
    end
    return pane
end

local function restore_shell(entry, logical, data, host)
    local valid, err = recovery_identity(entry)
    if not valid then
        return nil, err
    end
    local panes, discover_err, warnings = tmux.discover(entry.owner, true)
    if not panes or #warnings > 0 then
        return nil, discover_err or table.concat(warnings, "; ")
    end
    for _, pane in ipairs(panes) do
        if M.matches_pane(entry, pane, logical) then
            return pane
        end
    end
    if vim.fn.isdirectory(entry.cwd) ~= 1 then
        return nil, "the saved terminal directory is unavailable: " .. entry.cwd
    end
    local physical, physical_err = tmux.allocate_id()
    if not physical then
        return nil, physical_err
    end
    local info, info_err = launch_info(logical, physical, true)
    if not info then
        return nil, info_err
    end
    entry.physical, entry.host, entry.terminal = physical, host, "pending"
    entry.state = "starting"
    entry.workload, entry.agent, entry.report_started = nil, nil, nil
    local written, write_err = M.write(data)
    if not written then
        return nil, write_err
    end
    local pane, launch_err = tmux.create(entry.owner, entry.cwd, vim.o.shell, "", nil, info)
    if not pane then
        return nil, "shell restore reserved; " .. launch_err
    end
    local confirmed, confirm_err = M.confirm(pane)
    if not confirmed then
        return nil, "shell created; could not confirm restore: " .. confirm_err
    end
    return pane
end

function M.resume_after_reboot(owner, diagnostics)
    local config = opts.get().integrations.tmux
    local resume_agents = config.agent_resume and config.agent_resume_on_reboot
    if uv.os_uname().sysname ~= "Linux" or not (config.restore_on_reboot or resume_agents) then
        return
    end
    local ok, err, _, lock_diagnostic = storage.with_create_lock(function()
        local data, read_err = M.read()
        if not data then
            return false, read_err
        end
        local entries = data.entries
        if not next(entries) then
            return true
        end
        local host, host_err = M.host()
        if not host then
            return false, host_err
        end
        local ids = {}
        for id, entry in pairs(entries) do
            if
                entry.owner == owner
                and entry.host.machine == host.machine
                and entry.host.boot ~= host.boot
            then
                ids[#ids + 1] = id
            end
        end
        table.sort(ids)
        for _, id in ipairs(ids) do
            -- Resuming a contender may have changed other claims in the ledger.
            local latest, latest_err = M.read()
            if not latest then
                return false, latest_err
            end
            local entry = latest.entries[id]
            if
                entry
                and entry.owner == owner
                and entry.host.machine == host.machine
                and entry.host.boot ~= host.boot
            then
                local pane, resume_err
                if entry.state == "active" and resume_agents then
                    pane, resume_err = M.resume({
                        id = id,
                        owner = owner,
                        recovery_physical = entry.physical,
                        agent = entry.agent,
                    }, true)
                elseif
                    config.restore_on_reboot
                    and entry.terminal == "open"
                    and (entry.state ~= "active" or not config.agent_resume)
                    and entry.state ~= "reserved"
                then
                    pane, resume_err = restore_shell(entry, id, latest, host)
                end
                if not pane and resume_err then
                    local message = "could not auto-resume terminal " .. id .. ": " .. resume_err
                    diagnostics[#diagnostics + 1] = message
                end
            end
        end
        return true
    end)
    if not ok then
        diagnostics[#diagnostics + 1] = "agent recovery: " .. err
    end
    if lock_diagnostic then
        diagnostics[#diagnostics + 1] = lock_diagnostic
    end
end

-- Removing the nonce prevents every delayed report, including a first report.
-- This runs even if the feature was disabled after the terminal was created.
function M.invalidate(owner, pane, selection)
    if pane and not pane.agent_terminal then
        return true
    end
    local data, err = M.read()
    if not data then
        return false, err
    end
    local changed
    local deleting = not pane and not selection
    local socket = uv.getuid and tmux.server_socket()
    for id, entry in pairs(data.entries) do
        local selected = deleting
            or pane and M.matches_pane(entry, pane, id)
            or selection and id == selection.id
        if entry.owner == owner and selected then
            if entry.socket ~= socket and (not deleting or entry.state ~= "superseded") then
                local host = deleting and M.host()
                if not host or not lost(entry, host, true) then
                    return false,
                        "select the original tmux socket before removing the agent recovery record"
                end
            end
            if selection then
                if
                    entry.physical ~= selection.recovery_physical
                    or not vim.deep_equal(entry.agent, selection.agent)
                then
                    return false, "the agent recovery record changed"
                end
                local panes, discover_err, diagnostics = tmux.discover(owner, true)
                if not panes or #diagnostics > 0 then
                    return false, discover_err or table.concat(diagnostics, "; ")
                end
                for _, live in ipairs(panes) do
                    if M.matches_pane(entry, live, id) then
                        return false, "the terminal is now present; select it again to remove it"
                    end
                end
                local host, host_err = M.host()
                if not host then
                    return false, host_err
                end
                if
                    entry.host.machine ~= host.machine
                    or entry.host.boot == host.boot and entry.host.namespace ~= host.namespace
                then
                    return false,
                        "the agent recovery workload belongs to a different host or PID namespace"
                end
                if entry.workload then
                    local absent, absent_err = lost(entry, host, false)
                    if not absent then
                        return false, absent_err
                    end
                end
            end
            data.entries[id], changed = nil, true
        end
    end
    if changed then
        local written, write_err = M.write(data)
        return written, write_err, written
    end
    return true
end

return M
