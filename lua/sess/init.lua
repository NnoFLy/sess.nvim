local marks = require("sess.ui.marks")

return {
    set_mark = marks.set_mark,
    goto_mark = marks.goto_mark,

    next_session = function()
        return require("sess.ui.sidebar").next_session()
    end,
    prev_session = function()
        return require("sess.ui.sidebar").prev_session()
    end,
    move_session = function(direction)
        return require("sess.ui.sidebar").move_session(direction)
    end,

    -- The user-facing entry point reports failures even when returns are ignored.
    setup = function(opts)
        local ok, err, diagnostics = require("sess.api").opts.setup(opts)
        local log = require("sess.log")
        if not ok then
            log.error("Setup failed: " .. err)
        end
        log.diagnostics(diagnostics)

        return ok, err, diagnostics
    end,
}
