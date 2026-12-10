local M = {}

local function has_nul(value)
    return type(value) == "string" and value:find("\0", 1, true) ~= nil
end

---@param value unknown
---@return boolean
function M.is_absolute(value)
    if type(value) ~= "string" or value == "" or has_nul(value) then
        return false
    end

    local ok, result = pcall(vim.fn.isabsolutepath, value)

    return ok and result == 1
end

--- Format a path for display. An optional normalized absolute root uses its folder name
--- for an exact match and ./paths for its descendants.
---@param value unknown
---@param root? string
---@return string?
function M.display(value, root)
    if type(value) ~= "string" or value == "" or has_nul(value) then
        return nil
    end
    if not M.is_absolute(value) then
        return value
    end
    if root then
        if value == root then
            local folder = vim.fs.basename(root)
            return folder ~= "" and folder or root
        end
        local prefix = root:sub(-1) == "/" and root or root .. "/"
        if vim.startswith(value, prefix) then
            return "./" .. value:sub(#prefix + 1)
        end
    end
    return vim.fn.fnamemodify(value, ":~")
end

--- Normalize an absolute path without consulting the filesystem.
---@param value unknown
---@return string?
function M.normalize_absolute(value)
    if not M.is_absolute(value) then
        return nil
    end

    local ok, normalized = pcall(vim.fs.normalize, value, { expand_env = false })
    if not ok or type(normalized) ~= "string" or normalized == "" then
        return nil
    end

    return normalized
end

---@param value string
---@return string?
function M.canonical_absolute(value)
    local normalized = M.normalize_absolute(value)
    if not normalized then
        return nil
    end

    local realpath_ok, realpath = pcall(vim.uv.fs_realpath, normalized)
    if realpath_ok and realpath then
        return M.normalize_absolute(realpath)
    end

    return normalized
end

---@param value string
---@return string?
function M.identity(value)
    if type(value) ~= "string" or value == "" or has_nul(value) then
        return nil
    end

    local ok, absolute = pcall(vim.fn.fnamemodify, value, ":p")
    if not ok or type(absolute) ~= "string" then
        return nil
    end

    return M.canonical_absolute(absolute)
end

return M
