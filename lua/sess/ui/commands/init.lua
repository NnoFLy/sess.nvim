local sidebar = require("sess.ui.sidebar")
local workspace = require("sess.ui.workspace")

return {
    cleanup = require("sess.ui.commands.cleanup"),
    create = require("sess.ui.commands.create"),
    delete = require("sess.ui.commands.delete"),
    delete_all = require("sess.ui.commands.delete_all"),
    last = require("sess.ui.commands.last"),
    mark = require("sess.ui.commands.mark"),
    move = function(ctx)
        return sidebar.move_session(ctx.args[1])
    end,
    next = sidebar.next_session,
    prev = sidebar.prev_session,
    list = require("sess.ui.commands.list"),
    load = require("sess.ui.commands.load"),
    pin = require("sess.ui.commands.pin"),
    rename = require("sess.ui.commands.rename"),
    restore = require("sess.ui.commands.restore"),
    save = require("sess.ui.commands.save"),
    term = require("sess.ui.terminal").create,
    terms = require("sess.ui.terminal").list,
    unload = require("sess.ui.commands.unload"),
    unmark = require("sess.ui.commands.unmark"),
    sidebar = require("sess.ui.commands.sidebar"),
    workspace = function(ctx)
        local directory = ctx.args[1]
        if directory then
            return workspace.switch(directory)
        end
        return workspace.pick()
    end,
}
