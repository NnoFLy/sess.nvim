local M = {}

function M.restored(item)
    return ('Restored snapshot "%s" (%s); not loaded.'):format(
        vim.fn.strtrans(item.metadata.name),
        vim.fn.strtrans(item.metadata.cwd)
    )
end

function M.recovery_hint()
    local hint =
        "Use :Sess restore {target}. For completion, type :Sess restore followed by a space, then press Tab."
    if pcall(require, "telescope") and pcall(require, "telescope._extensions.sess.pickers") then
        return hint .. " Browse snapshots with :Sess trash:."
    end
    return hint
end

return M
