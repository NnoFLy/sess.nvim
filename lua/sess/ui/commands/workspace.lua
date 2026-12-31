local resume = require("sess.api.resume")
local log = require("sess.log")

return function(context)
    local directory = context.args[1]
    if not directory then
        return require("sess.ui.telescope")("ws:")
    end

    local previous_anchor = require("sess.state").get_workspace_anchor()
    local ok, err, _, diagnostics = resume.switch(directory)
    log.diagnostics(diagnostics)
    if ok then
        require("sess.ui.switch_feedback").workspace(previous_anchor)
    else
        log.error(err)
    end
    return ok
end
