local editor = require("sess.editor")

local M = {}

-- Rollback is limited to reversible editor state. User callbacks, deleted
-- buffers, and stopped jobs are external.
function M.change(action)
    local original = editor.capture()
    local ok, result = editor.protected(action)
    if not ok then
        local restored, restore_err = editor.protected(function()
            editor.restore(original, true)
            local missing = {}
            for buf in pairs(original.buffers) do
                if not vim.api.nvim_buf_is_valid(buf) then
                    missing[#missing + 1] = buf
                end
            end
            if #missing > 0 then
                table.sort(missing)
                error("could not restore deleted buffers: " .. table.concat(missing, ", "))
            end
        end)

        return false,
            tostring(result)
                .. (restored and "" or ("; rollback failed: " .. tostring(restore_err)))
    end

    return true, nil, result
end

return M
