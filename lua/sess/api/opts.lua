local M = {}

local program_status_token = require("sess.agent.program_status_token")

local loaded = false
local configured

local defaults = {
    paths = {},
    auto_resume = true,
    auto_save = true,
    log_level = "info",
    exclude_filetypes = { "gitcommit" },
    store_path = vim.fn.stdpath("data") .. "/sess.nvim",
    trash_retention_days = false,
    hooks = {},
    worktree = { root = false },
    integrations = {
        git = { enabled = true },
        tmux = {
            history_limit = 2000,
            interactive_commands = false,
            auto_close_commands = {},
            custom_shell = {},
            restore_on_reboot = true,
        },
    },
    marks = { enabled = true, keymaps = { prefix = "<C-q>", set_prefix = "<C-q><C-b>" } },
    terminal_icons = true,
    terminal_follow_cwd = false,
    agent_programs = {},
    tabline = { enabled = true, show_agent_status = false, status_style = "full" },
    notifications = { enabled = true, done = true, blocked = false, refresh_interval = 1000 },
    sidebar = {
        enabled = true,
        position = "left",
        width = 32,
        mode = "tabs",
        active_expand = "all",
        cursor_follow = "tab",
        refresh_interval = 1000,
        keymaps = {
            accept = "<CR>",
            toggle_expansion = "<Tab>",
            toggle_all = "<S-Tab>",
            next_session = "<C-j>",
            prev_session = "<C-k>",
            refresh = "r",
            refresh_alt = "<C-r>",
            rename = "rr",
            unload = "uu",
            delete = "dd",
            toggle_pin = "p",
            copy_path = "yp",
            focus_agent = "<C-o>",
            inspect = "i",
            acknowledge = "a",
            show_completed = "<C-g>",
            browse_output = "gb",
            stop_terminal = "gS",
            help = "?",
            close = "q",
            close_alt = "<Esc>",
            accept_mouse = "<2-LeftMouse>",
        },
    },
}

local function validate_marks(marks)
    if type(marks) ~= "table" then
        return false, "marks must be a table"
    end
    for name in pairs(marks) do
        if defaults.marks[name] == nil then
            return false, "unknown marks option: " .. tostring(name)
        end
    end
    if type(marks.enabled) ~= "boolean" then
        return false, "marks.enabled must be boolean"
    end
    if type(marks.keymaps) ~= "table" then
        return false, "marks.keymaps must be a table"
    end
    for name, prefix in pairs(marks.keymaps) do
        if defaults.marks.keymaps[name] == nil then
            return false, "unknown marks.keymaps option: " .. tostring(name)
        end
        if type(prefix) ~= "string" or vim.keycode(prefix) == "" or prefix:find("\0", 1, true) then
            return false, "marks.keymaps." .. name .. " must be a non-empty key specification"
        end
    end
    return true
end

-- A new implicit shortcut must not replace or delay an existing custom key.
local function preserve_sidebar_keymaps(merged, explicit)
    if type(merged) ~= "table" or type(explicit) ~= "table" then
        return
    end
    for _, name in ipairs({ "show_completed", "browse_output", "stop_terminal" }) do
        if explicit[name] == nil then
            local default = vim.keycode(defaults.sidebar.keymaps[name])
            for _, value in pairs(explicit) do
                if type(value) == "string" and value ~= "" then
                    local key = vim.keycode(value)
                    if key and (vim.startswith(default, key) or vim.startswith(key, default)) then
                        merged[name] = false
                        break
                    end
                end
            end
        end
    end
end

local function validate_sidebar_keymaps(sidebar)
    local keymaps = sidebar.keymaps
    if type(keymaps) ~= "table" then
        return false, "sidebar.keymaps must be a table"
    end
    local seen = {}
    for name, value in pairs(keymaps) do
        if defaults.sidebar.keymaps[name] == nil then
            return false, "unknown sidebar.keymaps option: " .. tostring(name)
        end
        if value ~= false then
            local key = type(value) == "string" and vim.keycode(value)
            if not key or key == "" or value:find("\0", 1, true) then
                return false,
                    "sidebar.keymaps." .. name .. " must be false or a non-empty key specification"
            end
            if name == "accept_mouse" and not vim.fn.keytrans(key):match("^<[%w%-]+Mouse>$") then
                return false, "sidebar.keymaps.accept_mouse must be false or a mouse button press"
            end
            if seen[key] then
                return false, "sidebar.keymaps entries conflict: " .. seen[key] .. " and " .. name
            end
            seen[key] = name
        end
    end
    return true
end

local function validate_sidebar(sidebar)
    if type(sidebar) ~= "table" then
        return false, "sidebar must be a table"
    end
    local known = {
        enabled = true,
        position = true,
        width = true,
        mode = true,
        -- Accept legacy bounds so existing configurations can still open the sidebar.
        min_width = true,
        max_width = true,
        active_expand = true,
        cursor_follow = true,
        refresh_interval = true,
        keymaps = true,
    }
    for name in pairs(sidebar) do
        if not known[name] then
            return false, "unknown sidebar option: " .. tostring(name)
        end
    end
    if type(sidebar.enabled) ~= "boolean" then
        return false, "sidebar.enabled must be boolean"
    end
    if sidebar.mode ~= "agents" and sidebar.mode ~= "tabs" then
        return false, "sidebar.mode must be agents or tabs"
    end
    if sidebar.position ~= "left" and sidebar.position ~= "right" then
        return false, "sidebar.position must be left or right"
    end
    if
        sidebar.active_expand ~= "all"
        and sidebar.active_expand ~= "current"
        and sidebar.active_expand ~= "none"
    then
        return false, "sidebar.active_expand must be all, current or none"
    end
    local cursor_follow = sidebar.cursor_follow
    if cursor_follow ~= "tab" and cursor_follow ~= "session" and cursor_follow ~= "none" then
        return false, "sidebar.cursor_follow must be tab, session or none"
    end
    for _, name in ipairs({ "width", "refresh_interval" }) do
        local value = sidebar[name]
        if type(value) ~= "number" or value % 1 ~= 0 or value <= 0 then
            return false, "sidebar." .. name .. " must be a positive integer"
        end
    end
    return validate_sidebar_keymaps(sidebar)
end

M.validate_sidebar = validate_sidebar

local function validate_tabline(tabline)
    if type(tabline) ~= "table" then
        return false, "tabline must be a table"
    end
    for name in pairs(tabline) do
        if defaults.tabline[name] == nil then
            return false, "unknown tabline option: " .. tostring(name)
        end
    end
    for _, name in ipairs({ "enabled", "show_agent_status" }) do
        if type(tabline[name]) ~= "boolean" then
            return false, "tabline." .. name .. " must be boolean"
        end
    end
    local style = tabline.status_style
    if style ~= "full" and style ~= "compact" and style ~= "attention" and style ~= "auto" then
        return false, "tabline.status_style must be full, compact, attention, or auto"
    end
    return true
end

local function validate_notifications(notifications)
    if type(notifications) ~= "table" then
        return false, "notifications must be a table"
    end
    for name in pairs(notifications) do
        if defaults.notifications[name] == nil then
            return false, "unknown notifications option: " .. tostring(name)
        end
    end
    for _, name in ipairs({ "enabled", "done", "blocked" }) do
        if type(notifications[name]) ~= "boolean" then
            return false, "notifications." .. name .. " must be boolean"
        end
    end
    local interval = notifications.refresh_interval
    if type(interval) ~= "number" or interval <= 0 or interval >= 2 ^ 53 or interval % 1 ~= 0 then
        return false, "notifications.refresh_interval must be a positive integer below 2^53"
    end
    return true
end

local function validate_integrations(integrations)
    if type(integrations) ~= "table" then
        return false, "integrations must be a table"
    end
    for name in pairs(integrations) do
        if name ~= "git" and name ~= "tmux" then
            return false, "unknown integration: " .. tostring(name)
        end
    end
    local git = integrations.git
    if type(git) ~= "table" then
        return false, "integrations.git must be a table"
    end
    for name in pairs(git) do
        if name ~= "enabled" then
            return false, "unknown git integration option: " .. tostring(name)
        end
    end
    if type(git.enabled) ~= "boolean" then
        return false, "integrations.git.enabled must be a boolean"
    end
    local tmux = integrations.tmux
    if type(tmux) ~= "table" then
        return false, "integrations.tmux must be a table"
    end
    for name in pairs(tmux) do
        if
            name ~= "server_name"
            and name ~= "history_limit"
            and name ~= "interactive_commands"
            and name ~= "auto_close_commands"
            and name ~= "custom_shell"
            and name ~= "restore_on_reboot"
            and name ~= "agent_resume"
            and name ~= "agent_resume_on_reboot"
        then
            return false, "unknown tmux integration option: " .. tostring(name)
        end
    end
    if type(tmux.interactive_commands) ~= "boolean" then
        return false, "integrations.tmux.interactive_commands must be a boolean"
    end
    if not vim.islist(tmux.auto_close_commands) then
        return false, "integrations.tmux.auto_close_commands must be a list of executable names"
    end
    for _, name in ipairs(tmux.auto_close_commands) do
        if type(name) ~= "string" or not name:match("^[a-zA-Z0-9._+-]+$") then
            return false,
                "integrations.tmux.auto_close_commands must contain only executable basenames"
        end
    end
    local custom_shell = tmux.custom_shell
    if type(custom_shell) ~= "table" then
        return false, "integrations.tmux.custom_shell must be a table"
    end
    for name, value in pairs(custom_shell) do
        if name ~= "shell" and name ~= "script_file" and name ~= "script" then
            return false, "unknown custom_shell option: " .. tostring(name)
        end
        if
            type(value) ~= "string"
            or value:find("\0", 1, true)
            or (value == "" and name ~= "script")
        then
            return false, "integrations.tmux.custom_shell." .. name .. " must be a valid string"
        end
    end
    for _, name in ipairs({ "restore_on_reboot", "agent_resume", "agent_resume_on_reboot" }) do
        if (name == "restore_on_reboot" or tmux[name] ~= nil) and type(tmux[name]) ~= "boolean" then
            return false, "integrations.tmux." .. name .. " must be a boolean"
        end
    end
    local server_name = tmux.server_name
    if
        server_name ~= nil
        and (
            type(server_name) ~= "string"
            or not server_name:match("^[a-zA-Z0-9._-]+$")
            or server_name == "."
            or server_name == ".."
        )
    then
        return false,
            "integrations.tmux.server_name must be nil or a socket name using letters, digits, ., _, or -"
    end
    local limit = tmux.history_limit
    if type(limit) ~= "number" or limit < 0 or limit > 100000 or limit % 1 ~= 0 then
        return false, "integrations.tmux.history_limit must be an integer from 0 to 100000"
    end
    return true
end

function M.validate_hooks(hooks)
    if type(hooks) ~= "table" then
        return false, "hooks must be a table"
    end

    for name, callback in pairs(hooks) do
        if name ~= "before_transition" and name ~= "after_operation" then
            return false, "unknown hook: " .. tostring(name)
        end

        if type(callback) ~= "function" then
            return false, "hooks." .. name .. " must be a function"
        end
    end

    return true
end

function M.setup(user_opts)
    if loaded then
        return false, "sess.nvim is already loaded"
    end

    if user_opts ~= nil and type(user_opts) ~= "table" then
        return false, "options must be a table"
    end

    user_opts = user_opts or {}
    if user_opts.smart_auto_load ~= nil then
        return false,
            "smart_auto_load was removed; use auto_resume = false to disable workspace resume"
    end
    for name in pairs(user_opts) do
        if defaults[name] == nil then
            return false, "unknown option: " .. tostring(name)
        end
    end

    local ok, candidate = pcall(vim.tbl_deep_extend, "force", vim.deepcopy(defaults), user_opts)
    if not ok then
        return false, tostring(candidate)
    end

    local valid_marks, marks_err = validate_marks(candidate.marks)
    if not valid_marks then
        return false, marks_err
    end

    if type(candidate.sidebar) == "table" and type(user_opts.sidebar) == "table" then
        preserve_sidebar_keymaps(candidate.sidebar.keymaps, user_opts.sidebar.keymaps)
    end
    local valid_sidebar, sidebar_err = validate_sidebar(candidate.sidebar)
    if not valid_sidebar then
        return false, sidebar_err
    end
    candidate.sidebar.min_width, candidate.sidebar.max_width = nil, nil

    local valid_tabline, tabline_err = validate_tabline(candidate.tabline)
    if not valid_tabline then
        return false, tabline_err
    end

    if type(candidate.agent_programs) ~= "table" then
        return false, "agent_programs must be a table"
    end
    for executable, app in pairs(candidate.agent_programs) do
        if
            type(executable) ~= "string"
            or #executable > 64
            or not executable:match("^[a-z0-9][a-z0-9_.+-]*$")
            or not program_status_token.valid(app)
        then
            return false, "agent_programs must map executable basenames to OSC application names"
        end
    end

    local valid_notifications, notifications_err = validate_notifications(candidate.notifications)
    if not valid_notifications then
        return false, notifications_err
    end

    for _, name in ipairs({ "paths", "exclude_filetypes" }) do
        if type(candidate[name]) ~= "table" or not vim.islist(candidate[name]) then
            return false, name .. " must be a list"
        end

        for _, value in ipairs(candidate[name]) do
            if type(value) ~= "string" or vim.trim(value) == "" then
                return false, name .. " entries must be non-empty strings"
            end
        end
    end

    if not ({ debug = true, info = true, warn = true, error = true })[candidate.log_level] then
        return false, "log_level must be debug, info, warn or error"
    end

    if type(candidate.worktree) ~= "table" then
        return false, "worktree must be a table"
    end
    for key in pairs(candidate.worktree) do
        if key ~= "root" then
            return false, "unknown worktree option: " .. tostring(key)
        end
    end
    local worktree_root = candidate.worktree.root
    if
        worktree_root ~= false
        and (
            not require("sess.path").is_absolute(worktree_root)
            or vim.tbl_contains(vim.split(worktree_root, "/", { plain = true }), "..")
        )
    then
        return false, "worktree.root must be false or an absolute path without parent traversal"
    end

    if type(candidate.auto_save) ~= "boolean" then
        return false, "auto_save must be boolean"
    end

    if type(candidate.terminal_icons) ~= "boolean" then
        return false, "terminal_icons must be boolean"
    end

    if type(candidate.terminal_follow_cwd) ~= "boolean" then
        return false, "terminal_follow_cwd must be boolean"
    end

    local valid_integrations, integrations_err = validate_integrations(candidate.integrations)
    if not valid_integrations then
        return false, integrations_err
    end

    if type(candidate.auto_resume) ~= "boolean" then
        return false, "auto_resume must be boolean"
    end

    local valid, err = M.validate_hooks(candidate.hooks)
    if not valid then
        return false, err
    end

    local retention = candidate.trash_retention_days
    if
        retention ~= false and (type(retention) ~= "number" or retention < 1 or retention % 1 ~= 0)
    then
        return false, "trash_retention_days must be false or a positive integer"
    end

    local storage = require("sess.storage")
    local called, ok, storage_err = pcall(storage.init, candidate.store_path)
    if not called then
        return false, tostring(ok)
    end

    if not ok then
        return false, storage_err
    end

    configured = candidate
    loaded = true
    require("sess.ui.sidebar").configure(candidate.sidebar, candidate.integrations.git.enabled)
    if candidate.tabline.enabled then
        require("sess.ui.tabline").install()
    end
    require("sess.autocmd").setup(candidate)

    local diagnostics = {}
    if candidate.marks.enabled then
        local mapped, mapping_err =
            pcall(require("sess.ui.marks").map_keys, candidate.marks.keymaps)
        if not mapped then
            diagnostics[#diagnostics + 1] = "Could not install mark shortcuts: "
                .. tostring(mapping_err)
        end
    end
    if retention == false then
        return true, nil, diagnostics
    end

    local cleaned, cleanup_err, removed, cleanup_diagnostics = storage.cleanup_trash(retention)
    vim.list_extend(diagnostics, cleanup_diagnostics)
    if not cleaned then
        diagnostics[#diagnostics + 1] = ("Trash cleanup stopped after removing %d session(s): %s"):format(
            removed,
            cleanup_err
        )
    end

    return true, nil, diagnostics
end

function M.is_setup()
    return loaded
end

function M.get()
    return vim.deepcopy(configured or defaults)
end

function M.agent_program(executable)
    return (configured or defaults).agent_programs[executable]
end

function M.terminal_icons_enabled()
    return (configured or defaults).terminal_icons
end

function M.terminal_follow_cwd_enabled()
    return (configured or defaults).terminal_follow_cwd
end

function M.tabline_agent_status_enabled()
    local tabline = (configured or defaults).tabline
    return tabline.enabled and tabline.show_agent_status
end

function M.tabline_status_style()
    return (configured or defaults).tabline.status_style
end

return M
