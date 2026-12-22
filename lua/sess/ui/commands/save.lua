local session_api = require("sess.api.session")
local log = require("sess.log")

return function()
    local ok, err, _, diagnostics = session_api.save()
    if not ok then
        log.error(err)

        return false
    end

    log.diagnostics(diagnostics)

    return true
end
