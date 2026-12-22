local agents = require("sess.api.agent")
local sessions = require("sess.api.session")
local state = require("sess.api.state")

local M = {}

local MAX_DIAGNOSTICS = 64
local MAX_DIAGNOSTIC_LENGTH = 240
local MAX_AGENTS = 256

-- Cache the last completed probe for the next active picker. It is only an
-- initial view; the picker reconciles it immediately.
local cached_snapshot

local function append_diagnostic(result, value)
    if #result.diagnostics >= MAX_DIAGNOSTICS then
        return
    end
    if type(value) ~= "string" then
        value = "agent status diagnostic is malformed"
    elseif #value > MAX_DIAGNOSTIC_LENGTH then
        value = value:sub(1, MAX_DIAGNOSTIC_LENGTH)
    end
    result.diagnostics[#result.diagnostics + 1] = value
end

local function new_snapshot()
    local active = state.active()
    local current = state.current()
    local active_by_id = {}
    for _, session in ipairs(active) do
        active_by_id[session.id] = true
    end
    return {
        sessions = active,
        active_by_id = active_by_id,
        agents_by_id = {},
        focused_by_id = {},
        marks_by_id = {},
        marks_loaded = false,
        agents_loaded_by_id = {},
        agent_membership_uncertain_by_id = {},
        stale_by_id = {},
        current_id = current and current.id or nil,
        diagnostics = {},
        generation = state.active_generation(),
    }
end

local function append_signature(parts, value)
    value = tostring(value == nil and "" or value)
    parts[#parts + 1] = tostring(#value) .. ":" .. value
end

-- A compact value signature lets the active picker skip rebuilding Telescope
-- rows when probes return the same data. Keep it deterministic without hashing:
-- status snapshots are small and the string is cheaper than deep equality on
-- every refresh.
local function snapshot_signature(result)
    local parts = {
        tostring(result.generation),
        tostring(result.current_id or ""),
        tostring(result.marks_loaded == true),
    }
    for _, session in ipairs(result.sessions or {}) do
        append_signature(parts, session.id)
        append_signature(parts, session.metadata and session.metadata.name)
        append_signature(parts, session.metadata and session.metadata.cwd)
        append_signature(parts, session.metadata and session.metadata.last_used_at)
        append_signature(parts, session.metadata and session.metadata.pinned)
        append_signature(parts, result.marks_by_id[session.id])
        append_signature(parts, result.focused_by_id[session.id])
        append_signature(parts, result.stale_by_id[session.id])
        append_signature(parts, result.agents_loaded_by_id[session.id])
        for _, agent in ipairs(result.agents_by_id[session.id] or {}) do
            append_signature(parts, agent.id)
            append_signature(parts, agent.name)
            append_signature(parts, agent.info)
            append_signature(parts, agent.status)
            append_signature(parts, agent.probe_failed)
            append_signature(parts, agent.target and agent.target.bufnr)
            append_signature(parts, agent.target and agent.target.winid)
            for _, diagnostic in ipairs(agent.diagnostics or {}) do
                append_signature(parts, diagnostic)
            end
        end
    end
    for _, diagnostic in ipairs(result.diagnostics or {}) do
        append_signature(parts, diagnostic)
    end
    return table.concat(parts, "|")
end

local function complete_snapshot(result)
    result.signature = snapshot_signature(result)
    return result
end

-- Build the inexpensive part used to open the picker immediately. Agent and
-- mark discovery is deferred to snapshot_async(), unless the previous active
-- picker has a completed probe to reuse.
function M.initial_snapshot()
    local result = new_snapshot()
    if cached_snapshot then
        -- Live state supplies session membership and metadata. Reuse only the
        -- expensive probe results; marks are shown immediately and reloaded lazily.
        result.marks_by_id = vim.deepcopy(cached_snapshot.marks_by_id or {})
        result.marks_loaded = false
        local loaded_agents = cached_snapshot.agents_loaded_by_id or {}
        for _, session in ipairs(result.sessions) do
            local session_id = session.id
            if loaded_agents[session_id] then
                result.agents_by_id[session_id] =
                    vim.deepcopy(cached_snapshot.agents_by_id[session_id] or {})
                result.focused_by_id[session_id] = cached_snapshot.focused_by_id[session_id]
                result.agents_loaded_by_id[session_id] = true
                -- Cached rows are useful immediately but remain visibly stale
                -- until the live probe commits.
                result.stale_by_id[session_id] = true
            end
        end
    end
    return complete_snapshot(result)
end

local function add_marks(result)
    local ok, err, entries, diagnostics = sessions.list_marks()
    if not ok and err then
        result.diagnostics[#result.diagnostics + 1] = err
    end
    for _, diagnostic in ipairs(diagnostics or {}) do
        result.diagnostics[#result.diagnostics + 1] = diagnostic
    end
    if not ok then
        -- A failed probe is not an empty registry. Keep the previous map so a
        -- transient storage failure cannot erase marks from the display.
        return false
    end
    result.marks_by_id = {}
    for _, entry in ipairs(entries or {}) do
        if not entry.stale then
            local mark = result.marks_by_id[entry.id]
            result.marks_by_id[entry.id] = mark and (mark .. " @" .. entry.mark)
                or ("@" .. entry.mark)
        end
    end
    result.marks_loaded = true
    return true
end

local function probe_agents(session_id, include_status_epoch)
    return vim.F.pack_len(pcall(agents.snapshot_active, session_id, include_status_epoch))
end

local function apply_agent_probe(result, session, previous, probe, copy_agents, hide_status_epoch)
    local called, listed, list_err, found, focused_id, diagnostics, membership_uncertain =
        vim.F.unpack_len(probe)
    local stale = false
    if not called then
        append_diagnostic(
            result,
            string.format("agent status probe failed for %s: %s", session.id, tostring(listed))
        )
        stale = true
    elseif not listed then
        append_diagnostic(result, list_err)
        stale = true
    end
    if found ~= nil and type(found) ~= "table" then
        append_diagnostic(result, "agent status result contained malformed agents")
        stale = true
        found = {}
    elseif type(found) == "table" and #found > MAX_AGENTS then
        append_diagnostic(result, "agent status result contained too many agents")
        stale = true
        found = {}
    end
    local probe_failed = false
    for _, agent in ipairs(found or {}) do
        if type(agent) == "table" and agent.probe_failed == true then
            probe_failed = true
            break
        end
    end
    if diagnostics ~= nil and type(diagnostics) ~= "table" then
        append_diagnostic(result, "agent status diagnostics were malformed")
        stale = true
    else
        for _, diagnostic in ipairs(diagnostics or {}) do
            append_diagnostic(result, diagnostic)
        end
    end
    result.stale_by_id[session.id] = stale or probe_failed or nil
    result.agent_membership_uncertain_by_id[session.id] = stale or membership_uncertain or nil
    -- When discovery succeeds, its membership is current even if some status
    -- probes failed. Reusing the whole prior list would bring back closed agents.
    if stale and previous then
        result.agents_by_id[session.id] =
            vim.deepcopy((previous.agents_by_id or {})[session.id] or {})
        result.focused_by_id[session.id] = (previous.focused_by_id or {})[session.id]
    else
        local rows = found or {}
        if copy_agents then
            rows = vim.deepcopy(rows)
        end
        if hide_status_epoch then
            for _, row in ipairs(rows) do
                if type(row) == "table" then
                    row.status_epoch, row.completion = nil, nil
                end
            end
        end
        result.agents_by_id[session.id] = rows
        result.focused_by_id[session.id] = focused_id
    end
    result.agents_loaded_by_id[session.id] = true
end

-- Compose the active-session view once at the application boundary. UI
-- adapters receive a stable, read-only snapshot instead of making N+1 calls.
function M.snapshot(options)
    options = options or {}
    local result = new_snapshot()
    local previous = options.previous_snapshot or cached_snapshot
    if previous then
        result.marks_by_id = vim.deepcopy(previous.marks_by_id or {})
        result.marks_loaded = previous.marks_loaded == true
    end
    if options.marks ~= false then
        add_marks(result)
    end
    for _, session in ipairs(result.sessions) do
        apply_agent_probe(
            result,
            session,
            options.previous_snapshot,
            probe_agents(session.id),
            false,
            false
        )
    end
    local completed = complete_snapshot(result)
    if options.marks ~= false then
        cached_snapshot = cached_snapshot or {}
        cached_snapshot.marks_by_id = vim.deepcopy(completed.marks_by_id)
        cached_snapshot.marks_loaded = completed.marks_loaded == true
    end
    return completed
end

local function schedule_work(work)
    local cancelled, task
    vim.schedule(function()
        if cancelled then
            return
        end
        if vim.async then
            task = vim.async.run(work)
            if cancelled then
                task:close()
            end
        else
            work()
        end
    end)
    return function()
        cancelled = true
        if task then
            task:close()
        end
    end
end

local pending_agent_probes = {}

local function join_agent_probe(generation, session_id, fresh, include_status_epoch, deliver)
    local probe = pending_agent_probes[session_id]
    -- Cache opt-out callers can share work queued *before* sampling, but must
    -- start a fresh probe if an earlier request has already begun observing.
    if not probe or probe.generation ~= generation or (fresh and probe.started) then
        probe = { generation = generation, consumers = {} }
        pending_agent_probes[session_id] = probe

        local function publish(probed_status_epoch, outcome)
            if pending_agent_probes[session_id] == probe then
                pending_agent_probes[session_id] = nil
            end
            for consumer in pairs(probe.consumers) do
                probe.consumers[consumer] = nil
                consumer(probed_status_epoch, outcome)
            end
        end

        probe.cancel = schedule_work(function()
            if state.active_generation() ~= generation then
                publish(false)
                return
            end
            local probe_status_epoch = false
            for _, wants_status_epoch in pairs(probe.consumers) do
                probe_status_epoch = probe_status_epoch or wants_status_epoch
            end
            probe.started = true
            publish(probe_status_epoch, probe_agents(session_id, probe_status_epoch))
        end)
    end
    probe.consumers[deliver] = include_status_epoch

    return function()
        probe.consumers[deliver] = nil
        if not next(probe.consumers) then
            if pending_agent_probes[session_id] == probe then
                pending_agent_probes[session_id] = nil
            end
            probe.cancel()
        end
    end
end

-- Build one agent group per event-loop turn, sharing only outstanding probe
-- work. Marks, fallbacks and completed snapshots belong to each consumer.
function M.snapshot_async(callback, options)
    options = options or {}
    local include_marks = options.marks ~= false
    local fresh = options.cache == false
    local include_status_epoch = fresh and options.include_status_epoch == true
    local result, index, cancel_work, cancel_probe
    local cancelled = false
    local start, step

    local function report_error(err)
        if cancelled or type(options.on_error) ~= "function" then
            return
        end
        pcall(options.on_error, err)
    end

    local function restart_if_stale()
        -- Probes can yield. Do not query another old row or publish/cache a
        -- snapshot if the active generation changed since this request began.
        if state.active_generation() ~= result.generation then
            local ok, err = pcall(start)
            if not ok then
                report_error(err)
            end
            return true
        end
    end

    step = function()
        if cancelled or restart_if_stale() then
            return
        end
        index = index + 1
        local session = result.sessions[index]
        if not session then
            local ok, err = pcall(function()
                complete_snapshot(result)
                if not fresh then
                    cached_snapshot = vim.deepcopy(result)
                end
                callback(result)
            end)
            if not ok then
                report_error(err)
            end
            cancel_work = nil
            return
        end

        cancel_work = nil
        cancel_probe = join_agent_probe(
            result.generation,
            session.id,
            fresh,
            include_status_epoch,
            function(probed_status_epoch, outcome)
                cancel_probe = nil
                cancel_work = schedule_work(function()
                    if cancelled or restart_if_stale() then
                        return
                    end
                    local ok, err = pcall(
                        apply_agent_probe,
                        result,
                        session,
                        options.previous_snapshot,
                        outcome,
                        true,
                        probed_status_epoch and not include_status_epoch
                    )
                    if not ok then
                        report_error(err)
                        cancel_work = nil
                        return
                    end
                    step()
                end)
            end
        )
    end

    start = function()
        result = new_snapshot()
        index = 0
        if options.previous_snapshot then
            result.marks_by_id = vim.deepcopy(options.previous_snapshot.marks_by_id or {})
            result.marks_loaded = options.previous_snapshot.marks_loaded == true
        end
        if not include_marks then
            cancel_work = schedule_work(step)
            return
        end
        cancel_work = schedule_work(function()
            if restart_if_stale() then
                return
            end
            local ok, err = pcall(add_marks, result)
            if not ok then
                report_error(err)
                cancel_work = nil
                return
            end
            step()
        end)
    end

    start()
    return function()
        cancelled = true
        if cancel_work then
            cancel_work()
            cancel_work = nil
        end
        if cancel_probe then
            cancel_probe()
            cancel_probe = nil
        end
    end
end

return M
