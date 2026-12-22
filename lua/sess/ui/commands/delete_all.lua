local session_api = require("sess.api.session")
local log = require("sess.log")
local terminal = require("sess.ui.terminal")

return function()
    local ok, err, removed, diagnostics = session_api.delete_all({
        confirm_all = function(count)
            return vim.fn.confirm(
                ("Move all %d stored sessions to trash?"):format(count),
                "&Delete\n&Cancel",
                2
            ) == 1
        end,
        confirm = terminal.confirm_session,
    })
    log.diagnostics(diagnostics)
    if err == "delete cancelled" then
        log.info(("Delete cancelled after deleting %d session(s)"):format(removed))
        return true
    end
    if not ok then
        log.error(("Delete all stopped after deleting %d session(s): %s"):format(removed or 0, err))
        return false
    end
    if removed == 0 then
        log.info("No stored sessions to delete")
    else
        log.info(("Moved %d session(s) to trash"):format(removed))
    end
    return true
end
