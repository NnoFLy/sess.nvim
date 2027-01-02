-- Temporary native sidebar popups; action targeting and pending state stay in sidebar.
local M = {}
local popup
local help_ns = vim.api.nvim_create_namespace("sess_sidebar_help")
local terminals = require("sess.ui.terminal")

local actions = {
    { "accept", "Load session, then focus selected/remembered agent", "row" },
    { "toggle_expansion", "Toggle parent session expansion", "row" },
    { "toggle_all", "Collapse all if any expanded; otherwise expand all" },
    { "next_session", "Next session header" },
    { "prev_session", "Previous session header" },
    { "move", "Move the selected session one position", "row" },
    { "refresh", "Refresh", nil, "refresh_alt" },
    { "rename", "Rename session", "rename" },
    { "unload", "Safely unload session (Save/Discard/Cancel; Stop/Cancel)", "row" },
    { "delete", "Delete stored session (confirmation)", "row" },
    { "toggle_pin", "Toggle pin", "row" },
    { "copy_path", "Copy full session cwd to + register", "row" },
    { "focus_agent", "Focus agent without switching sessions", "focus" },
    { "inspect", "Inspect agent status and evidence", "inspect" },
    { "acknowledge", "Acknowledge", "acknowledge" },
    { "show_completed", "Show completed", "row" },
    { "browse_output", "Browse output", "browse" },
    { "stop_terminal", "Stop", "stop" },
    { "help", "Open this help" },
    { "close", "Close sidebar", nil, "close_alt" },
}

local function restore_origin(current)
    if
        vim.api.nvim_get_current_tabpage() == current.origin_tab
        and vim.api.nvim_win_is_valid(current.origin)
    then
        pcall(vim.api.nvim_set_current_win, current.origin)
    end
end

function M.close()
    local current = popup
    if not current then
        return true
    end
    local caller = vim.api.nvim_get_current_win()
    local restore = vim.api.nvim_get_current_tabpage() == current.origin_tab
    current.closing = true
    if vim.api.nvim_win_is_valid(current.win) then
        local ok, closed = pcall(vim.api.nvim_win_close, current.win, true)
        if not ok or closed == false then
            current.closing = false
            return false
        end
    end
    popup = nil
    -- :tabnew can briefly display this scratch buffer in its new content
    -- window during TabEnter. Do not delete that window/tab underneath it;
    -- bufhidden=wipe cleans the buffer when the command replaces it.
    if vim.api.nvim_buf_is_valid(current.buf) and #vim.fn.win_findbuf(current.buf) == 0 then
        pcall(vim.api.nvim_buf_delete, current.buf, { force = true })
    end
    if not current.focused then
        return true
    elseif restore then
        restore_origin(current)
    elseif vim.api.nvim_win_is_valid(caller) then
        pcall(vim.api.nvim_set_current_win, caller)
    end
    return true
end

function M.is_showing()
    return popup ~= nil and not popup.focused
end

function M.scroll(direction)
    if not M.is_showing() or vim.api.nvim_get_current_win() ~= popup.origin then
        return false
    end
    vim.api.nvim_win_call(popup.win, function()
        vim.cmd.normal({ args = { vim.keycode(direction > 0 and "<C-e>" or "<C-y>") }, bang = true })
    end)
    return true
end

function M.close_if_origin_changed()
    if not M.is_showing() then
        return true
    end
    if
        vim.api.nvim_get_current_win() ~= popup.origin
        or vim.api.nvim_win_get_cursor(popup.origin)[1] ~= popup.origin_line
    then
        return M.close()
    end
    return true
end

local open_popup

function M.show(context)
    local controls = {}
    for _, action in ipairs({
        { "next_session", "scroll down" },
        { "prev_session", "scroll up" },
        { "help", "toggle help" },
        { "close", "dismiss" },
        { "close_alt", "dismiss" },
    }) do
        local name, description = unpack(action)
        local key = context.keymaps[name]
        if key then
            controls[#controls + 1] = key .. " " .. description
        end
    end
    local lines = {
        "SESS SIDEBAR ACTIONS",
        context.mode == "tabs"
                and "Session actions on tab, agent, or terminal rows target their parent."
            or "Session actions on agent or terminal rows target their parent.",
        table.concat(controls, "; "),
        "",
        "AGENT ATTENTION",
        "  :Sess next-blocked   Focus the next blocker across sessions (wraps)",
        "  :Sess next-done      Focus the next unseen finish across sessions",
        "  :Sess attention      Browse blockers and unseen finishes in Telescope",
        "  :Sess acknowledge    Acknowledge a finish in its focused live terminal",
        "  :Sess last           Return to the previous session",
        "",
    }
    local available, unavailable, groups_by_reason = {}, {}, {}
    local function add_action(action, reason)
        action[1] = action[1]:gsub("%c", vim.fn.keytrans)
        if not reason then
            available[#available + 1] = action
            return
        end
        local group = groups_by_reason[reason]
        if not group then
            group = { reason = reason, actions = {} }
            groups_by_reason[reason] = group
            unavailable[#unavailable + 1] = group
        end
        group.actions[#group.actions + 1] = action
    end
    local reasons = {
        row = context.row_reason,
        rename = context.row_reason or context.rename_reason,
        focus = context.focus_reason,
        inspect = context.inspect_reason,
        acknowledge = context.acknowledge and context.acknowledge.reason,
    }
    for _, action in ipairs(actions) do
        local name, description, condition, alias = unpack(action, 1, 4)
        local key = name == "move" and ":Sess move up / down" or context.keymaps[name]
        local alt = context.keymaps[alias]
        if key or alt then
            local terminal = context.terminal_actions and context.terminal_actions[condition]
            local reason = reasons[condition]
            if name == "accept" and context.accept_terminal then
                terminal = context.accept_terminal
            elseif name == "accept" then
                description = context.accept_label or description
                reason = reason or context.accept_reason
            elseif name == "inspect" then
                terminal = context.inspect_terminal
            end
            if terminal then
                description, reason = terminals.action_text(terminal), terminal.reason
            elseif name == "unload" and context.terminal_actions then
                description = "Unload session — keeps retained terminal history"
            elseif name == "delete" and context.terminal_actions then
                description = "Delete session — permanently removes terminal history"
            elseif condition == "browse" or condition == "stop" then
                reason = context.row_reason or "select a terminal workload"
            elseif name == "show_completed" and context.showing_completed then
                description = "Hide completed"
            elseif context.mode == "tabs" and name == "rename" then
                description = "Rename selected tab or session"
            elseif name == "acknowledge" and context.acknowledge then
                description = context.acknowledge.label
            elseif name == "focus_agent" and context.focus_label then
                description = context.focus_label
            elseif context.agent_actions and context.agent_actions[condition] then
                description = context.agent_actions[condition].label
            end
            if context.busy and name ~= "help" and name ~= "close" then
                reason = "action/refresh in progress"
            end
            local label = key and alt and (key .. " / " .. alt) or key or alt
            add_action({ label, description }, reason)
        end
    end
    local remove = context.terminal_actions and context.terminal_actions.remove
    if remove and not remove.available and remove.reason then
        -- Explain the restriction without advertising a Sidebar shortcut.
        add_action({ "—", terminals.action_text(remove) }, remove.reason)
    end
    add_action({ "<LeftMouse>", "Select row" })
    if context.keymaps.accept_mouse then
        add_action({ context.keymaps.accept_mouse, "Accept clicked row" })
    end

    local available_title = #lines
    lines[#lines + 1] = "AVAILABLE"
    for _, action in ipairs(available) do
        lines[#lines + 1] = string.format("  %-16s %s", action[1], action[2])
    end
    local unavailable_title
    if #unavailable > 0 then
        lines[#lines + 1] = ""
        unavailable_title = #lines
        lines[#lines + 1] = "UNAVAILABLE"
        for index, group in ipairs(unavailable) do
            if index > 1 then
                lines[#lines + 1] = ""
            end
            lines[#lines + 1] = "  ▸ " .. group.reason
            for _, action in ipairs(group.actions) do
                lines[#lines + 1] = string.format("    %-16s %s", action[1], action[2])
            end
        end
    end
    return open_popup(lines, available_title, unavailable_title, false)
end

function open_popup(lines, title, muted_from, focused)
    focused = focused ~= false
    if not M.close() then
        return false
    end
    local origin = vim.api.nvim_get_current_win()
    local origin_tab = vim.api.nvim_get_current_tabpage()
    local origin_line = not focused and vim.api.nvim_win_get_cursor(origin)[1] or nil
    local buf = vim.api.nvim_create_buf(false, true)
    local initialized, init_err = pcall(function()
        vim.b[buf].sess_transient_ui = true
        vim.bo[buf].buftype = "nofile"
        vim.bo[buf].bufhidden = "wipe"
        vim.bo[buf].swapfile = false
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.api.nvim_buf_add_highlight(buf, help_ns, "Title", title, 0, -1)
        if muted_from then
            vim.api.nvim_buf_add_highlight(buf, help_ns, "Title", muted_from, 0, -1)
            for row = muted_from + 1, #lines - 1 do
                vim.api.nvim_buf_add_highlight(buf, help_ns, "Comment", row, 0, -1)
            end
        end
        vim.bo[buf].modifiable = false
    end)
    if not initialized then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        require("sess.log").error("sidebar popup: " .. tostring(init_err))
        return false
    end
    local width = math.max(1, math.min(78, vim.o.columns - 4))
    local height = math.max(1, math.min(#lines, vim.o.lines - vim.o.cmdheight - 4))
    local ok, win = pcall(vim.api.nvim_open_win, buf, focused, {
        focusable = focused,
        mouse = true,
        relative = "editor",
        row = 1,
        col = math.max(0, math.floor((vim.o.columns - width) / 2) - 1),
        width = width,
        height = height,
        style = "minimal",
        border = "single",
    })
    if not ok then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        require("sess.log").error("sidebar popup: " .. tostring(win))
        return false
    end
    popup = {
        win = win,
        buf = buf,
        origin = origin,
        origin_tab = origin_tab,
        origin_line = origin_line,
        focused = focused,
    }
    local installed, install_err = pcall(function()
        vim.wo[win].wrap = true
        if focused then
            for _, key in ipairs({ "q", "<Esc>" }) do
                vim.keymap.set("n", key, M.close, { buffer = buf, silent = true, nowait = true })
            end
        end
        vim.api.nvim_create_autocmd("WinClosed", {
            pattern = tostring(win),
            once = true,
            callback = function()
                -- External closes also wipe the scratch buffer; don't retain stale ownership.
                if popup and popup.win == win then
                    local current = popup
                    popup = nil
                    if current.focused and not current.closing then
                        restore_origin(current)
                    end
                end
            end,
        })
    end)
    if not installed then
        M.close()
        require("sess.log").error("sidebar popup: " .. tostring(install_err))
        return false
    end
    return true
end

function M.inspect(details)
    return open_popup(vim.list_extend({ "SESS AGENT DETAILS", "q/<Esc> dismiss.", "" }, details), 0)
end

function M.inspect_terminal(details)
    return open_popup(
        vim.list_extend({ "SESS TERMINAL DETAILS", "q/<Esc> dismiss.", "" }, details),
        0
    )
end

return M
