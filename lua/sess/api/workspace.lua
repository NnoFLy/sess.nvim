local options = require("sess.api.opts")
local scope = require("sess.lifecycle.operation_scope")
local storage = require("sess.storage")
local persistence = require("sess.lifecycle.workspace_persistence")
local switch = scope.wrap(require("sess.lifecycle.workspace").switch, true)

local M = {}

local uninitialized = "sess.nvim is not initialized; call setup() first"

function M.list()
    if not options.is_setup() then
        return false, uninitialized
    end
    local entries, err, diagnostics = storage.list_workspace_entries()
    return err == nil, err, entries, diagnostics
end

function M.switch(directory)
    if not options.is_setup() then
        return false, uninitialized
    end
    return switch(directory, nil, options.get())
end

function M.available(anchor, identity)
    if not options.is_setup() then
        return false, uninitialized
    end
    local ok, err, _, fresh = storage.read_workspace(anchor)
    if not ok then
        return false, err
    end
    if not fresh or not vim.deep_equal(fresh, identity) then
        return false, "saved workspace changed or is no longer available"
    end
    return true
end

function M.switch_saved(anchor, identity)
    if not options.is_setup() then
        return false, uninitialized
    end
    if type(identity) ~= "table" then
        return false, "saved workspace identity is required"
    end
    return switch(anchor, identity, options.get())
end

local function mutation(operation)
    local run = scope.wrap(function(anchor, identity)
        local ok, err, warning = operation(anchor, identity)
        return ok, err, nil, warning and { warning } or {}
    end, true)
    return function(anchor, identity)
        if not options.is_setup() then
            return false, uninitialized
        end
        return run(anchor, identity)
    end
end

M.toggle_pin = mutation(storage.toggle_workspace_pin)
M.delete = mutation(persistence.delete)

return M
