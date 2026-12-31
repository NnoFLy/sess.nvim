local session_api = require("sess.api.session")
local log = require("sess.log")
local load_or_create = require("sess.ui.load_or_create")
local path = require("sess.ui.path")

return function(ctx)
    local target = ctx.args[1] or vim.fn.getcwd()
    local ok, err, item, diagnostics, created
    local explicit_path = path.is_path(target)
    if explicit_path then
        ok, err, item, diagnostics, created = load_or_create.run(target)
    else
        ok, err, item, diagnostics = session_api.load(target)
    end
    log.diagnostics(diagnostics)
    if not ok then
        -- Only a clean lookup miss gets a path hint, not a failed transition or a damaged store.
        if not explicit_path and err == "session not found: " .. vim.trim(target) then
            local relative = "./" .. target
            if
                not target:find("[%c]")
                and path.unescape(relative) == relative
                and vim.fn.isdirectory(relative) == 1
            then
                err = err
                    .. "; to use the directory, run :Sess load "
                    .. vim.fn.fnameescape(relative)
            end
        end
        log.error(err)
        return false
    end

    if created then
        log.info("Current session: " .. item.metadata.name)
    else
        require("sess.ui.switch_feedback").session(item)
    end
    return true
end
