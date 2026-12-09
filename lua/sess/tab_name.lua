local M = { variable = "sess_tab_name" }

local function normalize(value)
    if type(value) == "string" then
        local name = vim.trim((value:gsub("[%c]", " ")))
        return name ~= "" and name or nil
    end
end

function M.get(tab)
    local ok, value = pcall(vim.api.nvim_tabpage_get_var, tab, M.variable)
    return ok and normalize(value) or nil
end

function M.set(tab, value)
    vim.api.nvim_tabpage_set_var(tab, M.variable, normalize(value) or "")
end

function M.for_buffer(buf)
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
        return "[No Name]"
    end
    local name = vim.api.nvim_buf_get_name(buf)
    return name == "" and "[No Name]" or (vim.fn.fnamemodify(name, ":t"):gsub("[%c]", " "))
end

return M
