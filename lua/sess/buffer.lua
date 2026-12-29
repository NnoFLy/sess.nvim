local M = {}

function M.is_pristine(buf)
    if not vim.api.nvim_buf_is_loaded(buf) then
        return false
    end
    local options = vim.bo[buf]
    return not options.modified
        and options.modifiable
        and not options.readonly
        and options.filetype == ""
        and vim.api.nvim_buf_get_name(buf) == ""
        and vim.api.nvim_buf_line_count(buf) == 1
        and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
end

return M
