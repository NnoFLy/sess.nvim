local session_api = require("sess.api.session")
local log = require("sess.log")
local terminal = require("sess.ui.terminal")
local snapshot = require("sess.ui.snapshot")

local function moved_message(count)
    if count == 0 then
        return "No session snapshots were moved to trash."
    end
    return ("Moved %d session snapshot%s to trash. %s"):format(
        count,
        count == 1 and "" or "s",
        snapshot.recovery_hint()
    )
end

return function()
    local ok, err, removed, diagnostics = session_api.delete_all({
        confirm_all = function(count)
            return vim.fn.confirm(
                ("Move all %d stored sessions to trash, including pinned sessions?"):format(count)
                    .. "\nThis can permanently remove terminal history and stop running workloads.",
                "&Delete\n&Cancel",
                2
            ) == 1
        end,
        confirm = terminal.confirm_session,
    })
    log.diagnostics(diagnostics)
    removed = removed or 0
    if not ok then
        local progress = moved_message(removed)
        if removed > 0 then
            progress = progress .. " The other session snapshots were not moved."
        end
        if err == "delete cancelled" then
            log.info("Delete all cancelled. " .. progress)
            return true
        end
        log.error(("Delete all stopped: %s\n%s"):format(err, progress))
        return false
    end
    log.info(removed == 0 and "No stored sessions to delete" or moved_message(removed))
    return true
end
