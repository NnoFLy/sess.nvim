local view_tab = require("sess.view_tab")

local M = {}

-- This module alone owns mutable runtime records. All reads and writes copy.
local state = {
    active_sessions = {},
    agents_by_session = {},
    -- Sequenced integration reports are deliberately kept apart from agent
    -- records and views. They are process-local runtime state and therefore
    -- cannot accidentally enter a persisted session snapshot.
    agent_reports_by_session = {},
    -- Rejected report metadata is bounded runtime-only context for explain().
    agent_report_rejections = {},
    focused_agents = {},
    active_generation = 0,
    managed_instance = false,
}
local views = {}

local function bump_active_generation()
    state.active_generation = state.active_generation + 1
end

function M.get_view(id)
    return views[id] and vim.deepcopy(views[id]) or nil
end

-- Narrow read helpers for runtime queries that do not need a defensive copy.
function M.has_view(id)
    return views[id] ~= nil
end

function M.get_view_buffers(id)
    local view = views[id]
    return vim.tbl_keys(view and view.buffers or {})
end

function M.get_view_tab_summaries(id)
    local summaries = {}
    local view = views[id]
    for index, tab in ipairs(view and view.tabs or {}) do
        local winid = view_tab.editing_window(tab)
        local window = tab.windows[winid]
        summaries[index] = {
            id = tab.id,
            name = tab.name,
            winid = winid,
            bufnr = window and window.buf,
        }
    end
    return summaries
end

function M.is_current_session(id)
    return state.current_session ~= nil and state.current_session.id == id
end

function M.set_view(id, view)
    views[id] = view and vim.deepcopy(view) or nil
end

function M.get_views()
    return vim.deepcopy(views)
end

function M.add_active_session(session, ranks)
    for i, active in ipairs(state.active_sessions) do
        if active.id == session.id then
            state.active_sessions[i] = vim.deepcopy(session)
            state.managed_instance = true
            bump_active_generation()
            return
        end
    end

    local at = #state.active_sessions + 1
    if ranks then
        for i, active in ipairs(state.active_sessions) do
            if ranks[active.id] > ranks[session.id] then
                at = i
                break
            end
        end
    end
    table.insert(state.active_sessions, at, vim.deepcopy(session))
    state.managed_instance = true
    bump_active_generation()
end

function M.remove_active_session(id)
    for i = #state.active_sessions, 1, -1 do
        if state.active_sessions[i].id == id then
            table.remove(state.active_sessions, i)
            bump_active_generation()
        end
    end
end

function M.set_prev_session(session)
    state.prev_session = session and vim.deepcopy(session) or nil
end

function M.clear_prev_session()
    -- Distinguish removal from a fresh instance, where :Sess last uses the catalog.
    state.prev_session = false
end

function M.is_prev_session_cleared()
    return state.prev_session == false
end

function M.get_prev_session()
    return state.prev_session and vim.deepcopy(state.prev_session) or nil
end

function M.set_current_session(session)
    state.current_session = session and vim.deepcopy(session) or nil
    vim.g.sess_current_session = session and session.metadata.name or nil
    if session then
        state.managed_instance = true
    end
    bump_active_generation()
end

function M.get_active_generation()
    return state.active_generation
end

function M.get_current_session()
    return state.current_session and vim.deepcopy(state.current_session) or nil
end

function M.get_current_session_id()
    return state.current_session and state.current_session.id or nil
end

function M.get_active_sessions()
    return vim.deepcopy(state.active_sessions)
end

-- Only exact permutations are accepted: membership and current selection are fixed.
---@param ids Sess.SessionId[]
---@return boolean, string?
function M.set_active_order(ids)
    if type(ids) ~= "table" or not vim.islist(ids) or #ids ~= #state.active_sessions then
        return false, "active order must contain every active session exactly once"
    end
    local by_id = {}
    for _, session in ipairs(state.active_sessions) do
        by_id[session.id] = session
    end
    local ordered, changed = {}, false
    for i, id in ipairs(ids) do
        local session = type(id) == "string" and by_id[id] or nil
        if not session then
            return false, "active order must contain every active session exactly once"
        end
        ordered[i] = session
        by_id[id] = nil
        changed = changed or state.active_sessions[i].id ~= id
    end
    if changed then
        state.active_sessions = ordered
        bump_active_generation()
    end
    return true
end

-- Once managed, unloading every session must still publish the empty set.
function M.has_managed_sessions()
    return state.managed_instance
end

function M.bind_workspace(anchor)
    assert(not state.workspace, "a workspace is already bound to this launch")
    state.workspace = { anchor = anchor, restoring = true, writable = false }
end

function M.get_workspace_anchor()
    return state.workspace and state.workspace.anchor or nil
end

function M.switch_workspace(anchor)
    -- Membership is workspace-local; live views, buffers, and agents are shared.
    if #state.active_sessions > 0 then
        state.active_sessions = {}
        bump_active_generation()
    end
    M.set_current_session(nil)
    M.set_prev_session(nil)
    state.managed_instance = false
    state.workspace = { anchor = anchor, restoring = false, writable = false }
end

function M.begin_workspace_restore(anchor)
    local workspace = state.workspace
    if not workspace or not workspace.restoring or workspace.anchor ~= anchor then
        return false
    end
    workspace.restoring = false
    return true
end

function M.allow_workspace_publication(has_saved_record)
    state.workspace.writable = true
    state.workspace.has_saved_record = has_saved_record
end

function M.workspace_has_saved_record()
    return state.workspace and state.workspace.has_saved_record == true
end

function M.note_workspace_publication()
    state.workspace.has_saved_record = true
end

function M.suspend_workspace_publication()
    if state.workspace then
        state.workspace.writable = false
    end
end

function M.commit_workspace(anchor, writable, has_saved_record)
    state.workspace = {
        anchor = anchor,
        restoring = false,
        writable = writable,
        has_saved_record = has_saved_record,
    }
    state.managed_instance = state.current_session ~= nil
end

function M.get_writable_workspace_anchor()
    return state.workspace and state.workspace.writable and state.workspace.anchor or nil
end

---@return Sess.WorkspaceMembership
function M.get_workspace_record(anchor)
    local ids = {}
    for _, session in ipairs(state.active_sessions) do
        ids[#ids + 1] = session.id
    end
    local current = M.get_current_session_id()
    local record = { version = 1, anchor = anchor, active_ids = ids, current_id = current }
    local previous = state.prev_session
    if #ids > 0 and previous and previous.id ~= current then
        record.previous_id = previous.id
    end
    return record
end

function M.get_agent_owners()
    return vim.tbl_keys(state.agents_by_session)
end

function M.get_agents(id)
    local agents = state.agents_by_session[id] or {}
    local result = {}
    for agent_id, agent in pairs(agents) do
        result[agent_id] = vim.deepcopy(agent)
    end
    return result
end

function M.get_registered_agent(session_id, buf)
    local first
    for id, agent in pairs(state.agents_by_session[session_id] or {}) do
        if agent.target and agent.target.bufnr == buf and (not first or id < first.id) then
            first = agent
        end
    end
    return first and vim.deepcopy(first)
end

function M.set_agent(session_id, agent)
    state.agents_by_session[session_id] = state.agents_by_session[session_id] or {}
    state.agents_by_session[session_id][agent.id] = vim.deepcopy(agent)
end

function M.remove_agent(session_id, agent_id)
    local agents = state.agents_by_session[session_id]
    if not agents or not agents[agent_id] then
        return nil
    end
    local agent = vim.deepcopy(agents[agent_id])
    agents[agent_id] = nil
    local reports = state.agent_reports_by_session[session_id]
    if reports then
        reports[agent_id] = nil
        if next(reports) == nil then
            state.agent_reports_by_session[session_id] = nil
        end
    end
    local rejections = state.agent_report_rejections[session_id]
    if rejections then
        rejections[agent_id] = nil
        if next(rejections) == nil then
            state.agent_report_rejections[session_id] = nil
        end
    end
    if state.focused_agents[session_id] == agent_id then
        state.focused_agents[session_id] = nil
    end
    if next(agents) == nil then
        state.agents_by_session[session_id] = nil
    end
    return agent
end

function M.get_agent_reports(session_id, agent_id)
    local reports = state.agent_reports_by_session[session_id]
    reports = reports and reports[agent_id] or {}
    return vim.deepcopy(reports)
end

-- Reports belong to a target incarnation. Drop records for replaced buffers,
-- jobs, or terminal commands before scanning or accepting sources to keep
-- runtime-only state bounded during terminal reuse.
function M.prune_agent_reports(session_id, agent_id, incarnation)
    if type(incarnation) ~= "table" then
        return
    end
    local by_agent = state.agent_reports_by_session[session_id]
    local reports = by_agent and by_agent[agent_id]
    if not reports then
        return
    end
    for source, report in pairs(reports) do
        local matches_incarnation = type(report) == "table"
            and report.bufnr == incarnation.bufnr
            and report.job_id == incarnation.job_id
            and report.terminal_name == incarnation.terminal_name
        if not matches_incarnation then
            reports[source] = nil
        end
    end
    if next(reports) ~= nil then
        return
    end
    by_agent[agent_id] = nil
    if next(by_agent) == nil then
        state.agent_reports_by_session[session_id] = nil
    end
end

function M.set_agent_report(session_id, agent_id, source, report)
    state.agent_reports_by_session[session_id] = state.agent_reports_by_session[session_id] or {}
    local reports = state.agent_reports_by_session[session_id]
    reports[agent_id] = reports[agent_id] or {}
    reports[agent_id][source] = vim.deepcopy(report)
end

function M.record_agent_report_rejection(session_id, agent_id, rejection)
    state.agent_report_rejections[session_id] = state.agent_report_rejections[session_id] or {}
    local rejections = state.agent_report_rejections[session_id]
    rejections[agent_id] = rejections[agent_id] or {}
    local entries = rejections[agent_id]
    entries[#entries + 1] = vim.deepcopy(rejection)
    -- Explain only needs recent bounded context; rejected input never gets to
    -- grow this process-local record indefinitely.
    if #entries > 8 then
        table.remove(entries, 1)
    end
end

function M.get_agent_report_rejections(session_id, agent_id)
    local rejections = state.agent_report_rejections[session_id]
    return vim.deepcopy(rejections and rejections[agent_id] or {})
end

function M.remove_agent_reports(session_id, agent_id)
    local reports = state.agent_reports_by_session[session_id]
    if reports then
        reports[agent_id] = nil
        if next(reports) == nil then
            state.agent_reports_by_session[session_id] = nil
        end
    end
    local rejections = state.agent_report_rejections[session_id]
    if rejections then
        rejections[agent_id] = nil
        if next(rejections) == nil then
            state.agent_report_rejections[session_id] = nil
        end
    end
end

function M.get_focused_agent_id(session_id)
    return state.focused_agents[session_id]
end

function M.set_focused_agent(session_id, agent_id)
    state.focused_agents[session_id] = agent_id
end

function M.remove_agents(session_id)
    state.agents_by_session[session_id] = nil
    state.agent_reports_by_session[session_id] = nil
    state.agent_report_rejections[session_id] = nil
    state.focused_agents[session_id] = nil
end

function M.replace(session)
    if state.current_session and state.current_session.id == session.id then
        M.set_current_session(session)
    end

    if state.prev_session and state.prev_session.id == session.id then
        M.set_prev_session(session)
    end

    for i, active in ipairs(state.active_sessions) do
        if active.id == session.id then
            state.active_sessions[i] = vim.deepcopy(session)
            bump_active_generation()
        end
    end
end

return M
