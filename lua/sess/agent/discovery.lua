local state = require("sess.state")
local default_process = require("sess.agent.process_probe")
local default_terminal = require("sess.agent.terminal_probe")
local default_status = require("sess.agent.status")
local manifests = require("sess.agent.manifests")
local program_status = require("sess.agent.program_status")
local log = require("sess.log")
local scope = require("sess.lifecycle.operation_scope")
local terminal_views = require("sess.terminal.views")
local attention = require("sess.agent.attention")

local M = {}
local editor_focused = true
local visits_suspended = 0

local function can_visit()
    return editor_focused and visits_suspended == 0 and not scope.is_busy()
end

local function is_focused(bufnr)
    return can_visit() and vim.api.nvim_get_current_buf() == bufnr
end

-- A reveal can temporarily enter a window and then fail (e.g. a history
-- view that cannot resume). Only count it after the editor confirms success.
function M._without_visits(callback, ...)
    visits_suspended = visits_suspended + 1
    local result = vim.F.pack_len(pcall(callback, ...))
    visits_suspended = visits_suspended - 1
    if not result[1] then
        error(result[2], 0)
    end
    return select(2, vim.F.unpack_len(result))
end

local function emit(pattern, data)
    vim.schedule(function()
        local ok, err = pcall(vim.api.nvim_exec_autocmds, "User", {
            pattern = pattern,
            modeline = false,
            data = data,
        })
        if not ok then
            log.warn(pattern .. ": " .. tostring(err))
        end
    end)
end

local function session_buffers(session_id, registered_buffers)
    local result, seen = {}, {}
    local function add(bufnr)
        bufnr = terminal_views.live_buffer(bufnr)
        if not seen[bufnr] then
            seen[bufnr] = true
            result[#result + 1] = bufnr
        end
    end

    if state.is_current_session(session_id) then
        -- Include hidden, listed terminals. Session switches unlist parked buffers.
        for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
            local options = vim.bo[bufnr]
            if options.buftype == "terminal" and options.buflisted then
                add(bufnr)
            end
        end
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            local ok, bufnr = pcall(vim.api.nvim_win_get_buf, win)
            if ok then
                add(bufnr)
            end
        end
    end
    for _, bufnr in ipairs(state.get_view_buffers(session_id)) do
        add(bufnr)
    end
    local registered_only = {}
    for bufnr in pairs(registered_buffers or {}) do
        if not seen[bufnr] then
            -- Explicit registrations may target unlisted terminals that are
            -- not otherwise part of automatic discovery for this session.
            registered_only[bufnr] = true
            result[#result + 1] = bufnr
        end
    end
    table.sort(result)
    return result, registered_only
end

local function now_ms()
    local uv = vim.uv or vim.loop
    if uv and uv.hrtime then
        return uv.hrtime() / 1000000
    end
    return os.clock() * 1000
end

-- A live shell can change agents, and an external tmux pane can change its
-- title, without changing the Neovim job or buffer. Share probes within a
-- short window while allowing the next background polls to see those changes.
local IDENTITY_CACHE_TTL = 250
local MAX_DIAGNOSTIC_LENGTH = 240
local MAX_SNAPSHOT_LINES = 200
local MAX_SNAPSHOT_LINE_LENGTH = 1000
local MAX_SNAPSHOT_TOTAL_BYTES = 65536
local MAX_OBSERVATION_DIAGNOSTICS = 64
local MAX_OBSERVATION_EVIDENCE = 32
local MAX_OBSERVATION_EVIDENCE_LENGTH = 240
local MAX_OBSERVATION_FIELD_LENGTH = 240
local MAX_IDENTITY_LENGTH = 4096

local function diagnostic(value)
    value = tostring(value or "unknown probe failure")
    if #value > MAX_DIAGNOSTIC_LENGTH then
        value = value:sub(1, MAX_DIAGNOSTIC_LENGTH)
    end
    return value
end

local function add_diagnostic(result, message)
    result = result or {}
    result[#result + 1] = diagnostic(message)
    return result
end

local function valid_terminal(bufnr)
    local ok, valid = pcall(vim.api.nvim_buf_is_valid, bufnr)
    if not ok or not valid or not vim.api.nvim_buf_is_loaded(bufnr) then
        return false
    end
    local type_ok, buftype = pcall(function()
        return vim.bo[bufnr].buftype
    end)
    return type_ok and buftype == "terminal"
end

local function call(probe, name, ...)
    if type(probe) ~= "table" or type(probe[name]) ~= "function" then
        return false, name .. " probe is unavailable"
    end
    local ok, value, extra, detail = pcall(probe[name], ...)
    if not ok then
        return false, value
    end
    return true, value, extra, detail
end

local function pane_key(pane)
    return pane
            and table.concat(
                { pane.server, pane.pane, pane.pid, pane.flag or "", pane.endpoint or "" },
                "|"
            )
        or nil
end

local function valid_pane(pane)
    return type(pane) == "table"
        and type(pane.server) == "number"
        and pane.server > 0
        and pane.server % 1 == 0
        and type(pane.pid) == "number"
        and pane.pid > 0
        and pane.pid % 1 == 0
        and type(pane.pane) == "string"
        and #pane.pane <= 16
        and pane.pane:match("^%%%d+$")
        and (
            pane.command == nil
            or (type(pane.command) == "string" and #pane.command <= MAX_IDENTITY_LENGTH)
        )
end

local snapshot_fields = {
    bottom_lines = "table",
    recent_lines = "table",
    current_prompt_lines = "table",
    before_current_prompt_lines = "table",
    top_lines = "table",
    bufnr = "number",
    changedtick = "number",
    osc_title = "string",
    complete = "boolean",
    error = "string",
}

local function validate_snapshot(value)
    if type(value) ~= "table" then
        return false, "terminal snapshot probe returned an invalid result"
    end
    for field, expected in pairs(snapshot_fields) do
        if value[field] ~= nil and type(value[field]) ~= expected then
            return false, "terminal snapshot " .. field .. " must be a " .. expected
        end
        if
            (field == "osc_title" or field == "error")
            and type(value[field]) == "string"
            and #value[field] > MAX_SNAPSHOT_LINE_LENGTH
        then
            return false, "terminal snapshot " .. field .. " is too long"
        end
    end
    if value.bufnr ~= nil and (value.bufnr % 1 ~= 0 or value.bufnr < 1) then
        return false, "terminal snapshot bufnr must be a positive integer"
    end
    if value.changedtick ~= nil and (value.changedtick % 1 ~= 0 or value.changedtick < 0) then
        return false, "terminal snapshot changedtick must be a non-negative integer"
    end
    if value.complete ~= true then
        return false, "terminal snapshot must explicitly be complete"
    end
    local total_bytes = 0
    for field, expected in pairs(snapshot_fields) do
        if expected == "table" and value[field] ~= nil then
            local count = 0
            for index, line in pairs(value[field]) do
                count = count + 1
                if count > MAX_SNAPSHOT_LINES then
                    return false, "terminal snapshot " .. field .. " has too many lines"
                end
                if
                    type(index) ~= "number"
                    or index % 1 ~= 0
                    or index < 1
                    or index > MAX_SNAPSHOT_LINES
                then
                    return false, "terminal snapshot " .. field .. " has an invalid line index"
                end
                if type(line) ~= "string" then
                    return false,
                        "terminal snapshot " .. field .. "[" .. index .. "] must be a string"
                end
                if #line > MAX_SNAPSHOT_LINE_LENGTH then
                    return false, "terminal snapshot " .. field .. "[" .. index .. "] is too long"
                end
                total_bytes = total_bytes + #line
                if total_bytes > MAX_SNAPSHOT_TOTAL_BYTES then
                    return false, "terminal snapshot is too large"
                end
            end
            if count ~= #value[field] then
                return false, "terminal snapshot " .. field .. " has an invalid line list"
            end
        end
    end
    return true
end

local observation_fields = {
    state = true,
    source = true,
    authority = true,
    rule_id = true,
    rule_priority = true,
    rule_region = true,
    manifest_id = true,
    manifest_version = true,
    evidence = true,
    skip_state_update = true,
    composer_visible = true,
    diagnostics = true,
    stale = true,
    probe_failed = true,
}

local function validate_observation(value)
    if type(value) ~= "table" or type(value.state) ~= "string" then
        return false, "status observation returned an invalid result"
    end
    for key in pairs(value) do
        if not observation_fields[key] then
            return false, "status observation contains an invalid field: " .. tostring(key)
        end
    end
    local valid_sources = { screen = true, fallback = true, unknown = true }
    local valid_authorities =
        { lifecycle = true, derived = true, retained = true, manual = true, none = true }
    for _, field in ipairs({ "source", "authority", "rule_id", "rule_region", "manifest_id" }) do
        if value[field] ~= nil then
            if type(value[field]) ~= "string" then
                return false, "status observation " .. field .. " must be a string"
            end
            if #value[field] == 0 or #value[field] > MAX_OBSERVATION_FIELD_LENGTH then
                return false, "status observation " .. field .. " is invalid or too long"
            end
            if field == "source" and not valid_sources[value[field]] then
                return false, "status observation source is unsupported"
            end
            if field == "authority" and not valid_authorities[value[field]] then
                return false, "status observation authority is unsupported"
            end
        end
    end
    if #value.state == 0 or #value.state > MAX_OBSERVATION_FIELD_LENGTH then
        return false, "status observation state is invalid or too long"
    end
    for _, field in ipairs({ "manifest_version", "rule_priority" }) do
        if value[field] ~= nil and (type(value[field]) ~= "number" or value[field] % 1 ~= 0) then
            return false, "status observation " .. field .. " must be an integer"
        end
    end
    for _, specification in ipairs({
        { "diagnostics", MAX_OBSERVATION_DIAGNOSTICS, MAX_DIAGNOSTIC_LENGTH },
        { "evidence", MAX_OBSERVATION_EVIDENCE, MAX_OBSERVATION_EVIDENCE_LENGTH },
    }) do
        local field, limit, length = specification[1], specification[2], specification[3]
        local values = value[field]
        if values ~= nil then
            if type(values) ~= "table" then
                return false, "status observation " .. field .. " must be a table"
            end
            local count, total_bytes = 0, 0
            for index, item in pairs(values) do
                count = count + 1
                if count > limit then
                    return false, "status observation " .. field .. " is too large"
                end
                if type(index) ~= "number" or index % 1 ~= 0 or index < 1 or index > limit then
                    return false, "status observation " .. field .. " has an invalid index"
                end
                if type(item) ~= "string" then
                    return false, "status observation " .. field .. " must contain strings"
                end
                if #item > length then
                    return false,
                        "status observation " .. field .. " contains a value that is too long"
                end
                total_bytes = total_bytes + #item
                if total_bytes > limit * length then
                    return false, "status observation " .. field .. " is too large"
                end
            end
            if count ~= #values then
                return false, "status observation " .. field .. " has an invalid list"
            end
        end
    end
    if value.skip_state_update ~= nil and type(value.skip_state_update) ~= "boolean" then
        return false, "status observation skip_state_update must be a boolean"
    end
    if value.composer_visible ~= nil and type(value.composer_visible) ~= "boolean" then
        return false, "status observation composer_visible must be a boolean"
    end
    if value.probe_failed ~= nil and type(value.probe_failed) ~= "boolean" then
        return false, "status observation probe_failed must be a boolean"
    end
    if value.stale ~= nil and type(value.stale) ~= "boolean" then
        return false, "status observation stale must be a boolean"
    end
    return true
end

local function copy_observation(value)
    if type(value) ~= "table" then
        return nil
    end
    local result = {}
    for key in pairs(observation_fields) do
        local item = value[key]
        if item ~= nil then
            result[key] = type(item) == "table" and vim.deepcopy(item) or item
        end
    end
    result.diagnostics = vim.deepcopy(value.diagnostics or {})
    return result
end

local function is_valid_observation(value)
    return type(value) == "table"
        and type(value.state) == "string"
        and value.state ~= "unknown"
        and value.source ~= "unknown"
        and value.probe_failed ~= true
end

local function is_screen_observation(value)
    return is_valid_observation(value)
        and value.rule_region ~= "osc_title"
        and (value.source == "screen" or value.source == "fallback")
end

local function fresh_integration(value, now)
    if type(value) ~= "table" then
        return nil, false
    end
    local state_value = value.state or value.status
    if
        type(state_value) ~= "string"
        or state_value == ""
        or #state_value > MAX_OBSERVATION_FIELD_LENGTH
    then
        return nil, false
    end
    -- `unknown` is useful as an identity/status diagnostic but cannot claim
    -- lifecycle authority over a usable screen observation.
    if state_value == "unknown" and value.manual ~= true then
        return copy_observation(value), false
    end

    if value.diagnostics ~= nil then
        if type(value.diagnostics) ~= "table" then
            return nil, false
        end
        local count = 0
        for index, message in pairs(value.diagnostics) do
            count = count + 1
            if
                count > MAX_OBSERVATION_DIAGNOSTICS
                or type(index) ~= "number"
                or index % 1 ~= 0
                or index < 1
                or index > MAX_OBSERVATION_DIAGNOSTICS
                or type(message) ~= "string"
                or #message > MAX_DIAGNOSTIC_LENGTH
            then
                return nil, false
            end
        end
        if count ~= #value.diagnostics then
            return nil, false
        end
    end

    if value.released == true then
        return value, false
    end
    local deadline = value.expires_at or value.fresh_until or value.deadline
    if deadline ~= nil and type(deadline) ~= "number" then
        return nil, false
    end
    if deadline and deadline <= now then
        return value, false
    end
    local result = copy_observation(value) or {}
    result.state = state_value
    result.source = "integration"
    -- Explicit legacy statuses remain supported, but only reports carrying
    -- source/sequence metadata are lifecycle-owned integration observations.
    local sequenced = type(value.source) == "string" and type(value.seq) == "number"
    result.authority = "lifecycle"
    if value.manual == true or not sequenced then
        result.authority = "manual"
    end
    result.stale = false
    result.diagnostics = result.diagnostics or {}
    return result, true
end

function M.new(probes)
    probes = probes or {}
    local process = probes.process or default_process
    local terminal = probes.terminal or default_terminal
    local status = probes.status or default_status
    local identity_cache = {}
    local status_cache = {}
    local terminal_runs = {}
    local tracker = probes.attention or attention.new({ clock = probes.clock })
    local attention_aliases, pane_screens = {}, {}
    local pane_runs, run_panes = {}, {}
    local focused_key
    local epoch = 0

    local function clear_pane_run(key)
        pane_screens[key] = nil
        local pane_id = run_panes[key]
        if pane_id and pane_runs[pane_id] == key then
            pane_runs[pane_id] = nil
        end
        run_panes[key] = nil
    end

    local function detach(bufnr, replacement)
        local key = attention_aliases[bufnr]
        if key and key ~= replacement then
            tracker.retire_alias(bufnr)
            if not tracker.project(key) then
                clear_pane_run(key)
            end
        end
        attention_aliases[bufnr] = replacement
    end

    local function forget_status(bufnr)
        status_cache[bufnr] = nil
        terminal_runs[bufnr] = nil
        detach(bufnr)
    end

    local function foreground_run(pid)
        if pid and type(process.foreground_agent) == "function" then
            local ok, agent, run = call(process, "foreground_agent", pid)
            if
                ok
                and type(agent) == "string"
                and agent ~= ""
                and #agent <= MAX_OBSERVATION_FIELD_LENGTH
                and type(run) == "string"
                and run ~= ""
                and #run <= MAX_IDENTITY_LENGTH
            then
                return agent, run
            end
        end
    end

    local function dismiss(bufnr, explicit)
        local current = terminal_runs[bufnr]
        local history = current and current.screen_history
        local previous = current and (history or current).last_screen
        local completed = previous and previous.state == "done"
        if completed then
            previous.state = "idle"
        end
        local cached = status_cache[bufnr]
        if
            cached
            and cached.value.state == "done"
            and (explicit or cached.value.source == "screen")
        then
            cached.value.state = "idle"
            completed = true
        end
        if explicit and current and current.native_state == "done" then
            local completion = current.shared_completion
            completed = completed
                or not (current.completion_seen or (completion and completion.dismissed))
            if completion then
                completion.dismissed = true
            end
            current.completion_seen = true
        end
        return completed == true
    end

    local function discover(bufnr, use_cache, target_validated)
        local identity_diagnostics = {}
        local identity_probe_failed = false
        local job_ok, job_id = call(terminal, "job_id", bufnr)
        if not job_ok then
            local job_error = job_id
            job_id = nil
            identity_probe_failed = true
            add_diagnostic(
                identity_diagnostics,
                "terminal job probe failed: " .. diagnostic(job_error)
            )
        end
        local name_ok, terminal_name = call(terminal, "name", bufnr)
        if not name_ok then
            terminal_name = nil
            identity_probe_failed = true
            add_diagnostic(identity_diagnostics, "terminal name probe failed")
        end

        if
            job_ok
            and job_id ~= nil
            and (type(job_id) ~= "number" or job_id % 1 ~= 0 or job_id < 1)
        then
            job_ok = false
            identity_probe_failed = true
            add_diagnostic(identity_diagnostics, "terminal job probe returned an invalid job id")
            job_id = nil
        end
        if
            name_ok
            and terminal_name ~= nil
            and (
                type(terminal_name) ~= "string"
                or #terminal_name == 0
                or #terminal_name > MAX_IDENTITY_LENGTH
            )
        then
            name_ok = false
            identity_probe_failed = true
            add_diagnostic(
                identity_diagnostics,
                "terminal name probe returned an invalid command identity"
            )
            terminal_name = nil
        end

        local workload
        if type(terminal.workload) == "function" then
            local ok, result = call(terminal, "workload", bufnr, job_id)
            if ok and (result == nil or result == false or valid_pane(result)) then
                workload = result
            else
                workload = false
                identity_probe_failed = true
                add_diagnostic(identity_diagnostics, "terminal workload probe failed")
            end
        end
        local managed_key = pane_key(workload)

        -- Target validity must be checked before identity/status cache reuse.
        -- Otherwise an exited job can expose a cached observation until the
        -- identity TTL expires.
        local alive = workload ~= false
        if alive and not target_validated and type(terminal.job_alive) == "function" then
            local ok, running = pcall(terminal.job_alive, bufnr)
            alive = ok and running == true
        end
        if not alive then
            identity_cache[bufnr] = nil
            forget_status(bufnr)
            local reason = workload == false and "persistent terminal workload is unavailable"
                or "terminal job is no longer running"
            return nil,
                {
                    job_id = job_id,
                    terminal_name = terminal_name,
                    unavailable = true,
                    probe_failed = identity_probe_failed,
                    diagnostics = add_diagnostic(identity_diagnostics, reason),
                },
                false
        end

        local cached = identity_cache[bufnr]
        -- A managed shell can start an agent without changing its pane or job identity.
        if
            use_cache
            and cached
            and (not workload or cached.agent)
            and not (cached.pane and cached.pane.client)
            and cached.job_id == job_id
            and cached.terminal_name == terminal_name
            and cached.managed_key == managed_key
            and (not workload or cached.pane.command == workload.command)
            and cached.expires_at > now_ms()
        then
            local foreground, run = foreground_run(cached.identity.pid)
            -- The same job can switch foreground agents without changing its
            -- terminal name or pane. The cached tree is only a fallback.
            if cached.foreground == foreground then
                if workload then
                    cached.pane_title = workload.title
                    cached.pane = workload
                end
                if cached.run ~= run then
                    forget_status(bufnr)
                end
                cached.run = run
                cached.had_run = run ~= nil or cached.had_run
                return cached.agent, cached, true
            end
        end

        -- A new job is a new identity, even when the terminal buffer was
        -- reused. Never carry screen observations across that boundary.
        if
            cached
            and (
                (job_ok and cached.job_id ~= job_id)
                or (name_ok and cached.terminal_name ~= terminal_name)
                or cached.managed_key ~= managed_key
            )
        then
            forget_status(bufnr)
        end

        local agent
        local identity_source = "unknown"
        local agent_ok, value, job_diagnostic, pane
        if workload then
            pane = workload
            agent_ok, value, job_diagnostic = call(process, "tree_agent", workload.pid)
        else
            agent_ok, value, job_diagnostic, pane =
                call(process, "job_agent", job_id, terminal.tmux_client)
            if agent_ok and pane ~= nil and not valid_pane(pane) then
                agent_ok, value, pane = false, "tmux client probe returned an invalid pane", nil
            end
        end
        local pid = pane and pane.pid
        if not pid and type(job_id) == "number" then
            local pid_ok, value = pcall(vim.fn.jobpid, job_id)
            if pid_ok and type(value) == "number" and value > 0 then
                pid = value
            end
        end
        local foreground, run = foreground_run(pid)
        if agent_ok then
            agent = value
            if job_diagnostic then
                identity_probe_failed = not (agent or foreground) or identity_probe_failed
                add_diagnostic(
                    identity_diagnostics,
                    "job identity probe incomplete: " .. diagnostic(job_diagnostic)
                )
            end
            if agent then
                identity_source = pane and "tmux-pane-process-tree" or "job-process-tree"
            end
        else
            identity_probe_failed = not foreground or identity_probe_failed
            add_diagnostic(identity_diagnostics, "job identity probe failed: " .. diagnostic(value))
        end
        if foreground and foreground ~= agent then
            agent = foreground
            identity_source = pane and "tmux-pane-foreground" or "job-foreground"
        end
        if not agent and not pane and terminal_name then
            local command_ok, command_agent, command_diagnostic =
                call(process, "command_agent", terminal_name)
            if command_ok then
                agent = command_agent
                if command_diagnostic then
                    identity_probe_failed = not agent or identity_probe_failed
                    add_diagnostic(identity_diagnostics, command_diagnostic)
                end
                if agent then
                    identity_source = "terminal-name"
                end
            else
                identity_probe_failed = true
                add_diagnostic(
                    identity_diagnostics,
                    "terminal command identity probe failed: " .. diagnostic(command_agent)
                )
            end
        end
        if
            agent ~= nil
            and (type(agent) ~= "string" or agent == "" or #agent > MAX_OBSERVATION_FIELD_LENGTH)
        then
            add_diagnostic(identity_diagnostics, "agent identity probe returned an invalid name")
            agent = nil
            identity_probe_failed = true
        end

        -- A transient identity failure must not make a known live terminal
        -- disappear. Do not retain an identity across an explicit job/name
        -- change, but keep the prior agent when the same target is still live.
        if
            not agent
            and identity_probe_failed
            and cached
            and cached.agent
            and cached.job_id == job_id
            and (not name_ok or cached.terminal_name == terminal_name)
            and cached.managed_key == managed_key
            and cached.pane_key == pane_key(pane)
        then
            agent = cached.agent
            identity_source = cached.identity and cached.identity.source or "unknown"
            add_diagnostic(
                identity_diagnostics,
                "retained previous agent identity after probe failure"
            )
        end

        local current_pane_key = pane_key(pane)
        if
            cached
            and (cached.pane_key ~= current_pane_key or cached.agent ~= agent or cached.run ~= run)
        then
            forget_status(bufnr)
        end
        local entry = {
            job_id = job_id,
            terminal_name = terminal_name,
            managed_key = managed_key,
            pane_key = current_pane_key,
            pane = pane,
            pane_title = pane and pane.title,
            agent = agent,
            foreground = foreground,
            run = run,
            had_run = run ~= nil
                or (
                    cached
                    and cached.job_id == job_id
                    and cached.pane_key == current_pane_key
                    and cached.had_run == true
                ),
            identity = {
                source = identity_source,
                command = pane and (pane.command or agent) or terminal_name or agent,
                pid = pid,
            },
            diagnostics = identity_diagnostics,
            probe_failed = identity_probe_failed,
            expires_at = now_ms() + IDENTITY_CACHE_TTL,
        }
        identity_cache[bufnr] = entry
        return agent, entry, false
    end

    local function attention_key(bufnr, identity, generation)
        if
            not identity
            or identity.unavailable
            or identity.probe_failed
            or not identity.job_id
            or not identity.run
            or not identity.foreground
        then
            return nil
        end
        if identity.pane then
            if generation then
                -- The pane ID is scoped to the verified server generation,
                -- not a Neovim buffer, client, socket alias or recycled PID.
                return vim.json.encode({
                    "tmux",
                    generation,
                    identity.pane.pane,
                    identity.run,
                    identity.foreground,
                })
            end
        else
            return vim.json.encode({
                "pty",
                bufnr,
                identity.job_id,
                identity.run,
                identity.foreground,
            })
        end
    end

    local function current_attention_key(bufnr)
        if not valid_terminal(bufnr) then
            return nil
        end
        local _, identity = discover(bufnr, false, false)
        local pane = identity and identity.pane
        local generation
        if pane then
            local server_ok, server = call(process, "generation", pane.server)
            local owner_ok, owner = call(process, "generation", pane.pid)
            if server_ok and owner_ok and type(server) == "string" and type(owner) == "string" then
                generation = server .. "|" .. owner
            end
        end
        return attention_key(bufnr, identity, generation)
    end

    local function mark_seen(key, token)
        if not tracker.mark_seen(key, token) then
            return false
        end
        if probes.on_seen then
            probes.on_seen()
        end
        return true
    end

    local function acknowledge(bufnr, explicit, key, token)
        if key then
            local selected = tracker.query(key, token)
            if
                attention_aliases[bufnr] ~= key
                or not token
                or not selected
                or selected.state ~= "done"
            then
                return false
            end
        else
            key = attention_aliases[bufnr]
            local current = key and tracker.query(key)
            token = current and current.attention_token
        end
        if not dismiss(bufnr, explicit) then
            return false
        end
        if token then
            tracker.mark_seen(key, token)
        end
        return true
    end

    local function update_focus(key)
        if focused_key ~= key then
            if focused_key then
                tracker.set_focused(focused_key, false)
            end
            focused_key = key
        end
        if key then
            local current = tracker.query(key)
            if current and current.seen == false then
                mark_seen(key, current.attention_token)
            end
            tracker.set_focused(key, true)
        end
    end

    local function visit(bufnr, successful_focus)
        local actual_focus = is_focused(bufnr)
        local successful_visit = successful_focus
            and not scope.is_busy()
            and vim.api.nvim_get_current_buf() == bufnr
        if not (actual_focus or successful_visit) or not valid_terminal(bufnr) then
            update_focus(nil)
            return false
        end
        local key = current_attention_key(bufnr)
        update_focus(actual_focus and key or nil)
        if key and successful_visit and not actual_focus then
            local current = tracker.query(key)
            if current and current.seen == false then
                mark_seen(key, current.attention_token)
            end
        end
        return dismiss(bufnr, false)
    end

    local function project(value, key)
        local fields = key and not value.stale and not value.probe_failed and tracker.query(key)
        value.attention_key = fields and fields.attention_key or nil
        value.attention_token = fields and fields.state == value.state and fields.attention_token
            or nil
        value.state_since = value.attention_token and fields.state_since or nil
        value.seen = nil
        if value.state == "done" then
            value.seen = not (value.attention_token and fields.seen == false)
        end
    end

    local function observe(bufnr, key, focused, current, value, ambiguous)
        if not key then
            return
        end
        detach(bufnr, key)
        local native = current.lane == current.native_source
        local previous = tracker.query(key)
        local observation = {
            alias = bufnr,
            source = (current.lane or "screen") .. ":" .. current.clears,
            state = value.state,
            revision = native and current.completion_revision or nil,
            focused = focused,
            stale = value.stale or value.probe_failed or ambiguous,
            ambiguous = ambiguous or value.rule_region == "osc_title" or value.source == "fallback",
        }
        local _, notice = tracker.observe(key, observation)
        if notice and probes.on_attention then
            probes.on_attention(key, notice, bufnr)
        elseif focused and previous and previous.seen == false then
            local selected = tracker.query(key, previous.attention_token)
            if selected and selected.seen and probes.on_seen then
                probes.on_seen()
            end
        end
    end

    local function snapshot(bufnr)
        if type(terminal.snapshot) == "function" then
            local ok, value = call(terminal, "snapshot", bufnr)
            if not ok then
                return nil, { "terminal snapshot probe failed: " .. diagnostic(value) }
            end
            local valid, validation_error = validate_snapshot(value)
            if not valid then
                return value, { validation_error }
            end
            if value.complete == false then
                local message = value.error and (": " .. diagnostic(value.error)) or ""
                return value, { "terminal snapshot incomplete" .. message }
            end
            return value, {}
        end

        -- Keep compatibility with injected probes implementing only the old
        -- flat-lines API. The built-in probe always supplies snapshot().
        local ok, lines = call(terminal, "lines", bufnr)
        if not ok then
            return nil, { "terminal lines probe failed: " .. diagnostic(lines) }
        end
        if type(lines) ~= "table" then
            return nil, { "terminal lines probe returned an invalid result" }
        end
        local total_bytes = 0
        local count = 0
        for index, line in pairs(lines) do
            count = count + 1
            if count > MAX_SNAPSHOT_LINES then
                return nil, { "terminal lines probe returned too many lines" }
            end
            if
                type(index) ~= "number"
                or index % 1 ~= 0
                or index < 1
                or index > MAX_SNAPSHOT_LINES
            then
                return nil, { "terminal lines probe returned an invalid line index" }
            end
            if type(line) ~= "string" then
                return nil, { "terminal lines probe line " .. index .. " must be a string" }
            end
            if #line > MAX_SNAPSHOT_LINE_LENGTH then
                return nil, { "terminal lines probe returned an overlong line" }
            end
            total_bytes = total_bytes + #line
            if total_bytes > MAX_SNAPSHOT_TOTAL_BYTES then
                return nil, { "terminal lines probe returned too much data" }
            end
        end
        if count ~= #lines then
            return nil, { "terminal lines probe returned an invalid line list" }
        end
        return {
            bufnr = bufnr,
            changedtick = nil,
            bottom_lines = lines,
            recent_lines = lines,
            current_prompt_lines = lines,
            top_lines = lines,
            complete = true,
        }, {}
    end

    local function screen_observation(name, screen, probe_diagnostics)
        if #probe_diagnostics > 0 then
            return nil
        end
        -- A configured OSC reporter need not have a screen manifest.
        if
            status == default_status
            and not manifests[name]
            and require("sess.api.opts").agent_program(name)
        then
            return nil
        end
        local observe = status.observe
        if type(observe) == "function" then
            local ok, result = pcall(observe, { name = name, screen = screen })
            if not ok then
                return nil, { "status observation failed: " .. diagnostic(result) }
            end
            local valid, validation_error = validate_observation(result)
            if not valid then
                return nil, { validation_error }
            end

            return result, {}
        end

        local lines = screen and (screen.bottom_lines or screen.recent_lines)
        local ok, result = pcall(status.classify, lines, name)
        if not ok or type(result) ~= "string" then
            return nil, { "status classifier failed: " .. diagnostic(result) }
        end
        return {
            state = result,
            source = result == "unknown" and "unknown" or "screen",
            diagnostics = {},
        }, {}
    end

    local function arbitrate(screen_result, probe_diagnostics, options, current, revision, native)
        local integration, integration_fresh =
            fresh_integration(options and options.integration, now_ms())
        local lane = integration_fresh and "integration"
            or (native and current.native_source or "screen")
        if current.lane ~= lane then
            current.lane_epoch = (current.lane_epoch or 0) + 1
            current.lane = lane
            if current.last_screen and current.last_screen.state == "done" then
                current.last_screen = nil
            end
            current.work = nil
        end
        local previous = current.last_screen
        local result = screen_result and copy_observation(screen_result) or nil
        local observation_failed = #probe_diagnostics > 0
            or (result and result.probe_failed == true)
            or false
        local diagnostics = {}
        for _, message in ipairs(probe_diagnostics or {}) do
            diagnostics[#diagnostics + 1] = message
        end
        if result and result.source == "unknown" and #(result.diagnostics or {}) > 0 then
            observation_failed = true
        end
        if result then
            for _, message in ipairs(result.diagnostics or {}) do
                diagnostics[#diagnostics + 1] = message
            end
        end
        local authoritative
        if integration_fresh then
            authoritative = integration
        elseif native then
            authoritative = {
                state = native == "error" and "unknown" or native,
                source = current.native_source,
                authority = "lifecycle",
            }
            if native == "error" then
                diagnostics[#diagnostics + 1] = "terminal program reported an error"
            elseif native == "done" and current.completion_seen then
                authoritative.state = "idle"
            end
        end
        if authoritative then
            if integration_fresh and native then
                authoritative.note = "explicit integration supersedes "
                    .. current.native_source
                    .. " status"
            end
            if
                authoritative.authority == "lifecycle"
                and authoritative.state ~= "blocked"
                and not observation_failed
                and result
                and result.source == "screen"
                and not result.stale
                and not result.skip_state_update
                and result.state == "blocked"
                and (result.rule_priority or 0) >= 100
                and (
                    result.rule_region == "current_prompt"
                    or (result.manifest_id == "codex" and result.rule_id == "approval-footer")
                )
            then
                result.authority = "derived"
                result.diagnostics = diagnostics
                diagnostics[#diagnostics + 1] = "high-confidence screen blocker overrides "
                    .. authoritative.source
                    .. " status"
                return result
            end
            authoritative.diagnostics = diagnostics
            return authoritative
        end

        -- A result explicitly marked as failed is not usable even when it
        -- contains a state. Treat it like a failed snapshot so it cannot
        -- become the last-good observation or a successful cache entry.
        if observation_failed then
            result = nil
            current.work = nil
        end

        if result and result.skip_state_update then
            if previous and is_valid_observation(previous) then
                local retained = copy_observation(previous)
                retained.source = "stale"
                retained.authority = "retained"
                retained.stale = true
                retained.probe_failed = true
                retained.diagnostics = diagnostics
                retained.diagnostics[#retained.diagnostics + 1] =
                    "screen observation skipped state update"
                return retained
            end
            return {
                state = "unknown",
                source = "unknown",
                authority = "none",
                stale = true,
                probe_failed = true,
                diagnostics = { "screen observation skipped state update; no prior status" },
            }
        end

        if result and is_valid_observation(result) then
            local actual_screen = result.source == "screen"
                and result.rule_region ~= "osc_title"
                and not result.stale
            local guarded = result.manifest_id == "pi" or result.manifest_id == "codex"
            local work = current.work
            if actual_screen and result.state == "idle" then
                local retains_completion = previous
                    and previous.state == "done"
                    and previous.manifest_id == result.manifest_id
                local completed_work = work
                    and revision ~= nil
                    and revision ~= work.revision
                    and (not guarded or (result.composer_visible and not work.composer_visible))
                if retains_completion or completed_work then
                    result.state = "done"
                end
            end
            if actual_screen and result.state == "working" then
                current.work = {
                    revision = revision,
                    composer_visible = result.composer_visible or (work and work.composer_visible),
                }
            elseif guarded and work and result.state == "idle" then
                -- A quiet editor does not prove completion. Keep the work
                -- evidence and leave Pi's idle estimate unchanged.
                if result.manifest_id == "codex" then
                    result.state = "unknown"
                end
                result.note = "screen cannot distinguish a quiet wait from completion"
            elseif
                not (
                    guarded
                    and work
                    and (
                        result.state == "working"
                        or (result.state == "blocked" and work.composer_visible)
                    )
                )
            then
                -- An approval can temporarily hide the editor without settling the work.
                current.work = nil
            end
            result.authority = result.authority or "derived"
            result.diagnostics = diagnostics
            if integration then
                result.diagnostics[#result.diagnostics + 1] =
                    "integration status is stale; screen observation used"
            end
            return result
        end
        -- An inconclusive screen during a guarded run is not proof of idleness.
        if
            observation_failed or not (current.classifier == "pi" or current.classifier == "codex")
        then
            current.work = nil
        end

        if integration then
            diagnostics[#diagnostics + 1] = "integration status is stale; it was not retained"
        end

        -- A complete snapshot with no matching rule is a trustworthy
        -- unknown/default result and must not be hidden by an old status.
        -- Retention is only for an actual probe/observation failure.
        if previous and is_valid_observation(previous) and observation_failed then
            local retained = copy_observation(previous)
            retained.source = "stale"
            retained.authority = "retained"
            retained.stale = true
            retained.probe_failed = true
            retained.diagnostics = diagnostics
            retained.diagnostics[#retained.diagnostics + 1] =
                "retained previous status after probe failure"
            return retained
        end

        local unknown = result or { state = "unknown", source = "unknown" }
        unknown.state = type(unknown.state) == "string" and unknown.state or "unknown"
        unknown.source = unknown.source or "unknown"
        -- A conservative manifest fallback is still a derived observation,
        -- even when its explicitly configured default state is `unknown`.
        -- Only an observation with no source has no authority.
        if unknown.source == "unknown" then
            unknown.authority = "none"
        elseif not unknown.authority then
            unknown.authority = "derived"
        end
        unknown.probe_failed = observation_failed
        unknown.diagnostics = diagnostics
        if observation_failed and #diagnostics == 0 then
            diagnostics[1] = "status observation unavailable"
        end
        return unknown
    end

    local function changedtick(bufnr)
        if type(terminal.changedtick) ~= "function" then
            return nil, {}
        end
        local ok, value, title = call(terminal, "changedtick", bufnr)
        if not ok then
            return nil, { "terminal changedtick probe failed: " .. diagnostic(value) }
        end
        if type(value) ~= "number" or value ~= value or value % 1 ~= 0 or value < 0 then
            return nil, { "terminal changedtick probe returned an invalid revision" }
        end
        return value, {}, title
    end

    local function run_status(bufnr, name, identity, sample, verified_key)
        local job = identity and identity.job_id
        local pane = identity and identity.pane_key
        local run = identity and identity.run
        -- Registered names select a screen classifier. Native state and
        -- completion acknowledgements belong to the verified process run.
        local agent = identity and identity.agent or name
        local current = terminal_runs[bufnr]
        local generation = sample and sample.generation
        local same_run = current
            and current.job == job
            and current.pane == pane
            and current.run == run
            and current.agent == agent
            and (not sample or current.generation == generation)
        -- No new sample is available to arbitrate. Keep the prior run history
        -- so recovery cannot turn an already acknowledged completion into a new one.
        if pane and not sample and same_run then
            current.shared_completion = nil
            return current
        end
        local program
        if pane and sample then
            program = {
                state = sample.trusted and sample.native or nil,
                clears = sample.clears,
                completion_revision = sample.completion_revision,
                shared_completion = verified_key and sample.trusted and sample.completion or nil,
                run_key = sample.run_key,
                diagnostic = sample.native_diagnostic,
            }
        elseif not pane and terminal == default_terminal and process == default_process then
            local foreground = identity and identity.foreground
            program = program_status.direct_status(bufnr, job, foreground, run)
            if program then
                program.run_key = table.concat({ "pty", bufnr, job, run, foreground }, "|")
            elseif run and program_status.supports(foreground) then
                program = { diagnostic = "no terminal program report for the verified run" }
            end
        end
        local native = program and program.state
        local clears = program and program.clears or 0
        local completion_revision = program and program.completion_revision
        if not same_run or current.clears ~= clears then
            epoch = epoch + 1
            current = {
                job = job,
                pane = pane,
                run = run,
                agent = agent,
                clears = clears,
                generation = generation,
                epoch = epoch,
            }
            terminal_runs[bufnr] = current
            status_cache[bufnr] = nil
        end
        if current.completion_revision ~= completion_revision then
            current.completion_seen = false
            current.completion_revision = completion_revision
            status_cache[bufnr] = nil
        end
        if current.native_state ~= native then
            if pane then
                current.completion_seen = false
            end
            current.native_state = native
            status_cache[bufnr] = nil
            if native then
                current.last_screen = nil
            end
        end
        local shared_completion = program and program.shared_completion
        if
            shared_completion
            and shared_completion.dismissed ~= (current.completion_seen == true)
        then
            current.completion_seen = shared_completion.dismissed
            status_cache[bufnr] = nil
        end
        current.shared_completion = shared_completion
        local native_diagnostic = program and program.diagnostic
        if current.native_diagnostic ~= native_diagnostic then
            current.native_diagnostic = native_diagnostic
            status_cache[bufnr] = nil
        end
        current.native_run_key = program and program.run_key
        current.native_source = pane and "tmux-program-status" or "terminal-osc"
        return current
    end

    local function classify(bufnr, name, identity, use_cache, options)
        local pane = identity and identity.pane
        local run = identity and identity.run
        local sample, tick, tick_diagnostics, title
        local live_pane = pane and pane.endpoint and type(terminal.pane_sample) == "function"
        if live_pane then
            local ok, value = call(
                terminal,
                "pane_sample",
                pane,
                run,
                identity.foreground,
                options and options.fresh
            )
            sample = ok and value or nil
            tick = sample and sample.revision
            title = sample and sample.title
            tick_diagnostics = sample and {} or { "live tmux pane capture unavailable" }
        else
            tick, tick_diagnostics, title = changedtick(bufnr)
        end
        local pane_title = identity and identity.pane_title
        if type(pane_title) ~= "string" or #pane_title > MAX_SNAPSHOT_LINE_LENGTH then
            pane_title = nil
        end
        if not live_pane then
            title = pane_title or title
        end
        local job_id = identity and identity.job_id
        local generation = sample and sample.verified_generation
        local key = attention_key(bufnr, identity, generation)
        local current = run_status(bufnr, name, identity, sample, key)
        if generation and identity and not identity.probe_failed then
            -- The slot identifies which aliases to retire on a replacement.
            -- Only the generation-bearing key above identifies the live run.
            local pane_id = vim.json.encode({ pane.server, pane.pane })
            local past = pane_runs[pane_id]
            if past and past ~= key then
                -- Every client of this pane has now left the old foreground
                -- run, not just the client which happened to sample it first.
                tracker.retire(past)
                clear_pane_run(past)
            end
            if key then
                pane_runs[pane_id], run_panes[key] = key, pane_id
            end
        end
        -- A transient pane capture failure suspends, rather than replaying,
        -- the previous transition if the verified foreground still matches.
        local prior_key = attention_aliases[bufnr]
        local unresolved = not key and prior_key and identity and identity.run
        if key or not unresolved then
            detach(bufnr, key)
        end
        local allow_dismissal = not options or options.observe_focus ~= false
        local focused = false
        if can_visit() then
            local live_buf = vim.api.nvim_get_current_buf()
            focused = live_buf == bufnr
                or (pane and key ~= nil and key == current_attention_key(live_buf))
            if key and not focused and focused_key == key then
                update_focus(nil)
            end
        end

        -- Two clients of the same pane share screen work/completion evidence
        -- as well as attention; a second client might first see a quiet grid.
        local history = current
        if
            pane
            and key
            and name == identity.foreground
            and not (options and options.integration)
        then
            history = pane_screens[key]
            if not history then
                history = { clears = current.clears }
                pane_screens[key] = history
            elseif history.clears ~= current.clears then
                history = { clears = current.clears }
                pane_screens[key] = history
            end
            history.native_source = current.native_source
            history.completion_seen = current.completion_seen
        end
        if unresolved and current.screen_history then
            -- Capture failure can retain a last-good status for display, but
            -- must not alter another live alias's inference history.
            history = vim.deepcopy(current.screen_history)
        else
            current.screen_history = history ~= current and history or nil
        end
        if history.classifier ~= name then
            history.classifier = name
            history.last_screen = nil
            history.work = nil
        end
        local cached = status_cache[bufnr]
        if
            use_cache
            and not (options and options.integration)
            and tick ~= nil
            and cached
            and cached.name == name
            and cached.job_id == job_id
            and cached.changedtick == tick
            and cached.title == title
            and cached.attention_key == key
            and cached.history == history
            and (
                not cached.value.attention_token or tracker.query(key, cached.value.attention_token)
            )
        then
            local value = cached.value
            if focused and key then
                update_focus(key)
            end
            if focused and allow_dismissal then
                dismiss(bufnr, false)
            elseif
                history.last_screen
                and history.last_screen.state == "idle"
                and value.source == "screen"
                and value.state == "done"
            then
                value.state = "idle"
            end
            project(value, key)
            return value, cached.screen, true
        end

        local screen, snapshot_diagnostics
        if live_pane then
            snapshot_diagnostics = {}
            if sample then
                local ok, value = call(terminal, "pane_snapshot", bufnr, sample)
                local valid, err = validate_snapshot(value)
                if ok and valid then
                    screen = value
                else
                    snapshot_diagnostics[1] = ok and err or "live tmux screen normalization failed"
                end
            end
        else
            screen, snapshot_diagnostics = snapshot(bufnr)
        end
        if not live_pane and pane_title and #snapshot_diagnostics == 0 then
            screen = vim.tbl_extend("force", screen, { osc_title = pane_title })
        end
        local probe_diagnostics = {}
        for _, message in ipairs(tick_diagnostics) do
            probe_diagnostics[#probe_diagnostics + 1] = message
        end
        for _, message in ipairs(snapshot_diagnostics) do
            probe_diagnostics[#probe_diagnostics + 1] = message
        end
        local screen_result, status_diagnostics =
            screen_observation(name, screen, probe_diagnostics)
        for _, message in ipairs(status_diagnostics or {}) do
            probe_diagnostics[#probe_diagnostics + 1] = message
        end
        local revision = tick
            or (
                #probe_diagnostics == 0
                and screen
                and table.concat(screen.bottom_lines or {}, "\n")
            )
        local native = (not live_pane or sample) and current.native_state or nil
        local value =
            arbitrate(screen_result, probe_diagnostics, options, history, revision, native)
        if current.lane ~= history.lane then
            current.lane_epoch = (current.lane_epoch or 0) + 1
            current.lane = history.lane
        end
        local native_lane = current.lane == current.native_source
        value.status_epoch = current.epoch
        value.completion = {
            epoch = current.lane_epoch,
            run = native_lane and current.native_run_key or nil,
            -- Keep the underlying revision even if a dialog masks its state.
            revision = native_lane and current.completion_revision or nil,
        }
        -- Observe the completion before the existing focused-screen
        -- dismissal. Native status is never dismissed merely by visiting.
        -- A registration's override or another manifest is not evidence
        -- about the shared foreground run. It should not reset other clients.
        local view_only = current.lane == "integration"
            or (key and value.source == "screen" and name ~= identity.foreground)
        if view_only then
            detach(bufnr)
            key = nil
        else
            observe(bufnr, key or (unresolved and prior_key), focused, current, value, not key)
        end
        if focused and key then
            update_focus(key)
        end
        if
            focused
            and allow_dismissal
            and value.state == "done"
            and (value.source == "screen" or value.source == "stale")
        then
            dismiss(bufnr, false)
            value.state = "idle"
        end
        project(value, key)

        -- Integration observations are authoritative for this call only. They
        -- must never become the last-good screen observation, since doing so
        -- would make a later failed screen probe report integration state as
        -- stale screen data.
        if is_screen_observation(value) and not value.stale and not value.skip_state_update then
            history.last_screen = copy_observation(value)
        elseif
            screen_result
            and not screen_result.skip_state_update
            and not value.probe_failed
            and value.source ~= "integration"
        then
            history.last_screen = nil
        end
        local screen_summary = {
            changedtick = type(screen) == "table" and screen.changedtick or tick,
            line_count = type(screen) == "table"
                    and type(screen.recent_lines) == "table"
                    and #screen.recent_lines
                or 0,
            complete = type(screen) == "table"
                and screen.complete == true
                and #snapshot_diagnostics == 0,
            error = type(screen) == "table" and screen.error or nil,
        }
        local effective_tick = screen and screen.changedtick or tick
        if
            tick ~= nil
            and not value.stale
            and not value.probe_failed
            and value.source ~= "integration"
            and not (options and options.integration)
        then
            status_cache[bufnr] = {
                name = name,
                job_id = job_id,
                changedtick = effective_tick,
                title = title,
                attention_key = key,
                history = history,
                value = value,
                screen = screen_summary,
            }
        else
            status_cache[bufnr] = nil
        end
        return value, screen_summary, false
    end

    local function row(bufnr, agent, identity, options)
        local observation =
            classify(bufnr, agent, identity, options and options.cache == true, options)
        local result = {
            id = "terminal:" .. bufnr,
            name = agent,
            status = observation.state,
            seen = observation.seen,
            state_since = observation.state_since,
            attention_key = observation.attention_key,
            attention_token = observation.attention_token,
            source = observation.source,
            authority = observation.authority,
            stale = observation.stale == true,
            target = { bufnr = bufnr },
        }
        local diagnostics = {}
        for _, message in ipairs(identity.diagnostics or {}) do
            diagnostics[#diagnostics + 1] = message
        end
        for _, message in ipairs(observation.diagnostics or {}) do
            diagnostics[#diagnostics + 1] = message
        end
        if observation.probe_failed or identity.probe_failed then
            result.probe_failed = true
        end
        if #diagnostics > 0 then
            result.diagnostics = diagnostics
        end
        return result
    end

    local selection_evidence
    local function explain(bufnr, name, options)
        options = options or {}
        if not valid_terminal(bufnr) then
            return nil, { "terminal target is unavailable or its job is no longer running" }
        end
        local agent, identity, identity_cached =
            discover(bufnr, not options.fresh, options.target_validated == true)
        if not agent then
            local diagnostics = vim.deepcopy(identity and identity.diagnostics or {})
            if #diagnostics == 0 then
                diagnostics[1] = "agent identity unavailable"
            end
            -- Registered agents already provide a trusted bounded manifest
            -- name. A transient process-identity failure must not prevent
            -- screen classification for that live target.
            if type(name) ~= "string" or name == "" then
                return nil, diagnostics
            end
            agent = name
            identity = identity or { job_id = nil, terminal_name = nil }
            identity.identity = identity.identity or { source = "registered", command = name }
            identity.probe_failed = true
            identity.diagnostics = diagnostics
        end

        if identity and identity.unavailable then
            local unavailable = {
                state = "unknown",
                source = "unknown",
                authority = "none",
                probe_failed = false,
                diagnostics = vim.deepcopy(identity.diagnostics or {}),
            }
            return {
                agent = name,
                observation = unavailable,
                identity = { source = "unknown", command = name },
                screen = { changedtick = nil, line_count = 0, complete = false },
                cache = { identity = false, status = false },
                diagnostics = vim.deepcopy(unavailable.diagnostics),
            }
        end

        local observation, screen_summary, status_cached =
            classify(bufnr, name or agent, identity, options.cache ~= false, options)
        observation = vim.deepcopy(observation)
        if options.include_evidence_notes ~= false then
            local current = terminal_runs[bufnr]
            if current and current.native_diagnostic and not observation.probe_failed then
                observation.diagnostics[#observation.diagnostics + 1] = current.native_diagnostic
            end
            if observation.note then
                observation.diagnostics[#observation.diagnostics + 1] = observation.note
            end
        end
        local diagnostics = {}
        for _, message in ipairs(identity.diagnostics or {}) do
            diagnostics[#diagnostics + 1] = message
        end
        for _, message in ipairs(observation.diagnostics or {}) do
            diagnostics[#diagnostics + 1] = message
        end
        return {
            agent = agent,
            observation = observation,
            identity = vim.deepcopy(identity.identity or {
                source = "unknown",
                command = name,
            }),
            screen = screen_summary,
            cache = { identity = identity_cached == true, status = status_cached },
            diagnostics = diagnostics,
            selection = options.fresh and selection_evidence(identity) or nil,
        }
    end

    selection_evidence = function(identity)
        if not identity or identity.unavailable then
            return nil
        end
        local pane, generation = identity.pane
        if pane and type(process.generation) == "function" then
            -- These are cheap process start tokens, not a pane capture. Do
            -- not treat a socket, pane id or recycled PID as a generation.
            local server_ok, server = call(process, "generation", pane.server)
            local process_ok, owner = call(process, "generation", pane.pid)
            if
                server_ok
                and type(server) == "string"
                and server ~= ""
                and #server <= MAX_IDENTITY_LENGTH
                and process_ok
                and type(owner) == "string"
                and owner ~= ""
                and #owner <= MAX_IDENTITY_LENGTH
            then
                generation = { server = server, owner = owner }
            end
        end
        return {
            job_id = identity.job_id,
            run = identity.run,
            foreground = identity.foreground,
            had_run = identity.had_run == true,
            pane = pane and { server = pane.server, pid = pane.pid, id = pane.pane } or nil,
            pane_generation = generation,
        }
    end

    return {
        acknowledge = acknowledge,
        visit = visit,
        forget = function(bufnr)
            identity_cache[bufnr] = nil
            forget_status(bufnr)
        end,
        identify = process.identify,
        explain = explain,
        current_selection = function(bufnr)
            if valid_terminal(bufnr) then
                -- The action guard checks job liveness separately. Resolve
                -- only this buffer, without status or cached identity.
                local _, identity = discover(bufnr, false, true)
                return selection_evidence(identity)
            end
        end,
        terminal_agent = function(bufnr)
            if valid_terminal(bufnr) then
                local name = discover(bufnr, true, false)
                return name
            end
        end,
        list = function(_, session_id, options)
            options = options or {}
            local result, diagnostics, selection = {}, {}, {}
            local buffers, registered_only = session_buffers(session_id, options.registered_buffers)
            for _, bufnr in ipairs(buffers) do
                if valid_terminal(bufnr) then
                    local agent, identity =
                        discover(bufnr, options.cache == true, options.target_validated == true)
                    if options.identity_only then
                        selection[bufnr] = selection_evidence(identity)
                    end
                    if not registered_only[bufnr] and agent then
                        result[#result + 1] = options.identity_only
                                and {
                                    id = "terminal:" .. bufnr,
                                    name = agent,
                                    target = { bufnr = bufnr },
                                    probe_failed = identity.probe_failed or nil,
                                }
                            or row(bufnr, agent, identity, options)
                    elseif not registered_only[bufnr] and identity and identity.probe_failed then
                        for _, message in ipairs(identity.diagnostics) do
                            if #diagnostics >= MAX_OBSERVATION_DIAGNOSTICS then
                                diagnostics[MAX_OBSERVATION_DIAGNOSTICS] = "diagnostics truncated"
                                break
                            end
                            add_diagnostic(diagnostics, message)
                        end
                    end
                else
                    identity_cache[bufnr] = nil
                    forget_status(bufnr)
                end
            end
            return result, diagnostics, selection
        end,
        status = function(_, bufnr, name, options)
            if not valid_terminal(bufnr) then
                return nil
            end
            options = options or {}
            local _, identity = discover(bufnr, options.cache == true, false)
            if identity and identity.unavailable then
                return "unknown"
            end
            local observation = classify(bufnr, name, identity, options.cache == true, options)
            return observation.state
        end,
    }
end

local function completion_seen()
    emit("SessAgentCompletionSeen")
end

local default = M.new({
    attention = attention.default,
    on_seen = completion_seen,
    on_attention = function(key, token, bufnr)
        emit("SessAgentAttention", { attention_key = key, attention_token = token, bufnr = bufnr })
    end,
})

function M.acknowledge(bufnr, explicit, key, token)
    if default.acknowledge(bufnr, explicit ~= false, key, token) then
        completion_seen()
        return true
    end
    return false
end

function M.visit(bufnr, successful_focus)
    if default.visit(bufnr, successful_focus) then
        completion_seen()
    end
end
M.identify = default.identify
M.terminal_agent = default.terminal_agent
M.current_selection = default.current_selection
M.list = function(session_id, options)
    return default:list(session_id, options)
end
M.status = function(bufnr, name, options)
    return default:status(bufnr, name, options)
end
M.explain = function(bufnr, name, options)
    return default.explain(bufnr, name, options)
end

vim.api.nvim_create_autocmd({ "WinEnter", "BufEnter", "FocusGained", "FocusLost" }, {
    group = vim.api.nvim_create_augroup("sess-agent-focus", { clear = true }),
    callback = function(event)
        if event.event == "FocusLost" or event.event == "FocusGained" then
            editor_focused = event.event == "FocusGained"
        end
        if not scope.is_busy() and visits_suspended == 0 then
            M.visit(vim.api.nvim_get_current_buf())
        end
    end,
})

vim.api.nvim_create_autocmd({ "TermOpen", "TermClose", "BufWipeout" }, {
    group = vim.api.nvim_create_augroup("sess-agent-attention-liveness", { clear = true }),
    callback = function(event)
        default.forget(event.buf)
    end,
})

return M
