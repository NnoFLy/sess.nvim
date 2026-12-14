local M = {}

-- Reserved for sess.nvim; keep the internal suffix to avoid common user groups.
local GROUP = "SessNvimInternal"
local stop_notifications

local function report(ok, err, _, diagnostics)
    local log = require("sess.log")
    if not ok then
        log.error(err or "Automatic session operation failed")
    end
    -- Partial failures can carry useful diagnostics from committed operations.
    log.diagnostics(diagnostics)
end

---@param opts Sess.Opts
function M.setup(opts)
    if stop_notifications then
        stop_notifications()
        stop_notifications = nil
    end
    local group = vim.api.nvim_create_augroup(GROUP, { clear = true })

    local restore_sidebar
    if opts.sidebar and opts.sidebar.enabled then
        restore_sidebar =
            require("sess.ui.sidebar").setup_preferences(group, opts.exclude_filetypes)
    end
    local after_startup = restore_sidebar
    local notifications = opts.notifications
    if
        notifications
        and notifications.enabled
        and (notifications.done or notifications.blocked)
    then
        local start_notifications
        start_notifications, stop_notifications =
            require("sess.ui.notifications").setup(group, notifications)
        after_startup = function()
            start_notifications()
            if restore_sidebar then
                restore_sidebar()
            end
        end
    end
    local start_directory = require("sess.lifecycle.operation_scope").wrap(
        require("sess.lifecycle.resume").startup_directory,
        true
    )
    require("sess.startup").setup(group, opts.smart_auto_load, function(mode, directory, recheck)
        if directory then
            report(start_directory(directory, opts.hooks, recheck))
        else
            report(require("sess.api.resume").startup(mode))
        end
    end, after_startup)

    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = group,
        callback = function()
            report(require("sess.api.resume").exit(opts))
        end,
    })
end

return M
