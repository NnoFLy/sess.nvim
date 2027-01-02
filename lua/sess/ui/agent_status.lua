local display = require("sess.ui.display")
local icons = require("sess.ui.icons")

local M = {}

local labels = {
    blocked = "needs input",
    done = "finished",
    working = "working",
    unknown = "unknown",
    idle = "idle",
}

-- Adapters define the semantic blocker group (bold by default) or supply an override.
local highlights = {
    blocked = "SessAgentBlocked",
    done = "DiagnosticOk",
    done_seen = "Comment",
    working = "Identifier",
    unknown = "DiagnosticInfo",
    idle = "Comment",
    loading = "Comment",
    stale = "DiagnosticWarn",
}

function M.state(agent)
    local value = type(agent) == "table" and agent.status or agent
    value = type(value) == "string" and value:lower() or nil
    return labels[value] and value or "unknown"
end

function M.label(agent)
    return labels[M.state(agent)]
end

local function symbol(state, opts)
    local custom = opts.symbols and opts.symbols.status and opts.symbols.status[state]
    if type(custom) == "string" and custom ~= "" then
        return custom
    end
    return icons.for_display(opts).status[state]
end

local function highlight(role, opts)
    local override = opts.highlights and opts.highlights[role]
    if override ~= nil then
        return override or nil
    end
    return highlights[role]
end

local function fits(text, width)
    return width == nil or display.display_width(text) <= width
end

local function finite_ms(value)
    return type(value) == "number" and value >= 0 and value < math.huge
end

function M.elapsed_minutes(agent, now)
    if type(agent) ~= "table" then
        return nil
    end
    if agent.state_since ~= nil then
        if finite_ms(agent.state_since) and finite_ms(now) and now >= agent.state_since then
            return math.floor((now - agent.state_since) / 60000)
        end
        return nil
    end
    local value = agent.elapsed_minutes
    return finite_ms(value) and math.floor(value) or nil
end

function M.age_label(agent, now)
    local state = M.state(agent)
    if state ~= "blocked" and state ~= "done" and state ~= "working" then
        return nil
    end
    local minutes = M.elapsed_minutes(agent, now)
    return minutes and string.format(" %dm", minutes) or nil
end

--- Format only the status column. The caller budgets space for identity and other columns.
--- `attention_now` and the snapshot's `state_since` share a monotonic millisecond clock.
function M.parts(agent, opts, width)
    if type(agent) ~= "table" then
        return {}
    end
    opts = opts or {}
    local state = M.state(agent)
    local seen = state == "done" and agent.seen == true
    if
        opts.style == "attention"
        and state ~= "blocked"
        and not (state == "done" and agent.seen == false)
    then
        return {}
    end

    local marker = symbol(state, opts)
    if not fits(marker, width) then
        return {}
    end
    local full = marker .. " " .. labels[state]
    local age = M.age_label(agent, opts.attention_now)
    local text = marker
    if opts.style ~= "compact" and fits(full .. (age or ""), width) then
        text = full
    end
    local role = seen and "done_seen" or state
    local parts = { { text = text, highlight = highlight(role, opts), state = state } }
    if age and fits(text .. age, width) then
        parts[2] = { text = age, highlight = highlight("idle", opts), omit_priority = 1 }
    end
    return parts
end

local function identity(value)
    return type(value) == "string" and value ~= "" and value or nil
end

local state_priority = { blocked = 6, working = 4, done = 3, idle = 2, unknown = 1 }

local function priority(state, seen)
    -- A quiet completion must not mask actionable or ongoing work on an alias.
    return state == "done" and seen == false and 5 or state_priority[state]
end

--- Only stable IDs establish membership. A workload_id can connect verified views.
function M.counts(agents)
    agents = type(agents) == "table" and agents or {}
    local counts = { blocked = 0, done = 0, working = 0, unknown = 0, idle = 0, unseen_done = 0 }
    local ids, workloads = {}, {}
    for _, agent in ipairs(agents) do
        local id = type(agent) == "table" and agent.verified ~= false and identity(agent.id)
        if id then
            local entry = ids[id] or {}
            ids[id] = entry
            local workload = identity(agent.workload_id)
            if workload then
                if entry.workload == nil then
                    entry.workload = workload
                elseif entry.workload ~= workload then
                    -- Conflicting claims must not merge otherwise distinct workloads.
                    entry.workload = false
                end
            end
            local state = M.state(agent)
            local rank = priority(state, agent.seen)
            if not entry.rank or rank > entry.rank then
                entry.state, entry.seen, entry.rank = state, agent.seen, rank
            end
        end
    end

    local function count(entry)
        counts[entry.state] = counts[entry.state] + 1
        if entry.state == "done" and entry.seen == false then
            counts.unseen_done = counts.unseen_done + 1
        end
    end
    for _, entry in pairs(ids) do
        local workload = entry.workload
        if not workload then
            count(entry)
        elseif not workloads[workload] or entry.rank > workloads[workload].rank then
            workloads[workload] = entry
        end
    end
    for _, entry in pairs(workloads) do
        count(entry)
    end
    return counts
end

function M.summary(agents, opts, width)
    opts = opts or {}
    local availability = opts.stale == true and "stale"
        or (opts.loaded == false or (opts.loaded == nil and agents == nil)) and "loading"
        or nil
    if availability then
        local text = "agents: " .. availability
        if not fits(text, width) then
            text = availability
        end
        return fits(text, width) and { { text = text, highlight = highlight(availability, opts) } }
            or {}
    end

    local counts = M.counts(agents)
    local parts, text = {}, ""
    for _, state in ipairs({ "blocked", "done", "working" }) do
        local count = state == "done" and counts.unseen_done or counts[state]
        if count > 0 then
            local marker = symbol(state, opts)
            local segment = (#parts > 0 and "  " or "") .. marker .. " " .. count
            if not fits(text .. segment, width) then
                if #parts == 0 and fits(marker, width) then
                    parts[1] = { text = marker, highlight = highlight(state, opts), state = state }
                end
                break
            end
            parts[#parts + 1] = {
                text = segment,
                highlight = highlight(state, opts),
                state = state,
                count = count,
                omit_priority = #parts > 0 and #parts or nil,
            }
            text = text .. segment
        end
    end
    return parts
end

local function safe_text(value)
    if type(value) ~= "string" then
        return nil
    end
    value = value:gsub("\27%][^\7\27]*\7", ""):gsub("\27%][^\27]*\27\\", "")
    value = value:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("%c", " ")
    value = vim.trim(value)
    return value ~= "" and display.truncate_end(value, 240) or nil
end

--- Allowlist display context; explanation diagnostics and evidence can contain terminal output.
--- Context and observed_at are display-ready strings, not raw terminal/report records.
function M.details(explanation, opts)
    opts = opts or {}
    local lines = {}
    local function add(label, value)
        value = safe_text(value)
        if value then
            lines[#lines + 1] = label .. ": " .. value
        end
    end
    if type(explanation) ~= "table" then
        return { "Agent evidence unavailable" }
    end
    add("Agent", safe_text(explanation.name) or explanation.id)
    add("Session", opts.session)
    local bufnr = type(explanation.target) == "table" and explanation.target.bufnr
    if safe_text(opts.terminal) then
        add("Terminal", opts.terminal)
    elseif type(bufnr) == "number" and bufnr > 0 then
        add("Target", "buffer " .. bufnr)
    end
    add("Directory", opts.directory)
    add("Status", M.label(explanation))

    local integration = explanation.integration
    local source = explanation.source
    local evidence, reason = "unavailable"
    if source == "stale" or explanation.authority == "retained" then
        evidence = "retained estimate"
        reason = "No current observation is available"
    elseif source == "integration" and explanation.authority == "manual" then
        evidence = "explicit status"
    elseif
        source == "integration"
        and type(integration) == "table"
        and integration.fresh == true
        and integration.released ~= true
    then
        evidence = "verified integration report"
    elseif source == "terminal-osc" or source == "tmux-program-status" or source == "program" then
        evidence = "native program report"
    elseif source == "screen" then
        evidence = "terminal screen estimate"
    elseif source == "fallback" then
        evidence = "fallback estimate"
    elseif
        type(integration) == "table"
        and (integration.fresh == false or integration.released == true)
    then
        reason = "No current integration report is available"
    end
    add("Evidence", evidence)
    add("Last observation", opts.observed_at)
    add("Reason", reason)
    local age_source = opts.agent or explanation
    local state = M.state(explanation)
    local age_labels = {
        blocked = "Time waiting",
        working = "Time working",
        done = "Time since completion",
    }
    local minutes = M.state(age_source) == state
        and M.elapsed_minutes(age_source, opts.attention_now)
    if minutes and age_labels[state] then
        add(age_labels[state], string.format("%dm", minutes))
    end
    return lines
end

return M
