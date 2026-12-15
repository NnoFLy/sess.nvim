local resume = require("sess.api.resume")
local log = require("sess.log")

return function(context)
    local directory = context.args[1]
    if not directory then
        return require("sess.ui.telescope")("ws:")
    end

    local ok, err, _, diagnostics = resume.switch(directory)
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
    end
    return ok
end
