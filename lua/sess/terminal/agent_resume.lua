local linux = require("sess.terminal.linux")
local opts = require("sess.api.opts")
local process_probe = require("sess.agent.process_probe")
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
        and (entry.program == nil or matches(entry.program, "^[a-z0-9][a-z0-9_.+-]*$", 64))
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

local function launch_info(logical, physical)
    local path = vim.api.nvim_get_runtime_file("lua/sess/terminal/runtime/report", false)[1]
    path = path and uv.fs_realpath(path)
    local root = uv.fs_realpath(storage.root())
    if not root or not path or vim.fn.executable(path) ~= 1 then
        return nil, "terminal recovery helper or session store is unavailable"
    end
    return {
        logical = logical,
        physical = physical,
        root = root,
        report = path,
    }
end

-- Reserve the terminal's identity before creating its tmux pane.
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
    if not M.path(cwd) then
        return nil, "cannot record the terminal working directory"
    end
    local info, info_err = launch_info(id, id)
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
        cwd = cwd,
        terminal = "pending",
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

local function restartable(program)
    return program and (providers[program] or opts.agent_program(program) ~= nil)
end

function M.observe(pane)
    if
        not pane.agent_terminal
        or not pane.running
        or not opts.get().integrations.tmux.restore_on_reboot
    then
        return nil
    end
    local program, _, checked = process_probe.foreground_agent(pane.pid)
    return {
        cwd = M.path(pane.cwd) and pane.cwd or nil,
        -- An indeterminate sample must not erase the last verified observation.
        checked = checked,
        program = restartable(program) and program or nil,
    }
end

function M.checkpoint(pane, sample)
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
            or entry.agent
            or not M.matches_pane(entry, pane, logical)
        then
            return true, nil, sample
        end
        local live = tmux.resolve(pane)
        local current_sample = live and M.observe(live)
        if not current_sample then
            return true
        end
        local cwd = current_sample.cwd or entry.cwd
        local program = entry.program
        if current_sample.checked then
            program = current_sample.program
        end
        if cwd == entry.cwd and program == entry.program then
            return true, nil, current_sample
        end
        local host, host_err = M.host()
        if
            not host
            or not vim.deep_equal(host, entry.host)
            or entry.socket ~= tmux.server_socket()
        then
            return false, host_err or "the terminal recovery host or socket changed"
        end
        local valid, identity_err = M.identity(entry)
        if not valid then
            return false, identity_err
        end
        entry.cwd, entry.program = cwd, program
        local written, write_err = M.write(data)
        return written, write_err, current_sample
    end)
end

function M.identity(entry)
    local actual, err = storage.session_identity(entry.owner)
    if not actual then
        return nil, err
    end
    local expected = entry.identity
    if not vim.deep_equal(expected, { dev = expected.dev, ino = expected.ino }) then
        return nil, "the saved Sess session identity has unexpected fields"
    end
    if actual.dev ~= expected.dev then
        -- Device numbers can change across boots even on the same filesystem.
        return nil, "the Sess session device changed"
    end
    if actual.ino ~= expected.ino then
        return false, "the Sess session identity changed"
    end
    return true
end

function M.matches_pane(entry, pane, logical)
    return pane.owner == entry.owner
        and pane.id == entry.physical
        and pane.agent_terminal == logical
end

local function original_workload_lost(entry, host)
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
    for _, identity in ipairs({ work.leader, work.agent, work.server }) do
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

local function agent_executable(program)
    if not restartable(program) then
        return
    end
    -- Search only absolute PATH entries, never relative to the restored cwd.
    for dir in (vim.env.PATH or ""):gmatch("[^:]+") do
        if M.path(dir) then
            local executable = dir .. "/" .. program
            local stat = uv.fs_stat(executable)
            if stat and stat.type == "file" and vim.fn.executable(executable) == 1 then
                return executable
            end
        end
    end
end

local function restore_terminal(entry, logical, data, host, diagnostics)
    local valid, err = M.identity(entry)
    if valid == false then
        -- A verified mismatch belongs to a previous session, not this one.
        -- Keep the record without reporting it as a restore failure.
        return nil
    end
    if not valid then
        return nil, err
    end
    if entry.socket ~= tmux.server_socket() then
        return nil, "select the original tmux socket to recover this terminal"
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
    local info, info_err = launch_info(logical, physical)
    if not info then
        return nil, info_err
    end
    local program = entry.program
    local executable = agent_executable(program)
    info.executable = executable
    entry.physical, entry.host, entry.terminal = physical, host, "pending"
    entry.state = "starting"
    entry.workload, entry.agent, entry.report_started, entry.program = nil, nil, nil, nil
    local written, write_err = M.write(data)
    if not written then
        return nil, write_err
    end
    local pane, launch_err = tmux.create(entry.owner, entry.cwd, vim.o.shell, "", nil, info)
    if not pane then
        local reason = (executable and "agent" or "shell") .. " restore reserved; " .. launch_err
        -- An uncertain create must not fall back by launching a second pane.
        return nil, reason, (reason:gsub(physical, "<new terminal ID>"))
    end
    local confirmed, confirm_err = M.confirm(pane)
    if not confirmed then
        return nil, "terminal created; could not confirm restore: " .. confirm_err
    end
    if program and not executable then
        diagnostics[#diagnostics + 1] = "restored terminal "
            .. logical
            .. " as a shell: agent "
            .. program
            .. " is not configured or executable"
    end
    return pane
end

function M.resume_after_reboot(owner, diagnostics)
    if uv.os_uname().sysname ~= "Linux" or not opts.get().integrations.tmux.restore_on_reboot then
        return
    end
    local failure_order, failures = {}, {}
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
        local function should_restore(entry)
            return entry
                and entry.owner == owner
                and entry.host.machine == host.machine
                and entry.host.boot ~= host.boot
                and entry.terminal == "open"
                -- Leave legacy conversation records intact; do not relaunch them.
                and not entry.agent
                and entry.state ~= "reserved"
                and entry.state ~= "superseded"
        end
        local ids = {}
        for id, entry in pairs(entries) do
            if should_restore(entry) then
                ids[#ids + 1] = id
            end
        end
        table.sort(ids)
        for _, id in ipairs(ids) do
            -- Do not carry an unsuccessful reservation write into the next restore.
            local latest, latest_err = M.read()
            if not latest then
                return false, latest_err
            end
            local entry = latest.entries[id]
            if should_restore(entry) then
                local pane, restore_err, cause =
                    restore_terminal(entry, id, latest, host, diagnostics)
                if not pane and restore_err then
                    cause = cause or restore_err
                    local group = failures[cause]
                    if group then
                        group.count = group.count + 1
                    else
                        failures[cause] = { id = id, reason = restore_err, count = 1 }
                        failure_order[#failure_order + 1] = cause
                    end
                end
            end
        end
        return true
    end)
    for _, cause in ipairs(failure_order) do
        local group = failures[cause]
        if group.count == 1 then
            diagnostics[#diagnostics + 1] = "could not restore terminal "
                .. group.id
                .. ": "
                .. group.reason
        else
            diagnostics[#diagnostics + 1] = "could not restore "
                .. group.count
                .. " terminals: "
                .. cause
        end
    end
    if not ok then
        diagnostics[#diagnostics + 1] = "agent recovery: " .. err
    end
    if lock_diagnostic then
        diagnostics[#diagnostics + 1] = lock_diagnostic
    end
end

-- A stopped terminal must not return after reboot, even if restore is now off.
function M.invalidate(owner, pane)
    if pane and not pane.agent_terminal then
        return true
    end
    local data, err = M.read()
    if not data then
        return false, err
    end
    local changed
    local deleting = not pane
    local socket = uv.getuid and tmux.server_socket()
    for id, entry in pairs(data.entries) do
        local selected = deleting or M.matches_pane(entry, pane, id)
        if entry.owner == owner and selected then
            if entry.socket ~= socket and (not deleting or entry.state ~= "superseded") then
                local host = deleting and M.host()
                if not host or not original_workload_lost(entry, host) then
                    return false,
                        "select the original tmux socket before removing the agent recovery record"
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
