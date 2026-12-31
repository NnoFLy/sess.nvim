local session_api = require("sess.api.session")
local log = require("sess.log")

return function()
    local ok, err, item, diagnostics = session_api.save()
    if not ok then
        log.error(err)

        return false
    end

    log.diagnostics(diagnostics)
    log.info("Saved session snapshot: " .. item.metadata.name)

    return true
end
