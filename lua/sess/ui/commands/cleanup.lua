local opts_api = require("sess.api.opts")
local log = require("sess.log")

return function()
    if opts_api.get().trash_retention_days == false then
        log.info("Trash cleanup is disabled; set trash_retention_days to enable it")
        return true
    end
    local ok, err, removed, diagnostics = require("sess.api.session").cleanup_deleted()
    log.diagnostics(diagnostics)
    if not ok then
        log.error(
            ("Trash cleanup stopped after removing %d session(s): %s"):format(removed or 0, err)
        )
        return false
    end
    if removed == 0 then
        log.info("No expired sessions in trash")
    else
        log.info(("Permanently removed %d expired session(s) from trash"):format(removed))
    end
    return true
end
