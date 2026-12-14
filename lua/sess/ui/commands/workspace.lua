local api = require("sess.api")
local log = require("sess.log")

return function(context)
    if not context.args[1] then
        log.error("Usage: :Sess workspace {directory}; use :Sess ws: to browse saved workspaces")
        return false
    end
    local ok, err, _, diagnostics = api.workspace.switch(context.args[1])
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
    end
    return ok
end
