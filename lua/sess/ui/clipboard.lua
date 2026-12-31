local M = {}

function M.copy_path(path)
    local ok, result = pcall(vim.fn.setreg, "+", path)
    if not ok then
        return false, "failed to copy session path: " .. tostring(result)
    end
    if result ~= 0 then
        return false, "failed to copy session path"
    end
    return true, "Copied path"
end

return M
