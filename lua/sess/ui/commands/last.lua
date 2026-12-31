local session_api = require("sess.api.session")
local log = require("sess.log")

---@param ctx Sess.CommandContext
---@return boolean
return function(ctx)
    local ok, err, item, diagnostics = session_api.last()
    if not ok then
        if err == "no previous session" then
            err = "No previous session"
        end

        log.error(err or "Can't load previous session")

        return false
    end

    log.diagnostics(diagnostics)
    require("sess.ui.switch_feedback").session(item)

    return true
end
