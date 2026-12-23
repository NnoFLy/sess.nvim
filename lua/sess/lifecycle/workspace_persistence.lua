local state = require("sess.state")
local storage = require("sess.storage")

local M = {}

function M.delete(anchor, identity)
    local ok, err, warning = storage.delete_workspace(anchor, identity)
    if ok and state.get_workspace_anchor() == anchor then
        state.suspend_workspace_publication()
    end
    return ok, err, warning
end

---@param anchor string
---@param record Sess.WorkspaceMembership
---@param diagnostics string[]
function M.publish(anchor, record, diagnostics)
    local ok, err, warning, written =
        storage.write_workspace(anchor, record, state.workspace_has_saved_record())
    if warning then
        diagnostics[#diagnostics + 1] = warning
    end
    if ok then
        if written then
            state.note_workspace_publication()
        else
            -- Another editor removed the saved record. Keep the live context.
            state.suspend_workspace_publication()
        end
    end
    return ok, err, (not ok or written) and record or nil
end

-- A successful restore has already committed. Metadata failure is diagnostic
-- and must not overwrite a record replaced while the editor was loading.
function M.record_use(anchor, identity, diagnostics)
    if not identity then
        return
    end
    local ok, err, warning = storage.touch_workspace(anchor, identity)
    if not ok or warning then
        diagnostics[#diagnostics + 1] = "workspace last use: " .. (err or warning)
    end
end

return M
