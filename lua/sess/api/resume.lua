local opts = require("sess.api.opts")
local scope = require("sess.lifecycle.operation_scope")
local resume = require("sess.lifecycle.resume")

local M = {}

-- Only the startup adapter binds an anchor. Keep replay and exit publication
-- under the same observer guard as ordinary operations.
---@param anchor string Validated directory from the startup adapter.
---@param is_safe fun(bufhidden: (fun(buf: integer): string)?): boolean Rechecks the launch editor before replay.
---@return boolean, string?, Sess.ResumeResult?, string[]?
function M.startup(anchor, is_safe)
    if not opts.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    return scope.wrap(resume.startup, true)(anchor, is_safe, { hooks = opts.get().hooks })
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
