local session_api = require("sess.api.session")
local log = require("sess.log")

---@param ctx Sess.CommandContext
---@return boolean
return function(ctx)
    local target = ctx.args[1]
    local ok, err, item = session_api.resolve(target)
    if not ok then
        log.error(err or "Session was not found")

        return false
    end

    local choice = vim.fn.confirm("Delete session " .. item.metadata.name .. "?", "&Yes\n&No", 2)
    if choice ~= 1 then
        return true
    end

    local deleted, delete_err, _, diagnostics = session_api.delete(item, {
        confirm = require("sess.ui.terminal").confirm_session,
    })
    if not deleted then
        if delete_err == "delete cancelled" then
            log.info("Delete cancelled")
            return true
        end
        log.error(delete_err or "Failed to delete session")

        return false
    end

    log.diagnostics(diagnostics)
    log.info("Session deleted: " .. item.metadata.name)

    return true
end
