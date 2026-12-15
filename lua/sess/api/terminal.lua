local options = require("sess.api.opts")
local inventory = require("sess.terminal.inventory")

local M = {}

function M.list()
    if not options.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    local entries, err, diagnostics = inventory.list(true)
    return entries ~= nil, err, entries, diagnostics
end

function M.preview(entry)
    return inventory.preview(entry)
end

function M.available(entry)
    return inventory.available(entry, true)
end

function M.open(entry)
    return inventory.open(entry, true)
end

function M.remove(entry, confirm)
    if entry.kind ~= "persistent" then
        return false, "only persistent terminals can be removed"
    end
    local ok, err = inventory.available(entry, false)
    if not ok then
        return false, err
    end
    return require("sess.terminal.operations").act("remove", entry.terminal, confirm)
end

return M
