-- Shared, snapshot-only attention ordering and action availability. The agent
-- API revalidates the live identity (and, where required, the transition).
local M = {}

local no_live = "Agent terminal has no verified live identity"
local no_completion = "Agent has no verified completion to acknowledge"

local function live(entry)
    return entry
        and entry.session
        and entry.session.id
        and entry.agent
        and entry.agent.id
        and entry.agent.verified ~= false
        and entry.identity
        and entry.identity.bufnr ~= nil
end

local function has_transition(agent)
    return agent.attention_key ~= nil and agent.attention_token ~= nil
end

function M.eligible(entry, kind)
    if not live(entry) then
        return false
    end
    local agent = entry.agent
    return not agent.stale
        and (kind == nil or kind == agent.status)
        and has_transition(agent)
        and (agent.status == "blocked" or (agent.status == "done" and agent.seen == false))
end

function M.query(entries, kind)
    local ordered = {}
    for index, entry in ipairs(entries or {}) do
        if M.eligible(entry, kind) then
            ordered[#ordered + 1] = { entry = entry, index = index }
        end
    end
    table.sort(ordered, function(a, b)
        local left, right = a.entry, b.entry
        if left.agent.status ~= right.agent.status then
            return left.agent.status == "blocked"
        end
        local since, other = left.agent.state_since, right.agent.state_since
        if since ~= other then
            return since ~= nil and (other == nil or since < other)
        end
        if left.session.id ~= right.session.id then
            return left.session.id < right.session.id
        end
        if left.agent.id ~= right.agent.id then
            return left.agent.id < right.agent.id
        end
        return a.index < b.index
    end)

    local result, seen = {}, {}
    for _, item in ipairs(ordered) do
        local entry = item.entry
        local key = entry.agent.attention_key
        if not seen[key] then
            seen[key] = true
            result[#result + 1] = entry
        end
    end
    return result
end

function M.actions(entry)
    local reason = not live(entry) and no_live or nil
    local ack_reason = reason
    if not ack_reason then
        local agent = entry.agent
        if agent.stale then
            ack_reason = "Agent completion status is stale"
        elseif agent.status ~= "done" or not has_transition(agent) then
            ack_reason = no_completion
        end
    end
    local result = {}
    local function add(id, label, why)
        local action = { id = id, label = label, available = why == nil, reason = why }
        result[#result + 1] = action
        result[id] = action
    end
    add("inspect", "Inspect", reason)
    add("focus", "Focus", reason)
    add("acknowledge", "Acknowledge", ack_reason)
    return result
end

function M.acknowledge(entry)
    local action = M.actions(entry).acknowledge
    if not action.available then
        return false, action.reason
    end
    return require("sess.api.agent").acknowledge_live(entry)
end

-- Only cycling requires the selected transition to remain eligible. An
-- explicit Focus follows the selected live workload even if its status changes.
function M.focus(entry, expected_attention)
    local action = M.actions(entry).focus
    if not action.available then
        return false, action.reason
    end
    local target =
        vim.tbl_extend("force", entry, { expected_attention = expected_attention == true })
    return require("sess.api.agent").focus_live(target)
end

return M
