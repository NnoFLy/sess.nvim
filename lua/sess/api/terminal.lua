local options = require("sess.api.opts")
local inventory = require("sess.terminal.inventory")

local M = {}

function M.list(opts)
    if not options.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    local entries, err, diagnostics = inventory.list(true, opts)
    return entries ~= nil, err, entries, diagnostics
end

function M.preview(entry)
    return inventory.preview(entry)
end

function M.available(entry, action)
    return inventory.available(entry, true, action)
end

function M.open(entry)
    return inventory.open(entry, true)
end

local function act(action, entry, confirm)
    if not options.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    return inventory.act(action, entry, confirm)
end

function M.browse(entry)
    return act("browse", entry)
end

function M.open_history(entry)
    return act("history", entry)
end

function M.stop(entry, confirm)
    return act("stop", entry, confirm)
end

function M.remove(entry, confirm)
    return act("remove", entry, confirm)
end

function M.recover(confirm)
    if not options.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    return require("sess.terminal.operations").recover(confirm)
end

return M
