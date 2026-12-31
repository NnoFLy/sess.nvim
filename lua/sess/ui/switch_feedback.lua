local log = require("sess.log")
local state = require("sess.state")

local M = {}

function M.session(item)
    if not item then
        return
    end
    local sidebar = package.loaded["sess.ui.sidebar"]
    if not (sidebar and sidebar.session_visible and sidebar.is_open()) then
        log.info("Current session: " .. item.metadata.name)
        return
    end
    -- The sidebar follows a load on a scheduled redraw. Only suppress feedback
    -- once the new current row is actually visible, not just when it is open.
    vim.schedule(function()
        if sidebar.session_visible(item) then
            return
        end
        local current = state.get_current_session()
        if current and current.id == item.id then
            log.info("Current session: " .. current.metadata.name)
        end
    end)
end

function M.workspace(previous_anchor)
    local anchor = state.get_workspace_anchor()
    if anchor and anchor ~= previous_anchor then
        -- A current session name does not identify the workspace anchor.
        log.info("Workspace anchor: " .. anchor)
    end
end

return M
