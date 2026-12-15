local workspace = require("sess.ui.workspace")

return function(context)
    local directory = context.args[1]
    if directory then
        return workspace.switch(directory)
    end
    return workspace.pick()
end
