local editor = require("sess.editor")
local state = require("sess.state")
local storage = require("sess.storage")

local M = {}

function M.editor_is_safe(bufhidden)
    if state.get_current_session() then
        return true
    end
    local parked = {}
    for _, view in pairs(state.get_views()) do
        for buf in pairs(view.buffers) do
            parked[buf] = true
        end
    end
    -- Switching away from an empty workspace may reuse Sess's placeholder.
    return editor.is_empty_startup(bufhidden, parked, true)
end

function M.check_record(anchor, identity)
    if vim.fn.isdirectory(anchor) ~= 1 then
        return false, "workspace directory is no longer available: " .. anchor
    end
    local ok, err, _, fresh = storage.read_workspace(anchor)
    if not ok then
        return false, err
    end
    if not vim.deep_equal(identity, fresh) then
        return false, "saved workspace changed during switch"
    end
    return true
end

return M
