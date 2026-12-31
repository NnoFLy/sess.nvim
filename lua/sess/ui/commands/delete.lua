local session_api = require("sess.api.session")
local delete = require("sess.ui.session_delete")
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

    local plan, plan_err = delete.prepare(item)
    if not plan then
        log.error(plan_err)
        return false
    end
    if not delete.confirm(plan) then
        return true
    end

    local deleted, delete_err, removed, diagnostics = delete.execute(plan)
    log.diagnostics(diagnostics)
    if not deleted then
        if delete_err == "delete cancelled" then
            log.info("Delete cancelled")
            return true
        end
        log.error(delete_err or "Failed to delete session")

        return false
    end

    log.info(delete.success_message(removed))

    return true
end
