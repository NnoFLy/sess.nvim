local opts = require("sess.api.opts")
local scope = require("sess.lifecycle.operation_scope")
local resume = require("sess.lifecycle.resume")
local storage = require("sess.storage")

local M = {}

-- Only the startup adapter binds a launch anchor. Keep startup, explicit
-- switching, and exit publication under the ordinary observer guard.
---@param anchor string Validated directory from the startup adapter.
---@param is_safe fun(bufhidden: (fun(buf: integer): string)?): boolean Rechecks the launch editor before replay.
---@return boolean, string?, Sess.ResumeResult?, string[]?
function M.startup(anchor, is_safe)
    if not opts.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    return scope.wrap(resume.startup, true)(anchor, is_safe, { hooks = opts.get().hooks })
end

---@param directory string Existing workspace anchor directory.
---@return boolean, string?, Sess.ResumeResult?, string[]?
function M.switch(directory)
    if not opts.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    local options = opts.get()
    return scope.wrap(resume.switch, true)(directory, {
        hooks = options.hooks,
        auto_resume = options.auto_resume,
    })
end

---@return boolean, string?, string[]?, string[]?
function M.list()
    if not opts.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    return scope.wrap(storage.list_workspaces, false)()
end

---@param options Sess.Opts? Snapshot policy captured by the managed exit adapter.
---@return boolean, string?, Sess.WorkspaceRecord?, string[]?
function M.exit(options)
    if not opts.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    local configured = opts.get()
    return scope.wrap(resume.exit, true)(options or configured, configured.hooks)
end

return M
