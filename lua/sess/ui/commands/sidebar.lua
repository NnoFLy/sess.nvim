local sidebar = require("sess.ui.sidebar")

local actions = {
    close = sidebar.close,
    focus = sidebar.focus,
    open = function()
        return sidebar.open(false)
    end,
    toggle = sidebar.toggle,
}

return function(ctx)
    local action = ctx.args[1] or "toggle"
    local handler = actions[action]
    if not handler then
        return false,
            ("Unknown sidebar action: %s (expected close, focus, open, or toggle)"):format(action)
    end
    return handler()
end
