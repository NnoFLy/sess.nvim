local session_api = require("sess.api.session")
local log = require("sess.log")
local snapshot = require("sess.ui.snapshot")

return function(context)
    if #context.args == 0 then
        log.error(snapshot.recovery_hint())
        return false
    end

    local ok, err, item, diagnostics = session_api.restore(context.args[1])
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err or "Failed to restore session")
        return false
    end
    log.info(snapshot.restored(item))
    return true
end
