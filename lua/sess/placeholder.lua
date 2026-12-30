local buffer = require("sess.buffer")

local M = {}

function M.is_unchanged(buf, original)
    if original.tick == nil or not buffer.is_pristine(buf) then
        return false
    end
    local opts = vim.bo[buf]
    return vim.api.nvim_buf_get_changedtick(buf) == original.tick
        and opts.buftype == original.buftype
        and opts.bufhidden == original.bufhidden
end

return M
