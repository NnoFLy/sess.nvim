local session = require("sess.api.session")
local state = require("sess.api.state")
local path = require("sess.path")
local storage = require("sess.storage")

local M = {}

local function membership(id)
    local current_ok, current = pcall(state.current)
    if not current_ok or current ~= nil and (type(current) ~= "table" or not current.id) then
        return "unknown"
    end
    if current and current.id == id then
        return "current"
    end
    local active_ok, active = pcall(state.active)
    if not active_ok or not vim.islist(active) then
        return "unknown"
    end
    local unknown = false
    for _, item in ipairs(active) do
        if type(item) ~= "table" or not item.id then
            unknown = true
        elseif item.id == id then
            return "active"
        end
    end
    return unknown and "unknown" or "saved-only"
end

local function quoted_name(item)
    return '"' .. vim.fn.strtrans(item.metadata.name or item.id) .. '"'
end

function M.prepare(selected, active_only)
    -- Capture the directory identity before any confirmation. Passing a table
    -- to get() prevents a vanished ID from falling back to a name lookup.
    local identity, identity_err = storage.session_identity(selected.id)
    if not identity then
        return nil, identity_err
    end
    local ok, err, item = session.get(selected)
    if not ok then
        return nil, err
    end
    if
        item.metadata.created_at ~= selected.metadata.created_at
        or item.metadata.cwd ~= selected.metadata.cwd
    then
        return nil, "selected session changed; refresh and reselect"
    end
    local live = membership(item.id)
    if active_only and live ~= "current" and live ~= "active" then
        return nil,
            live == "unknown" and "could not verify that the selected session is active"
                or "selected session is no longer active"
    end
    return { item = item, identity = identity, membership = live }
end

function M.confirm(plan)
    local item = plan.item
    local lines = {
        "Delete session " .. quoted_name(item) .. "?",
        "",
        "Path: " .. vim.fn.strtrans(path.display(item.metadata.cwd) or "unavailable"),
        "State: " .. plan.membership,
        "This moves the stored session to trash.",
    }
    if plan.membership == "current" then
        lines[#lines + 1] = "This also closes the current session's editing layout."
    elseif plan.membership == "active" then
        lines[#lines + 1] = "This also removes the session from the active list."
    end
    return vim.fn.confirm(table.concat(lines, "\n"), "&Yes\n&No", 2) == 1
end

function M.execute(plan, alive)
    if alive and not alive() then
        return false, "delete cancelled"
    end
    if membership(plan.item.id) ~= plan.membership then
        return false, "selected session's active state changed; confirm the deletion again"
    end
    return session._delete_selected(plan.item, plan.identity, {
        confirm = function(request)
            if alive and not alive() then
                return "cancel"
            end
            local choice = require("sess.ui.terminal").confirm_session(request)
            if (alive and not alive()) or membership(plan.item.id) ~= plan.membership then
                return "cancel"
            end
            return choice
        end,
    })
end

function M.success_message(item)
    return "Moved session " .. quoted_name(item) .. " to trash."
end

return M
