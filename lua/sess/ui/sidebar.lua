local opts = require("sess.api.opts")
local editor = require("sess.editor")
local git = require("sess.git")
local operation_scope = require("sess.lifecycle.operation_scope")
local icons = require("sess.ui.icons")
local log = require("sess.log")
local path = require("sess.path")
local display = require("sess.ui.display")
local attention = require("sess.ui.attention")
local attention_clock = require("sess.ui.attention_clock")
local help = require("sess.ui.sidebar_help")
local clipboard = require("sess.ui.clipboard")
local tabline = require("sess.ui.tabline")
local terminal_ui = require("sess.ui.terminal")
local runtime = require("sess.state")
local storage = require("sess.storage")
local tab_name = require("sess.tab_name")

local M = {}

local function api()
    return require("sess.api")
end

local state = {
    options = opts.get().sidebar,
    open = false,
    was_opened = false,
    buf = nil,
    installed_keys = {},
    windows = {},
    rendered_tab = nil,
    snapshot = nil,
    row_inputs = nil,
    git_enabled = false,
    rows = {},
    tabline_agents = {},
    tabline_agent_targets = {},
    selected_key = nil,
    view = nil,
    expanded = {},
    completed_by_id = {},
    workloads_by_id = {},
    workload_diagnostics = {},
    row_lines = {},
    line_rows = {},
    timer = nil,
    git_timer = nil,
    stop_attention = nil,
    cancel_task = nil,
    refreshing = false,
    pending_action = nil,
    instance = nil,
    initial_workloads_pending = false,
    refresh_token = nil,
    switch_refresh = nil,
    switch_focus = nil,
    refresh_diagnostics = {},
    rendering = false,
    closing_windows = false,
    preparing_window = false,
    cleanup_in_progress = false,
    operation = nil,
    width = nil,
    rendered_width = nil,
    rendered_buffer = nil,
    rendered_tick = nil,
    rendered_lines = nil,
    rendered_highlights = nil,
    highlight_anchor = nil,
    buffer_heading_visible = true,
}

local namespace = vim.api.nvim_create_namespace("sess-sidebar")
local sidebar_group = vim.api.nvim_create_augroup("sess-sidebar", { clear = false })
local sidebar_buffer_name = "Sess Sidebar"

-- Sidebar rendering must remain usable when Telescope is not installed. Keep
-- these links defaulted so users can override them without losing semantic
-- status distinctions.
local sidebar_highlights = {
    SessSidebarCurrent = "Identifier",
    SessSidebarActive = "Identifier",
    SessSidebarName = "Normal",
    SessSidebarPath = "Comment",
    SessSidebarMark = "Number",
    SessSidebarMetadata = "Comment",
    SessSidebarStale = "DiagnosticHint",
    SessSidebarAgent = "Identifier",
    SessSidebarFocused = "IncSearch",
    SessSidebarWorking = "Identifier",
    SessSidebarIdle = "Comment",
    SessSidebarDone = "DiagnosticOk",
    SessSidebarDoneSeen = "Comment",
    SessSidebarUnknown = "DiagnosticInfo",
    SessSidebarTitle = "Title",
    SessSidebarGitBranch = "Identifier",
    SessSidebarGitAhead = "Special",
    SessSidebarGitStaged = "DiagnosticOk",
    SessSidebarGitUnstaged = "DiagnosticWarn",
    SessSidebarGitUntracked = "DiagnosticInfo",
    SessSidebarCursorLine = "SessSidebarCursorLineDefault",
    SessSidebarStripe = "SessSidebarStripeDefault",
}

local function tint_background(bg, fg, amount)
    local tint = 0
    for _, shift in ipairs({ 16, 8, 0 }) do
        local bg_channel = bit.band(bit.rshift(bg, shift), 0xff)
        local fg_channel = bit.band(bit.rshift(fg, shift), 0xff)
        local channel = math.floor(bg_channel + (fg_channel - bg_channel) * amount + 0.5)
        tint = tint + bit.lshift(channel, shift)
    end
    return tint
end

local function setup_highlights()
    for group, link in pairs(sidebar_highlights) do
        vim.api.nvim_set_hl(0, group, { default = true, link = link })
    end

    local blocked = vim.api.nvim_get_hl(0, { name = "DiagnosticWarn", link = false })
    blocked.bold, blocked.default = true, true
    if blocked.cterm then
        blocked.cterm.bold = true
    end
    vim.api.nvim_set_hl(0, "SessSidebarBlocked", blocked)

    local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
    local dark = vim.o.background == "dark"
    local bg = normal.bg or (dark and 0 or 0xffffff)
    local fg = normal.fg or (dark and 0xffffff or 0)
    vim.api.nvim_set_hl(0, "SessSidebarStripeDefault", { bg = tint_background(bg, fg, 0.12) })

    -- On shaded rows the line highlight supplies the background, so the
    -- cursor line needs a text attribute to stay visible.
    local cursorline = vim.api.nvim_get_hl(0, { name = "CursorLine", link = false })
    cursorline.underline = true
    vim.api.nvim_set_hl(0, "SessSidebarCursorLineDefault", cursorline)
end

setup_highlights()
vim.api.nvim_create_autocmd("ColorScheme", { group = sidebar_group, callback = setup_highlights })

local function valid_buffer(buf)
    return type(buf) == "number" and vim.api.nvim_buf_is_valid(buf)
end

local function valid_window(win)
    return type(win) == "number" and vim.api.nvim_win_is_valid(win)
end

local function attached_window(tab)
    return editor.sidebar_window(tab)
end

local function render_window(new_window)
    local win = attached_window()
    if win or not new_window then
        return win
    end
    -- An open can start in a tab with no room for a view.
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
        win = attached_window(tab)
        if win then
            return win
        end
    end
    return nil
end

local function attached_tab()
    return attached_window() and vim.api.nvim_get_current_tabpage() or nil
end

local function retire_window(tab)
    editor.set_sidebar_window(tab, nil)
    state.windows[tab] = nil
end

local function explicitly_closed(tab, pane)
    return attached_window(tab) ~= pane.win
        and (pane.closed_before_tab or vim.api.nvim_tabpage_is_valid(tab))
end

local function remember_width(view)
    view.width = vim.api.nvim_win_get_width(view.win)
    view.columns = vim.o.columns
end

local function capture_width(propagate)
    local tab = vim.api.nvim_get_current_tabpage()
    local win, view = attached_window(tab), state.windows[tab]
    if not win or not view then
        return
    end
    local width, columns = vim.api.nvim_win_get_width(win), vim.o.columns
    local changed = columns == view.columns and width < columns and width ~= view.width
    remember_width(view)
    -- A smaller UI or closing the last editing window is not a user resize.
    if not changed or not editor.editing_window(tab) then
        return
    end
    state.width = width
    if propagate == false then
        return
    end
    for other, pane in pairs(state.windows) do
        if other ~= tab and attached_window(other) == pane.win and editor.editing_window(other) then
            pcall(vim.api.nvim_win_set_width, pane.win, width)
            if attached_window(other) == pane.win then
                remember_width(pane)
            end
        end
    end
end

local function close_window(win)
    local called, result = pcall(vim.api.nvim_win_close, win, true)
    if not called then
        return false, result
    end
    if result == false then
        return false, "window close returned false"
    end
    return true
end

local function close_owned_windows()
    capture_width()
    local was_cleaning_up = state.cleanup_in_progress
    state.cleanup_in_progress = true
    state.closing_windows = true
    local first_err
    for tab, view in pairs(state.windows) do
        if attached_window(tab) == view.win then
            local closed, err = close_window(view.win)
            if not closed then
                first_err = first_err or err
            end
        end
        if attached_window(tab) ~= view.win then
            retire_window(tab)
        end
    end
    state.closing_windows = false
    state.cleanup_in_progress = was_cleaning_up
    return first_err == nil, first_err
end

local function run_operation(name, callback)
    if state.operation then
        return false, "sidebar " .. tostring(state.operation) .. " operation already in progress"
    end
    state.operation = name
    local called, result, err = xpcall(callback, debug.traceback)
    state.operation = nil
    if not called then
        return false, tostring(result)
    end
    return result, err
end

local function notify_diagnostics(values)
    local prefixed = {}
    for _, diagnostic in ipairs(values or {}) do
        if type(diagnostic) == "string" and diagnostic ~= "" then
            prefixed[#prefixed + 1] = "sidebar: " .. diagnostic
        end
    end
    log.diagnostics(prefixed)
end

local function notify_refresh_diagnostics(values, field, partial)
    field = field or "refresh_diagnostics"
    local previous = state[field]
    -- A refresh that skipped marks cannot clear warnings from the marks store.
    local current, added = partial and vim.tbl_extend("force", {}, previous) or {}, {}
    for _, diagnostic in ipairs(type(values) == "table" and values or {}) do
        if type(diagnostic) == "string" and diagnostic ~= "" then
            if not previous[diagnostic] and not current[diagnostic] then
                added[#added + 1] = diagnostic
            end
            current[diagnostic] = true
        end
    end
    state[field] = current
    notify_diagnostics(added)
end

local function set_transient(buf)
    vim.b[buf].sess_transient_ui = true
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].modifiable = true
end

local function presentation_intact()
    return state.rendered_buffer == state.buf
        and state.rendered_tick ~= nil
        and valid_buffer(state.buf)
        and state.rendered_tick == vim.api.nvim_buf_get_changedtick(state.buf)
        and not vim.bo[state.buf].modifiable
end

local function row_at_line(line)
    if state.rendering or not attached_window() or not presentation_intact() then
        return nil
    end
    local index = state.line_rows[line]
    return index and state.rows[index]
end

local function save_view()
    if state.rendering or not state.open or not attached_window() then
        return
    end
    local ok, view = pcall(vim.api.nvim_win_call, attached_window(), vim.fn.winsaveview)
    if not ok then
        return
    end
    state.view = view
    local row = row_at_line(view.lnum)
    if row then
        state.selected_key = row.key
        return state.line_rows[view.lnum]
    end
end

local function get_buffer()
    if not valid_buffer(state.buf) then
        state.buf = vim.api.nvim_create_buf(false, true)
        state.installed_keys = {}
        vim.api.nvim_buf_set_name(state.buf, sidebar_buffer_name)
        set_transient(state.buf)
        vim.api.nvim_create_autocmd("CursorMoved", {
            group = sidebar_group,
            buffer = state.buf,
            callback = function()
                save_view()
                if not help.close_if_origin_changed() then
                    log.error("failed to close sidebar help after cursor movement")
                end
            end,
        })
    end
    return state.buf
end

local function remove_timer()
    if state.timer then
        state.timer:stop()
        state.timer:close()
        state.timer = nil
    end
end

local function cancel_refresh()
    local cancel = state.cancel_task
    state.cancel_task = nil
    state.refreshing = false
    state.refresh_token = nil
    if cancel then
        cancel()
    end
end

local function cancel_git_refresh()
    local timer = state.git_timer
    state.git_timer = nil
    if timer and not timer:is_closing() then
        timer:close()
    end
end

local function stop_attention()
    local unsubscribe = state.stop_attention
    state.stop_attention = nil
    if unsubscribe then
        unsubscribe()
    end
end

local function stop_polling()
    stop_attention()
    remove_timer()
    cancel_git_refresh()
    cancel_refresh()
end

local function start_polling()
    remove_timer()
    if not state.open then
        return
    end
    local timer = vim.uv and vim.uv.new_timer() or vim.loop.new_timer()
    if not timer then
        return
    end
    state.timer = timer
    timer:start(state.options.refresh_interval, state.options.refresh_interval, function()
        vim.schedule(function()
            if
                state.open
                and state.timer == timer
                and state.switch_refresh ~= state.instance
                and not editor.is_transient_ui_suspended()
            then
                M.refresh(false) -- the periodic agent/Git refresh is not terminal discovery
            end
        end)
    end)
end

local function row_options(width)
    return {
        available_width = width,
        active = true,
        symbols = icons.for_display({ icons = opts.terminal_icons_enabled() }),
        highlights = {
            current = "SessSidebarCurrent",
            active = "SessSidebarActive",
            name = "SessSidebarName",
            cwd = "SessSidebarPath",
            mark = "SessSidebarMark",
            metadata = "SessSidebarMetadata",
            stale = "SessSidebarStale",
            agent = "SessSidebarAgent",
            focused = "SessSidebarFocused",
            working = "SessSidebarWorking",
            idle = "SessSidebarIdle",
            blocked = "SessSidebarBlocked",
            done = "SessSidebarDone",
            done_seen = "SessSidebarDoneSeen",
            loading = "SessSidebarMetadata",
            unknown = "SessSidebarUnknown",
        },
        show_metadata = false,
        show_pinned = true,
        show_previous = true,
        path_on_second_line = true,
    }
end

local function initial_expansion(snapshot)
    local rows = require("sess.ui.rows")
    local result = {}
    local mode = state.options.active_expand
    for _, session in ipairs(snapshot.sessions or {}) do
        local key = rows.session_key(session.id)
        result[key] = mode == "all" or (mode == "current" and snapshot.current_id == session.id)
    end
    return result
end

local function selected_index(list)
    if not state.selected_key then
        return nil
    end
    for index, row in ipairs(list) do
        if row.key == state.selected_key then
            return index
        end
    end
end

local function choose_selection(candidate)
    local index = selected_index(candidate)
    if index then
        return candidate[index].key
    end
    local old_index
    if state.selected_key then
        local old = state.selected_key
        local parent
        for current, row in ipairs(state.rows) do
            if row.key == old then
                old_index, parent = current, row.parent_key
                break
            end
        end
        if parent then
            for _, row in ipairs(candidate) do
                if row.key == parent then
                    return row.key
                end
            end
        end
    end

    -- Keep the selection near the row that disappeared before falling back to
    -- the first actionable row. This avoids jumping to the top on refresh.
    if old_index then
        local nearest, nearest_distance, nearest_index
        for current, row in ipairs(candidate) do
            if row.kind ~= "placeholder" then
                local distance = math.abs(current - old_index)
                if not nearest_distance or distance < nearest_distance then
                    nearest, nearest_distance, nearest_index = row.key, distance, current
                elseif distance == nearest_distance and current < nearest_index then
                    nearest, nearest_index = row.key, current
                end
            end
        end
        if nearest then
            return nearest
        end
    end
    for _, row in ipairs(candidate) do
        if row.kind ~= "placeholder" then
            return row.key
        end
    end
end

local function highlight_spans(parts, background)
    local value = { background = background }
    local byte = 0
    for _, part in ipairs(parts or {}) do
        local size = #(part.text or "")
        if part.highlight and size > 0 then
            value[#value + 1] = { part.highlight, byte, byte + size }
        end
        byte = byte + size
    end
    return value
end

local function lines_for(candidate, show_heading, width)
    width = math.max(1, width)
    local separator = string.rep("─", width)
    local lines, highlights = {}, {}
    if show_heading then
        lines[1] = display.truncate_end("ACTIVE SESSIONS", width)
        highlights[1] = highlight_spans({ { text = lines[1], highlight = "SessSidebarTitle" } })
    end
    lines[#lines + 1] = separator
    local row_lines, line_rows = {}, {}
    for index, row in ipairs(candidate) do
        local line = #lines + 1
        local background = row.kind == "session" and "SessSidebarStripe" or nil
        row_lines[index] = line
        lines[line] = row.display or ""
        highlights[line] = highlight_spans(row.display_parts, background)
        line_rows[line] = index
        if row.detail then
            lines[line + 1] = row.detail
            highlights[line + 1] = highlight_spans(row.detail_parts, background)
            line_rows[line + 1] = index
        end
    end
    lines[#lines + 1] = separator
    return lines, highlights, row_lines, line_rows
end

local function apply_highlights(line_number, value)
    if value.background then
        vim.api.nvim_buf_set_extmark(state.buf, namespace, line_number, 0, {
            line_hl_group = value.background,
        })
    end
    for _, span in ipairs(value) do
        vim.api.nvim_buf_add_highlight(state.buf, namespace, span[1], line_number, span[2], span[3])
    end
end

local function highlight_all(highlights, line_count)
    vim.api.nvim_buf_clear_namespace(state.buf, namespace, 0, -1)
    for index, value in pairs(highlights) do
        apply_highlights(index - 1, value)
    end
    -- Keep an anchor on the bottom separator, outside incremental row edits.
    -- A cleared namespace does not change the buffer's text changedtick.
    state.highlight_anchor =
        vim.api.nvim_buf_set_extmark(state.buf, namespace, line_count - 1, 0, {})
end

local function highlights_intact()
    return state.highlight_anchor
        and #vim.api.nvim_buf_get_extmark_by_id(
                state.buf,
                namespace,
                state.highlight_anchor,
                {}
            )
            > 0
end

local function saved_highlights()
    local ok, marks = pcall(vim.api.nvim_buf_get_extmarks, state.buf, namespace, 0, -1, {
        details = true,
    })
    if not ok then
        return false, marks
    end
    return true, marks
end

local function restore_highlights(marks)
    for _, mark in ipairs(marks or {}) do
        local details = mark[4] or {}
        local highlight = details.hl_group
        if highlight then
            local end_col = details.end_col or mark[3]
            vim.api.nvim_buf_add_highlight(
                state.buf,
                namespace,
                highlight,
                mark[2],
                mark[3],
                end_col
            )
        end
        if details.line_hl_group then
            vim.api.nvim_buf_set_extmark(state.buf, namespace, mark[2], mark[3], {
                line_hl_group = details.line_hl_group,
            })
        end
    end
end

local function restore_view(view, win)
    win = win or attached_window()
    if view and win then
        pcall(vim.api.nvim_win_call, win, function()
            vim.fn.winrestview(view)
        end)
    end
end

local function update_buffer(lines, highlights, replace, repair_highlights)
    local function rows_match(new_index, old_index)
        return lines[new_index] == state.rendered_lines[old_index]
            and vim.deep_equal(highlights[new_index], state.rendered_highlights[old_index])
    end
    local changed = {}
    local first, old_last, new_last
    if not replace and #lines ~= #state.rendered_lines then
        -- Focusing a terminal split can move a workload between the tab row
        -- and its own row. Preserve the surrounding text and highlights.
        first, old_last, new_last = 1, #state.rendered_lines, #lines
        while old_last > 0 and new_last > 0 and rows_match(new_last, old_last) do
            old_last, new_last = old_last - 1, new_last - 1
        end
        while first <= math.min(old_last, new_last) and rows_match(first, first) do
            first = first + 1
        end
    elseif not replace then
        for index in ipairs(lines) do
            if not rows_match(index, index) then
                changed[#changed + 1] = index
            end
        end
        if #changed == 0 then
            if repair_highlights then
                local ok, err = pcall(highlight_all, highlights, #lines)
                return ok, not ok and tostring(err) or nil
            end
            return true
        end
    end

    local old_lines = vim.api.nvim_buf_get_lines(state.buf, 0, -1, false)
    local highlights_ok, old_highlights = saved_highlights()
    if not highlights_ok then
        return false, tostring(old_highlights)
    end
    state.rendering = true
    local ok, err = pcall(function()
        vim.bo[state.buf].modifiable = true
        if replace then
            vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
            highlight_all(highlights, #lines)
        elseif first then
            if not repair_highlights and first <= old_last then
                vim.api.nvim_buf_clear_namespace(state.buf, namespace, first - 1, old_last)
            end
            vim.api.nvim_buf_set_lines(
                state.buf,
                first - 1,
                old_last,
                false,
                vim.list_slice(lines, first, new_last)
            )
            if repair_highlights then
                highlight_all(highlights, #lines)
            else
                for index = first, new_last do
                    if highlights[index] then
                        apply_highlights(index - 1, highlights[index])
                    end
                end
            end
        else
            for _, index in ipairs(changed) do
                if not repair_highlights then
                    vim.api.nvim_buf_clear_namespace(state.buf, namespace, index - 1, index)
                end
                if lines[index] ~= old_lines[index] then
                    vim.api.nvim_buf_set_lines(state.buf, index - 1, index, false, { lines[index] })
                end
                if not repair_highlights and highlights[index] then
                    apply_highlights(index - 1, highlights[index])
                end
            end
            if repair_highlights then
                highlight_all(highlights, #lines)
            end
        end
    end)
    if not ok then
        -- Do not use the old row map until a successful render, even if the
        -- rollback appears to have restored the prior presentation.
        state.rendered_tick = nil
        pcall(function()
            vim.bo[state.buf].modifiable = true
            vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, old_lines)
            vim.api.nvim_buf_clear_namespace(state.buf, namespace, 0, -1)
            restore_highlights(old_highlights)
        end)
        restore_view(state.view)
    end
    local locked, lock_err = pcall(function()
        vim.bo[state.buf].modifiable = false
    end)
    if not locked then
        state.rendered_tick = nil
    end
    if not ok or not locked then
        return false, tostring(not ok and err or lock_err)
    end
    return true
end

local function render(candidate, selected, force_selection, scroll_row, new_window)
    local win = render_window(new_window)
    if not valid_buffer(state.buf) or not win then
        return false, "sidebar window is unavailable"
    end
    local show_heading = not tabline.heading_visible()
    local width = vim.api.nvim_win_get_width(win)
    local same_layout = show_heading == state.buffer_heading_visible
        and width == state.rendered_width
    local intact = presentation_intact()
    local repair_highlights = intact and not highlights_intact()
    if
        not new_window
        and intact
        and same_layout
        and candidate == state.rows
        and (not force_selection or scroll_row)
    then
        if repair_highlights then
            local ok, err = pcall(highlight_all, state.rendered_highlights, #state.rendered_lines)
            if not ok then
                return false, tostring(err)
            end
        end
        if scroll_row then
            state.rendering = true
            pcall(vim.api.nvim_win_set_cursor, win, { state.row_lines[scroll_row], 0 })
            state.rendering = false
        end
        return true
    end
    local lines, highlights, row_lines, line_rows = lines_for(candidate, show_heading, width)
    local old_line_count = vim.api.nvim_buf_line_count(state.buf)
    local replace = not intact or not same_layout
    local ok, err = update_buffer(lines, highlights, replace, repair_highlights)
    if not ok then
        state.rendering = false
        return false, err
    end
    state.rendering = true
    if scroll_row then
        pcall(vim.api.nvim_win_set_cursor, win, { row_lines[scroll_row], 0 })
    else
        local cursor = 1
        if selected then
            for index, row in ipairs(candidate) do
                if row.key == selected then
                    cursor = row_lines[index]
                    break
                end
            end
        end
        local view = vim.deepcopy(state.view or { lnum = 1, topline = 1 })
        local old_heading_lines = state.buffer_heading_visible and 1 or 0
        local heading_lines = show_heading and 1 or 0
        local target = view.lnum + heading_lines - old_heading_lines
        local old_row = state.line_rows[view.lnum]
        local on_row = old_row ~= nil
        if force_selection or on_row or not state.view then
            target = cursor
            if
                on_row
                and state.line_rows[view.lnum - 1] == old_row
                and not force_selection
                and selected == state.selected_key
            then
                target = cursor + 1
            end
        elseif view.lnum == old_line_count then
            -- The bottom separator follows the list, even when it is empty.
            target = #lines
        end
        view.topline = math.min(view.topline, #lines)
        if target >= view.topline and target < view.topline + vim.api.nvim_win_get_height(win) then
            view.lnum = target
            if force_selection or (on_row and selected ~= state.selected_key) then
                view.col, view.coladd, view.curswant = 0, 0, 0
            end
        end
        view.lnum = math.min(view.lnum, #lines)
        restore_view(view, win)
    end
    state.row_lines, state.line_rows = row_lines, line_rows
    state.rendered_width = width
    state.rendered_buffer = state.buf
    state.rendered_tick = vim.api.nvim_buf_get_changedtick(state.buf)
    state.rendered_lines, state.rendered_highlights = lines, highlights
    state.buffer_heading_visible = show_heading
    state.rendering = false
    return true
end

local function visible_ages()
    local win = attached_window()
    if not state.open or not win or not presentation_intact() then
        return
    end
    local first, last
    for line = vim.fn.line("w0", win), vim.fn.line("w$", win) do
        local index = state.line_rows[line]
        if index and state.rows[index].attention_age_index then
            first, last = first or index, index
        end
    end
    return first, last
end

local function retime_visible(now, first, last)
    -- Only touch cached, visible row labels without rebuilding the active view.
    local rows, has_labels =
        require("sess.ui.rows").retime_active(state.rows, now, state.rendered_width, first, last)
    if rows then
        save_view()
        local ok = render(rows, state.selected_key)
        if not ok then
            return nil
        end
        state.rows = rows
        save_view()
    end
    return has_labels
end

local function tick_attention(now)
    if state.rendering or editor.is_transient_ui_suspended() then
        return
    end
    local first, last = visible_ages()
    if not first or retime_visible(now, first, last) == false then
        stop_attention()
    end
end

local function sync_attention(reveal)
    if state.rendering or editor.is_transient_ui_suspended() then
        return
    end
    local first, last = visible_ages()
    if not first or (reveal and retime_visible(attention_clock.now(), first, last) == false) then
        stop_attention()
    elseif not state.stop_attention then
        -- An unavailable timer shouldn't break an otherwise valid render.
        local ok, unsubscribe = pcall(attention_clock.subscribe, tick_attention)
        if ok then
            state.stop_attention = unsubscribe
        end
    end
end

local function terminal_directory(buf, owner)
    if require("sess.terminal.views").is_managed(buf) then
        return require("sess.terminal.views").tab_directory(buf, owner)
    end
    return require("sess.terminal.direct_directory").get(buf)
end

local function session_tabs(session, current)
    local terminal_views = require("sess.terminal.views")
    local tabs = {}
    local root = session.metadata and session.metadata.cwd
    local function add_tab(tab, buf)
        local live_buf = terminal_views.live_buffer(buf)
        tab.filename, tab.filename_directory, tab.filename_directory_label =
            tab_name.for_buffer(buf, root)
        tab.bufnr = live_buf
        tab.terminal_directory = live_buf and terminal_directory(live_buf, session.id)
        if valid_buffer(live_buf) and vim.bo[live_buf].buftype == "terminal" then
            local job = vim.b[live_buf].terminal_job_id
            local pane = terminal_views.agent_workload(live_buf, job)
            if pane ~= false then
                tab.workload_key = require("sess.ui.rows").workload_key(pane, live_buf, job)
            end
        end
        tabs[tab.number] = tab
    end
    if current then
        local selected = vim.api.nvim_get_current_tabpage()
        for number, handle in ipairs(vim.api.nvim_list_tabpages()) do
            local win = editor.editing_window(handle)
            local buf = win and vim.api.nvim_win_get_buf(win)
            add_tab({
                handle = handle,
                number = number,
                name = tab_name.get(handle),
                winid = win,
                selected = handle == selected,
            }, buf)
        end
    else
        for number, tab in ipairs(runtime.get_view_tab_summaries(session.id)) do
            add_tab({
                number = number,
                view_tab_id = tab.id,
                name = tab.name,
                winid = tab.winid,
            }, tab.bufnr)
        end
    end
    return tabs
end

local function git_parts(status)
    local parts = {
        { text = "  ", omit_priority = 4 },
        {
            text = vim.fn.strtrans(status.branch),
            highlight = "SessSidebarGitBranch",
            truncate = "middle",
            min_width = 1,
            shrink_priority = 1,
            expendable = true,
        },
    }
    local counts = {
        { count = status.ahead, prefix = "↑", highlight = "SessSidebarGitAhead" },
        { count = status.staged, prefix = "+", highlight = "SessSidebarGitStaged" },
        { count = status.unstaged, prefix = "~", highlight = "SessSidebarGitUnstaged" },
        { count = status.untracked, prefix = "?", highlight = "SessSidebarGitUntracked" },
    }
    for index, value in ipairs(counts) do
        if value.count and (index == 1 or value.count > 0) then
            parts[#parts + 1] = {
                text = " " .. value.prefix .. value.count,
                highlight = value.highlight,
                omit_priority = index - 1,
            }
        end
    end
    return parts
end

local function build(snapshot, new_window)
    local rows = require("sess.ui.rows")
    if type(snapshot) ~= "table" then
        return nil, "active snapshot is malformed"
    end
    local win = render_window(new_window)
    if not win then
        return nil, "sidebar window is unavailable"
    end
    local width = vim.api.nvim_win_get_width(win)
    local options = row_options(width)
    if state.git_enabled then
        options.details_by_id = {}
        for _, session in ipairs(snapshot.sessions or {}) do
            local status = git.saved(session)
            if status then
                options.details_by_id[session.id] = git_parts(status)
            end
        end
    end
    -- Apply defaults to newly observed sessions, preserving explicit false values.
    options.expanded = vim.tbl_extend("keep", state.expanded, initial_expansion(snapshot))
    if state.options.mode == "tabs" then
        options.tabs_by_id = {}
        for _, session in ipairs(snapshot.sessions or {}) do
            if options.expanded[rows.session_key(session.id)] then
                options.tabs_by_id[session.id] =
                    session_tabs(session, session.id == snapshot.current_id)
            end
        end
    end
    local previous = api().state.prev()
    local inputs = {
        options = options,
        workloads_by_id = state.workloads_by_id,
        previous_id = previous and previous.id ~= snapshot.current_id and previous.id or nil,
        -- Row fitting and :~ path shortening also depend on editor settings.
        ambiwidth = vim.o.ambiwidth,
        display = vim.o.display,
        emoji = vim.o.emoji,
        tabstop = vim.bo.tabstop,
        vartabstop = vim.bo.vartabstop,
        cell_widths = vim.fn.getcellwidths(),
        home = vim.env.HOME,
    }
    -- The active snapshot signature does not cover live tab or Git changes.
    if vim.deep_equal(state.snapshot, snapshot) and vim.deep_equal(state.row_inputs, inputs) then
        local retimed = new_window and rows.retime_active(state.rows, attention_clock.now(), width)
        return retimed or state.rows, nil, state.row_inputs
    end
    local view = vim.tbl_extend("force", snapshot, {
        previous_id = inputs.previous_id,
        workloads_by_id = inputs.workloads_by_id,
    })
    local display_opts = vim.tbl_extend("force", options, { attention_now = attention_clock.now() })
    local ok, candidate, metadata = pcall(rows.build_active, view, display_opts)
    if not ok then
        return nil, tostring(candidate)
    end
    if type(candidate) ~= "table" or type(metadata) ~= "table" then
        return nil, "active rows are malformed"
    end
    return vim.deepcopy(candidate), nil, inputs
end

local function terminal_identity(buf)
    if vim.bo[buf].buftype ~= "terminal" then
        return false
    end
    local job = vim.b[buf].terminal_job_id
    return {
        job = job,
        name = vim.api.nvim_buf_get_name(buf),
        workload = require("sess.terminal.views").agent_workload_identity(buf, job),
    }
end

local function capture_current_agent_targets()
    local terminal_views = require("sess.terminal.views")
    local targets = {}
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
        local win = editor.editing_window(tab)
        local buf = win and terminal_views.live_buffer(vim.api.nvim_win_get_buf(win))
        if valid_buffer(buf) and targets[buf] == nil then
            targets[buf] = terminal_identity(buf)
        end
    end
    return targets
end

local function tabline_agent_targets(snapshot, captured_targets)
    local targets = {}
    for _, agent in ipairs((snapshot.agents_by_id or {})[snapshot.current_id] or {}) do
        if type(agent) == "table" and agent.id and not agent.probe_failed then
            local buf = type(agent.target) == "table" and agent.target.bufnr
            if valid_buffer(buf) then
                local terminal = captured_targets[buf]
                if terminal ~= nil and vim.deep_equal(terminal, terminal_identity(buf)) then
                    targets[agent.id] = { buf = buf, terminal = terminal }
                end
            end
        end
    end
    return targets
end

local function commit(snapshot, new_window, session_loaded, alive, captured_targets)
    local candidate, build_err, inputs = build(snapshot, new_window)
    if not candidate then
        return false, build_err
    end
    if alive and not alive() then
        return nil
    end
    if not new_window then
        save_view()
    end
    local selected = candidate == state.rows and state.selected_key or choose_selection(candidate)
    local mode = state.options.cursor_follow
    local follow = mode ~= "none"
        and snapshot.current_id ~= nil
        and (
            session_loaded
            or not state.snapshot
            or state.snapshot.current_id ~= snapshot.current_id
            or (mode == "tab" and state.rendered_tab ~= attached_tab())
        )
    if follow then
        selected = require("sess.ui.rows").session_key(snapshot.current_id)
    end
    if follow and mode == "tab" then
        for _, row in ipairs(candidate) do
            if row.kind == "tab" and row.session_id == snapshot.current_id and row.selected then
                selected = row.key
                break
            end
        end
    end
    local ok, err = render(candidate, selected, follow, nil, new_window)
    if not ok then
        return false, err
    end
    local previous = state.snapshot
    local targets = state.tabline_agent_targets
    if captured_targets then
        targets = tabline_agent_targets(snapshot, captured_targets)
    elseif
        not previous
        or previous.current_id ~= snapshot.current_id
        or previous.agents_by_id ~= snapshot.agents_by_id
    then
        -- An initial/cached snapshot carries no live terminal identity.
        targets = {}
    end
    -- Redrawing old rows must not attach old observations to a renamed or replaced job.
    if candidate ~= state.rows or targets ~= state.tabline_agent_targets then
        local agents = {}
        for _, row in ipairs(candidate) do
            local target = targets[row.agent_id]
            if
                row.handle
                and row.session_id == snapshot.current_id
                and type(row.agent_name) == "string"
                and target
                and target.buf == row.bufnr
            then
                agents[row.handle] = {
                    win = row.winid,
                    buf = row.bufnr,
                    terminal = target.terminal,
                    name = row.agent_name,
                    status = row.agent_status,
                    seen = row.agent.seen,
                }
            end
        end
        state.tabline_agent_targets = targets
        if not vim.deep_equal(state.tabline_agents, agents) then
            state.tabline_agents = agents
            tabline.redraw_labels()
        end
    end
    if candidate ~= state.rows then
        state.snapshot, state.rows, state.row_inputs = vim.deepcopy(snapshot), candidate, inputs
    end
    state.rendered_tab = attached_tab()
    state.selected_key = selected
    save_view()
    sync_attention()
    return true
end

local function report_error(err)
    notify_diagnostics({ tostring(err) })
end

local function redraw_view(snapshot, session_loaded)
    if editor.is_transient_ui_suspended() then
        return
    end
    snapshot = snapshot or state.snapshot
    local committed, render_err = commit(snapshot, false, session_loaded)
    if not committed then
        report_error(render_err)
    end
    return committed
end

local function redraw_git_status()
    if
        M.is_open()
        and state.snapshot
        and state.snapshot.current_id == runtime.get_current_session_id()
        and state.switch_refresh ~= state.instance
        and not state.rendering
        and not editor.is_transient_ui_suspended()
    then
        redraw_view()
    end
end

local function on_git_session_enter(event)
    if not state.options.enabled or not state.git_enabled or editor.is_transient_ui_suspended() then
        return
    end
    local session = runtime.get_current_session()
    local entered = type(event.data) == "table" and event.data.session
    if session and type(entered) == "table" and session.id == entered.id then
        cancel_git_refresh()
        git.refresh(session, redraw_git_status)
    end
end

local function queue_git_refresh(event)
    if
        not state.options.enabled
        or not state.git_enabled
        or not M.is_open()
        or editor.is_transient_ui_suspended()
    then
        return
    end
    local session = runtime.get_current_session()
    if not session then
        return
    end
    local cwd = session.metadata.cwd
    if event and event.event == "BufWritePost" then
        if not valid_buffer(event.buf) then
            return
        end
        local file = path.canonical_absolute(vim.api.nvim_buf_get_name(event.buf))
        if not file then
            return
        end
        local root = vim.fs.root(path.canonical_absolute(cwd) or cwd, ".git")
        if not root or vim.fs.root(vim.fs.dirname(file), ".git") ~= root then
            return
        end
    end

    local instance = state.instance
    local function is_current()
        local current = runtime.get_current_session()
        return state.instance == instance
            and vim.v.exiting == vim.NIL
            and state.options.enabled
            and state.git_enabled
            and M.is_open()
            and not editor.is_transient_ui_suspended()
            and current ~= nil
            and current.id == session.id
            and current.metadata.cwd == cwd
    end

    cancel_git_refresh()
    local timer
    timer = vim.defer_fn(function()
        if state.git_timer == timer then
            state.git_timer = nil
            git.refresh(session, redraw_git_status, is_current)
        end
    end, 250)
    state.git_timer = timer
end

-- Used only to replace cached rows, never as proof for an action.
local function workload_slot(entry)
    if entry.kind == "persistent" then
        return "pane:" .. entry.terminal.id
    end
    return "buffer:" .. entry.buf
end

-- Use one discovery pass outside layout. Scoped toggles still query only their owner.
local function collect_workloads(sessions)
    local next_workloads, diagnostics, seen = {}, {}, {}
    if #sessions == 0 then
        return next_workloads, diagnostics
    end
    local completed
    for _, session in ipairs(sessions) do
        local requested = state.completed_by_id[session.id]
        completed = completed or requested
        next_workloads[session.id] = { live = {}, completed = requested and {} or nil }
        seen[session.id] = {}
    end
    local scope = #sessions == 1 and sessions[1] or nil
    local query = (scope or completed) and { session = scope, completed = completed } or nil
    local called, ok, err, entries, warnings = pcall(api().terminal.list, query)
    if not called or not ok then
        diagnostics[#diagnostics + 1] = "terminal discovery: " .. tostring(called and err or ok)
    end
    vim.list_extend(diagnostics, warnings or {})

    for _, entry in ipairs(ok == true and entries or {}) do
        local owner = entry.session.id
        local result = next_workloads[owner]
        if result then
            -- Even an unshown result supersedes a cached running row for the same workload.
            seen[owner][workload_slot(entry)] = true
            local group = entry.terminal.running == true and result.live
                or (
                    entry.kind == "persistent"
                    and entry.terminal.running == false
                    and result.completed
                )
            if group then
                group[#group + 1] = vim.deepcopy(entry)
            end
        end
    end
    if #diagnostics > 0 then
        for owner, result in pairs(next_workloads) do
            result.partial = true
            local previous = state.workloads_by_id[owner]
            for _, entry in ipairs(previous and previous.live or {}) do
                if not seen[owner][workload_slot(entry)] then
                    -- Lack of discovery is not evidence that the cached workload ended.
                    result.live[#result.live + 1] = entry
                end
            end
        end
    end
    return next_workloads, diagnostics
end

local request_refresh
local pending_terminal_refresh
local function queue_terminal_refresh(workloads, marks)
    if not state.open or vim.v.exiting ~= vim.NIL then
        return
    end
    local instance = state.instance
    if pending_terminal_refresh and pending_terminal_refresh.instance == instance then
        pending_terminal_refresh.workloads = pending_terminal_refresh.workloads or workloads
        pending_terminal_refresh.marks = pending_terminal_refresh.marks or marks
        return
    end
    local queued = { instance = instance, workloads = workloads, marks = marks }
    pending_terminal_refresh = queued
    vim.schedule(function()
        if pending_terminal_refresh == queued then
            pending_terminal_refresh = nil
        end
        if
            state.instance ~= instance
            or not M.is_open()
            or editor.is_transient_ui_suspended()
            or state.switch_refresh == instance
        then
            return
        end
        local pending = state.pending_action or state.refresh_token
        if pending then
            -- Let the current snapshot or action finish before reading again.
            pending.refresh_terminals = true
            pending.refresh_workloads = pending.refresh_workloads or queued.workloads
            pending.refresh_marks = pending.refresh_marks or queued.marks
        else
            request_refresh({ workloads = queued.workloads, marks = queued.marks == true })
        end
    end)
end

request_refresh = function(options)
    if not M.is_open() or state.refreshing or editor.is_transient_ui_suspended() then
        return false
    end
    local initial_workloads = state.initial_workloads_pending
    if initial_workloads then
        -- The first refresh may have been blocked by a tab without a pane.
        options = vim.tbl_extend("force", options or {}, { workloads = true, marks = true })
    end
    state.refreshing = true
    local token, instance = {}, state.instance
    state.refresh_token = token
    local function alive()
        return M.is_open()
            and state.instance == instance
            and state.refresh_token == token
            and not editor.is_transient_ui_suspended()
    end
    local function finish()
        state.refreshing = false
        state.refresh_token = nil
        state.cancel_task = nil
        if token.refresh_terminals then
            queue_terminal_refresh(token.refresh_workloads, token.refresh_marks)
        end
    end
    local function done(snapshot, captured_targets)
        if not alive() then
            return
        end
        local called, committed, err = pcall(function()
            local previous = state.workloads_by_id
            local diagnostics
            if options and options.workloads then
                local next_workloads
                next_workloads, diagnostics = collect_workloads(snapshot.sessions or {})
                if not alive() then
                    return nil
                end
                state.workloads_by_id = next_workloads
            end
            local rendered, render_err =
                commit(snapshot, false, false, alive, captured_targets or {})
            if alive() then
                if rendered then
                    if initial_workloads then
                        state.initial_workloads_pending = false
                    end
                    notify_refresh_diagnostics(
                        snapshot.diagnostics,
                        nil,
                        options and options.marks == false
                    )
                    if diagnostics then
                        notify_refresh_diagnostics(diagnostics, "workload_diagnostics")
                    end
                else
                    state.workloads_by_id = previous
                end
            end
            return rendered, render_err
        end)
        if alive() then
            finish()
        end
        if not called then
            report_error(committed)
        elseif committed == false then
            report_error(err)
        end
    end
    local async_options = vim.tbl_extend("force", {
        previous_snapshot = state.snapshot,
        capture_current_agent_targets = capture_current_agent_targets,
        on_error = function(err)
            if not alive() then
                return
            end
            finish()
            report_error(err)
        end,
    }, options or {})
    async_options.workloads = nil
    local ok, cancel_or_err = pcall(api().active.snapshot_async, done, async_options)
    if not ok then
        if alive() then
            finish()
        end
        report_error(cancel_or_err)
        return false
    end
    if alive() then
        state.cancel_task = type(cancel_or_err) == "function" and cancel_or_err or nil
    end
    return true
end

local function refresh_initial_workloads()
    if
        state.initial_workloads_pending
        and not state.cleanup_in_progress
        and not state.pending_action
        and state.switch_refresh ~= state.instance
    then
        request_refresh()
    end
end

local function preferred_split_width()
    -- Leave room for an editing window and the separator. Neovim applies the
    -- remaining layout constraints when it creates the edge split.
    local available = math.max(1, vim.o.columns - 1 - math.max(1, vim.o.winminwidth))
    return math.min(state.width or state.options.width, available)
end

local function create_window(tab, root, width)
    local win, buf
    local function owns_split()
        return valid_window(win)
            and vim.api.nvim_win_get_tabpage(win) == tab
            and vim.api.nvim_win_get_buf(win) == buf
            and vim.api.nvim_win_get_config(win).relative == ""
    end
    local ok, create_err = pcall(function()
        buf = get_buffer()
        win = vim.api.nvim_win_call(root, function()
            return vim.api.nvim_open_win(buf, false, {
                win = -1,
                split = state.options.position,
                width = width or preferred_split_width(),
                noautocmd = true,
            })
        end)
        if not owns_split() then
            error("sidebar split changed during creation")
        end
        vim.wo[win].number = false
        vim.wo[win].relativenumber = false
        vim.wo[win].signcolumn = "no"
        vim.wo[win].foldcolumn = "0"
        vim.wo[win].wrap = false
        vim.api.nvim_set_option_value("scrolloff", 0, { win = win, scope = "local" })
        vim.wo[win].cursorline = true
        vim.api.nvim_win_call(win, function()
            vim.opt_local.winhighlight:append({ CursorLine = "SessSidebarCursorLine" })
        end)
        vim.wo[win].winfixwidth = true
        vim.wo[win].statusline = ""
    end)
    local owned = owns_split()
    if not ok or not owned then
        if owned then
            close_window(win)
        end
        return nil, not ok and tostring(create_err) or "sidebar split changed during creation"
    end
    local pane = { win = win }
    state.windows[tab] = pane
    editor.set_sidebar_window(tab, win, buf)
    remember_width(pane)
    restore_view(state.view, win)
    return win
end

local function finish_close()
    state.open = false
    state.instance, state.pending_action = nil, nil
    state.initial_workloads_pending = false
    stop_polling()
    tabline.redraw_labels()
end

local function prepare_tab(tab, width)
    if not state.open then
        return true
    end
    local win = attached_window(tab)
    if width == false then
        if not win then
            return true
        end
        -- The incoming editing layout fits only without a sidebar in this tab.
        local was_closing = state.closing_windows
        state.closing_windows = true
        local closed, err = close_window(win)
        state.closing_windows = was_closing
        if attached_window(tab) ~= win then
            retire_window(tab)
        end
        return closed, err
    end
    if win then
        if width then
            vim.api.nvim_win_set_width(win, width)
            if attached_window(tab) ~= win then
                return false, "sidebar split changed during resize"
            end
            remember_width(state.windows[tab])
        end
        return true
    end
    if state.cleanup_in_progress or state.preparing_window or state.windows[tab] then
        return false, "sidebar view is changing"
    end
    local root = editor.editing_window(tab)
    if not root then
        return true
    end
    state.preparing_window = true
    local win, err = create_window(tab, root, width)
    state.preparing_window = false
    if not win and not width and err:find("E36:", 1, true) then
        -- An existing layout can be too crowded for even the smallest pane.
        -- Leave that tab intact without preventing other tabs from opening.
        return true
    end
    return win ~= nil, err
end

-- Explicit layout builders can prepare a tab while ordinary UI events are paused.
editor.set_sidebar_layout({
    prepare = prepare_tab,
    preferred_width = function()
        if not state.open then
            return nil
        end
        local tab = vim.api.nvim_get_current_tabpage()
        local win, pane = attached_window(tab), state.windows[tab]
        if win and pane and pane.columns == vim.o.columns then
            local width = vim.api.nvim_win_get_width(win)
            if width ~= pane.width and width < vim.o.columns then
                -- Preflight may run before WinResized has observed a manual resize.
                return width
            end
        end
        return state.width or state.options.width
    end,
})

local function prepare_current()
    if editor.is_transient_ui_suspended() then
        return true
    end
    return prepare_tab(vim.api.nvim_get_current_tabpage())
end

local function prepare_tabs()
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
        if vim.api.nvim_tabpage_is_valid(tab) then
            local prepared, err = prepare_tab(tab)
            if not prepared then
                return false, err
            end
        end
    end
    return true
end

-- A remembered selection is only for refresh/navigation, never an action target.
local function selected_row()
    local win = attached_window()
    if not state.open or not win then
        return nil
    end
    local row = row_at_line(vim.api.nvim_win_get_cursor(win)[1])
    if row and row.session_id then
        return row
    end
end

local function queue_switch_refresh(loaded)
    local instance = state.instance
    if not state.open then
        return
    end
    if loaded then
        -- Coalesced loads can return to the last rendered session and tab.
        state.switch_focus = instance
    end
    if state.switch_refresh == instance then
        return
    end
    state.switch_refresh = instance
    local function refresh()
        if state.instance ~= instance or not state.open or vim.v.exiting ~= vim.NIL then
            return
        end
        if state.pending_action then
            state.pending_action.refresh_after_action = refresh
            return
        end
        -- Editor teardown can drain scheduled callbacks before load commits.
        if operation_scope.is_busy() or editor.is_transient_ui_suspended() then
            vim.defer_fn(refresh, 10)
            return
        end
        state.switch_refresh = nil
        local session_loaded = state.switch_focus == instance
        state.switch_focus = nil
        local prepared, err = prepare_tabs()
        if not prepared then
            report_error(err)
        end
        cancel_refresh()
        if not attached_window() then
            return
        end
        local ok, snapshot = pcall(api().active.initial_snapshot)
        if ok then
            redraw_view(snapshot, session_loaded)
        else
            report_error(snapshot)
        end
        capture_width()
        request_refresh({ marks = true, workloads = true })
        sync_attention(true)
    end
    vim.schedule(refresh)
end

local function busy(switch)
    return not state.open or state.pending_action ~= nil or (state.refreshing and not switch)
end

local function live_session(id)
    for _, session in ipairs(api().state.active()) do
        if session.id == id then
            return session
        end
    end
    return nil, "selected session is no longer active"
end

-- The token spans prompts as well as lifecycle calls. Closing/reopening or a
-- duplicate callback can never complete an action belonging to an old view.
local function run_action(start, switch)
    if busy(switch) or (switch and state.rendering) then
        return false
    end
    local token, instance = {}, state.instance
    state.pending_action = token
    local completed = false
    local function alive()
        return state.open and state.instance == instance and state.pending_action == token
    end
    local function release(refresh)
        if state.pending_action == token then
            state.pending_action = nil
            if token.refresh_after_action then
                vim.schedule(token.refresh_after_action)
            end
            if refresh and token.refresh_terminals then
                queue_terminal_refresh(token.refresh_workloads, token.refresh_marks)
            end
        end
    end
    local function finish(callback)
        if completed or not alive() then
            return false
        end
        completed = true
        local was_refreshing = state.refreshing
        local called, ok, err, _, diagnostics = pcall(function()
            if switch then
                cancel_refresh()
            end
            if callback then
                return callback()
            end
        end)
        release(not switch and (not called or not ok))
        if
            switch
            and state.instance == instance
            and (was_refreshing or token.refresh_terminals or (called and ok))
        then
            queue_switch_refresh()
        end
        if not called then
            log.error("sidebar: " .. tostring(ok))
            return false
        end
        notify_diagnostics(diagnostics)
        if ok == false then
            if err == "unload cancelled" or err == "delete cancelled" then
                log.info(err)
            else
                log.error("sidebar: " .. tostring(err))
            end
            return false
        end
        if ok and not switch and state.open and state.instance == instance then
            M.refresh()
        end
        return ok ~= false
    end
    local called, err = pcall(start, finish, alive)
    if not called then
        release(true)
        log.error("sidebar: " .. tostring(err))
        return false
    end
    return true
end

local function session_action(callback, switch, row)
    row = row or selected_row()
    if not row then
        return false
    end
    return run_action(function(finish, alive)
        finish(function()
            local session, err = live_session(row.session_id)
            if not session then
                return false, err
            end
            return callback(session, row, alive)
        end)
    end, switch)
end

local function live_tab(row)
    local current = api().state.current()
    if
        row.handle
        and current
        and current.id == row.session_id
        and vim.api.nvim_tabpage_is_valid(row.handle)
    then
        return row.handle
    end
end

local function open_tab(tab)
    local win = tab and editor.editing_window(tab)
    if not win then
        return false, "selected tab is no longer available"
    end
    return pcall(vim.api.nvim_set_current_win, win)
end

local function attention_entry(row, session)
    if row and row.agent and session then
        return { session = session, agent = row.agent, identity = row.agent_live_identity }
    end
end

local function registered_nonterminal(row)
    local agent = row and row.agent
    local buf = agent and type(agent.target) == "table" and agent.target.bufnr
    -- Agent snapshots only include non-terminal targets when explicitly registered.
    return agent
        and agent.verified ~= false
        and not row.agent_live_identity
        and not row.agent_terminal_target
        and valid_buffer(buf)
        and buf > 0
        and vim.bo[buf].buftype ~= "terminal"
end

local function terminal_action(action, row)
    row = row or selected_row()
    if busy() or not row or not row.terminal_entry then
        return false
    end
    -- Keep the proof selected by the user, including through confirmation.
    local entry = vim.deepcopy(row.terminal_entry)
    local switch = action == "open" or action == "history" or action == "browse"
    return run_action(function(finish)
        finish(function()
            local ok, err, details, diagnostics = terminal_ui.execute(entry, action)
            if not ok and type(err) == "string" and err:find("refresh and reselect", 1, true) then
                queue_terminal_refresh(true)
            end
            if ok and action == "inspect" then
                if entry.kind == "builtin" then
                    -- Read the cached OSC 7 hint only after validating the selected job.
                    local directory = require("sess.terminal.inventory").builtin_directory(entry)
                    if directory then
                        details = terminal_ui.details(entry, { directory = directory })
                    end
                end
                if not help.inspect_terminal(details) then
                    return false, "failed to open terminal details", nil, diagnostics
                end
                return nil, nil, nil, diagnostics -- a read-only popup needs no inventory refresh
            end
            return ok, err, details, diagnostics
        end)
    end, switch)
end

local function accept()
    local row = selected_row()
    if row and row.kind == "terminal" then
        return terminal_action(row.terminal_entry.terminal.running and "open" or "history", row)
    elseif row and row.kind == "terminal_section" then
        return false
    end
    return session_action(function(session, row)
        if row.kind == "tab" then
            if row.handle then
                return open_tab(live_tab(row))
            end
            return api().session._load_tab(session.id, row.view_tab_id)
        end
        if row.kind == "agent" and not registered_nonterminal(row) then
            return attention.focus(attention_entry(row, session))
        end
        local identity = row.agent_live_identity
        local diagnostics = {}
        local agent_id = row.agent_id
        if not agent_id then
            local ok, err, focused, values = api().agent.focused(session.id)
            if not ok then
                return false, err, nil, values
            end
            vim.list_extend(diagnostics, values or {})
            agent_id = focused and focused.id
        end
        local loaded, err, _, values = api().session.load(session.id)
        vim.list_extend(diagnostics, values or {})
        if not loaded and err ~= "session is already current" then
            return false, err, nil, diagnostics
        end
        if agent_id then
            local show_agent = row.kind == "agent" and api().agent._reveal or api().agent.focus
            local focused, focus_err, _, focus_values = show_agent(session.id, agent_id, identity)
            vim.list_extend(diagnostics, focus_values or {})
            -- Loading may already have committed; a focus failure is feedback,
            -- not a failed/rolled-back session switch.
            if not focused then
                diagnostics[#diagnostics + 1] = focus_err
            end
        end
        return true, nil, nil, diagnostics
    end, true)
end

local function focus_agent()
    local row = selected_row()
    if not row or not row.agent_id then
        return false
    end
    local current = api().state.current()
    local current_session = current and current.id == row.session_id
    local nonterminal = registered_nonterminal(row)
    if row.kind == "agent" and not nonterminal then
        return session_action(function(session)
            return attention.focus(attention_entry(row, session))
        end, not current_session, row)
    end
    if not current_session then
        return false
    end
    return session_action(function(session)
        local identity = row.agent_live_identity
        if row.kind == "tab" then
            local action = attention.actions(attention_entry(row, session)).focus
            if not nonterminal and not action.available then
                return false, action.reason
            end
            local tab = live_tab(row)
            local win = tab and editor.editing_window(tab)
            if not win then
                return false, "selected tab is no longer available"
            end
            return api().agent._focus_in_window(session.id, row.agent_id, win, identity)
        end
        return api().agent._reveal(session.id, row.agent_id, identity)
    end, false, row)
end

local function inspect_selected()
    local row = selected_row()
    if row and not row.agent_id and row.terminal_entry then
        return terminal_action("inspect", row)
    end
    if busy() or not row or not row.agent_id then
        return false
    end
    local session = live_session(row.session_id)
    if not session then
        return false
    end
    local action = attention.actions(attention_entry(row, session)).inspect
    if not action.available and not registered_nonterminal(row) then
        report_error(action.reason)
        return false
    end
    local identity = row.agent_live_identity
    local called, ok, err, explanation =
        pcall(api().agent.explain, session.id, row.agent_id, identity)
    if not called or not ok then
        if identity then
            report_error(called and err or ok)
            return false
        end
        explanation = nil
    end
    local buf = explanation and explanation.target and explanation.target.bufnr
    local live_terminal = valid_buffer(buf) and vim.bo[buf].buftype == "terminal"
    local lines = require("sess.ui.agent_status").details(explanation, {
        session = session.metadata.name,
        terminal = live_terminal and ("buffer " .. buf) or nil,
        directory = live_terminal and terminal_directory(buf, session.id) or row.terminal_directory,
        agent = row.agent,
        attention_now = attention_clock.now(),
    })
    if row.terminal_entry then
        for _, line in ipairs(terminal_ui.details(row.terminal_entry)) do
            if vim.startswith(line, "Workload: ") or vim.startswith(line, "View: ") then
                lines[#lines + 1] = line
            end
        end
    end
    return help.inspect(lines)
end

local function acknowledge_agent()
    return session_action(function(session, row)
        return attention.acknowledge(attention_entry(row, session))
    end)
end

local function prompt_session_rename(row)
    if not row then
        return false
    end
    return run_action(function(finish)
        local session, err = live_session(row.session_id)
        if not session then
            finish(function()
                return false, err
            end)
            return
        end
        local name = session.metadata.name
        vim.ui.input({
            prompt = 'Rename "' .. name .. '": ',
            default = name,
        }, function(value)
            finish(function()
                local trimmed = value ~= nil and vim.trim(value) or ""
                if trimmed == "" then
                    return nil
                end
                local target, target_err = live_session(row.session_id)
                if not target then
                    return false, target_err
                end
                return api().session.rename(target.id, trimmed)
            end)
        end)
    end)
end

local function delete_session()
    local row = selected_row()
    if not row then
        return false
    end
    local displayed_session
    for _, item in ipairs(state.snapshot and state.snapshot.sessions or {}) do
        if item.id == row.session_id then
            displayed_session = item
            break
        end
    end
    if not displayed_session then
        return false
    end
    local session_delete = require("sess.ui.session_delete")
    return run_action(function(finish, alive)
        local plan, err = session_delete.prepare(displayed_session, true)
        if not plan then
            return finish(function()
                return false, err
            end)
        end
        if not session_delete.confirm(plan) then
            return finish()
        end
        finish(function()
            local ok, delete_err, deleted, diagnostics = session_delete.execute(plan, alive)
            if ok then
                log.info(session_delete.success_message(deleted))
            end
            return ok, delete_err, deleted, diagnostics
        end)
    end)
end

local function rename_selected()
    local row = selected_row()
    if not row or row.kind ~= "tab" then
        return prompt_session_rename(row)
    end
    if not row.handle then
        report_error("open the tab before renaming it")
        return false
    end
    return run_action(function(finish)
        local tab = live_tab(row)
        if not tab then
            return finish(function()
                return false, "selected tab is no longer available"
            end)
        end
        vim.ui.input(
            { prompt = "Tab name (empty clears): ", default = tab_name.get(tab) },
            function(name)
                finish(function()
                    if name == nil then
                        return nil
                    end
                    if not live_tab(row) then
                        return false, "selected tab is no longer available"
                    end
                    tab_name.set(tab, name)
                    redraw_view()
                    local updated, err = pcall(vim.cmd.redrawtabline)
                    if not updated then
                        report_error(err)
                    end
                    return true
                end)
            end
        )
    end)
end

local function toggle_completed()
    local row = selected_row()
    if busy() or not row then
        return false
    end
    local session, err = live_session(row.session_id)
    if not session then
        report_error(err)
        return false
    end
    local id = session.id
    local key = require("sess.ui.rows").session_key(id)
    local previous_expansion, previous_workloads = state.expanded[key], state.workloads_by_id
    local showing = state.completed_by_id[id]
    local instance = state.instance
    local next_workloads, diagnostics
    if showing then
        state.completed_by_id[id] = nil
        next_workloads = { [id] = { live = (previous_workloads[id] or {}).live or {} } }
    else
        state.completed_by_id[id] = true
        next_workloads, diagnostics = collect_workloads({ session })
        if state.instance ~= instance then
            return false
        end
        state.expanded[key] = true
    end
    state.workloads_by_id = vim.tbl_extend("force", previous_workloads, next_workloads)
    if redraw_view() then
        if diagnostics then
            notify_refresh_diagnostics(diagnostics, "workload_diagnostics")
        end
        return true
    end
    state.completed_by_id[id], state.expanded[key] = showing, previous_expansion
    state.workloads_by_id = previous_workloads
    return false
end

local function toggle_selected()
    local rows = require("sess.ui.rows")
    if busy() then
        return false
    end
    local row = selected_row()
    if not row then
        return false
    end
    local key = rows.session_key(row.session_id)
    local previous = state.expanded[key]
    for _, parent in ipairs(state.rows) do
        if parent.key == key then
            state.expanded[key] = not parent.expanded
            break
        end
    end
    if redraw_view() then
        return true
    end
    state.expanded[key] = previous
    return false
end

local function expand_all()
    if busy() then
        return false
    end
    local previous = vim.deepcopy(state.expanded)
    local any_expanded = false
    for _, row in ipairs(state.rows) do
        if row.kind == "session" and row.expanded then
            any_expanded = true
            break
        end
    end
    for _, row in ipairs(state.rows) do
        if row.kind == "session" then
            state.expanded[row.key] = not any_expanded
        end
    end
    if redraw_view() then
        return true
    end
    state.expanded = previous
    return false
end

local function move_header(direction)
    local current = save_view() or selected_index(state.rows) or 1
    local target
    if direction > 0 then
        for index = current + 1, #state.rows do
            if state.rows[index].kind == "session" then
                target = index
                break
            end
        end
        if not target then
            for index, row in ipairs(state.rows) do
                if row.kind == "session" then
                    target = index
                    break
                end
            end
        end
    else
        for index = current - 1, 1, -1 do
            if state.rows[index].kind == "session" then
                target = index
                break
            end
        end
        if not target then
            for index = #state.rows, 1, -1 do
                if state.rows[index].kind == "session" then
                    target = index
                    break
                end
            end
        end
    end
    if not target then
        return true
    end
    local selected = state.rows[target].key
    local ok, err = render(state.rows, selected, true, target)
    if not ok then
        return false, err
    end
    state.selected_key = selected
    save_view()
    return true
end

local function sidebar_focused()
    return state.open
        and attached_window() == vim.api.nvim_get_current_win()
        and state.buf == vim.api.nvim_get_current_buf()
end

local function cycle_session(direction)
    if not opts.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    if state.pending_action or state.rendering then
        return false, "sidebar action in progress"
    end
    if sidebar_focused() then
        return move_header(direction)
    end
    local active = api().state.active()
    if #active == 0 then
        return true
    end
    local current = api().state.current()
    local target = direction > 0 and active[1] or active[#active]
    for index, session in ipairs(active) do
        if current and session.id == current.id then
            target = active[(index - 1 + direction) % #active + 1]
            break
        end
    end
    if not current or target.id ~= current.id then
        local ok, err, item, diagnostics = api().session.load(target)
        notify_diagnostics(diagnostics)
        if ok then
            require("sess.ui.switch_feedback").session(item)
        end
        return ok, err
    end
    return true
end

function M.next_session()
    return cycle_session(1)
end

function M.prev_session()
    return cycle_session(-1)
end

function M.move_session(direction)
    if not opts.is_setup() then
        return false, "sess.nvim is not initialized; call setup() first"
    end
    if direction ~= "up" and direction ~= "down" then
        return false, "expected 'up' or 'down'"
    end
    if state.pending_action or state.rendering then
        return false, "sidebar action in progress"
    end
    local id
    if sidebar_focused() then
        local row = selected_row()
        if not row then
            return false, "select a session, tab, or agent row"
        end
        id = row.session_id
    else
        local current = api().state.current()
        if not current then
            return false, "no current session"
        end
        id = current.id
    end
    local ok, err, moved = api().session._move_active(id, direction == "up" and -1 or 1)
    if moved and M.is_open() and state.snapshot then
        -- Keep the displayed agents and marks while putting the live order on screen.
        redraw_view(vim.tbl_extend("force", state.snapshot, { sessions = api().state.active() }))
        M.refresh()
    end
    return ok, err
end

local function select_mouse()
    local position = vim.fn.getmousepos()
    local win = attached_window()
    if position.winid ~= win then
        return false
    end
    local row = row_at_line(position.line)
    if row then
        state.selected_key = row.key
        vim.api.nvim_win_set_cursor(win, { position.line, 0 })
        return true
    end
    return false
end

local function accept_help(row, current, agent_actions, nonterminal)
    if not row then
        return
    end
    local is_current = current and current.id == row.session_id
    if row.kind == "terminal_section" then
        return nil, "select a terminal result"
    elseif row.kind == "tab" then
        return row.handle and "Open selected tab" or "Load session into selected tab"
    elseif row.kind == "agent" then
        local label = is_current and "Focus selected agent"
            or "Load session and focus selected agent"
        return label, not nonterminal and agent_actions.focus.reason or nil
    elseif is_current then
        return "Focus remembered agent, if any"
    end
    return "Load session, then focus remembered agent, if any"
end

local function install_mappings()
    for _, lhs in ipairs(state.installed_keys) do
        pcall(vim.keymap.del, "n", lhs, { buffer = state.buf })
    end
    state.installed_keys = {}
    local keymaps = vim.tbl_extend("keep", state.options.keymaps, { acknowledge = "a" })
    local keys = {}
    for name, lhs in pairs(keymaps) do
        if lhs then
            keys[name] = vim.keycode(lhs)
        end
    end
    local function map(name, callback)
        local key = keys[name]
        if not key then
            return
        end
        -- A shorter mapping must wait when it also starts another mapping.
        local nowait = true
        for _, other in pairs(keys) do
            if #other > #key and vim.startswith(other, key) then
                nowait = false
                break
            end
        end
        local lhs = keymaps[name]
        vim.keymap.set("n", lhs, callback, { buffer = state.buf, silent = true, nowait = nowait })
        state.installed_keys[#state.installed_keys + 1] = lhs
    end
    map("accept", accept)
    map("toggle_expansion", toggle_selected)
    map("toggle_all", expand_all)
    for name, direction in pairs({ next_session = 1, prev_session = -1 }) do
        map(name, function()
            if help.scroll(direction) then
                return true
            end
            local ok, err = cycle_session(direction)
            if not ok then
                report_error(err)
            end
            return ok
        end)
    end
    map("refresh_alt", M.refresh)
    map("refresh", M.refresh)
    map("rename", rename_selected)
    map("unload", function()
        return session_action(function(session, _, alive)
            return require("sess.ui.unload")(session.id, alive)
        end)
    end)
    map("delete", delete_session)
    map("toggle_pin", function()
        return session_action(function(session)
            return api().session.toggle_pin(session.id)
        end)
    end)
    map("copy_path", function()
        return session_action(function(session)
            local ok, message = clipboard.copy_path(session.metadata.cwd)
            if not ok then
                return false, message
            end
            log.info(message)
        end)
    end)
    map("focus_agent", focus_agent)
    map("inspect", inspect_selected)
    map("acknowledge", acknowledge_agent)
    map("show_completed", toggle_completed)
    for key, action in pairs({
        browse_output = "browse",
        stop_terminal = "stop",
    }) do
        map(key, function()
            return terminal_action(action)
        end)
    end
    map("help", function()
        if help.is_showing() then
            return help.close()
        end
        local row = selected_row()
        local current = api().state.current()
        local row_types = state.options.mode == "tabs" and "session, tab, agent, or terminal"
            or "session, agent, or terminal"
        local reason = not row and ("cursor is not on a " .. row_types .. " row") or nil
        local session = row and live_session(row.session_id)
        if row and not session then
            reason = "session is no longer active"
        end
        local agent_actions = attention.actions(attention_entry(row, session))
        local parked_tab = row and row.kind == "tab" and not row.handle
        local agent_reason = reason or (not row.agent_id and "select an agent row") or nil
        local focus_reason, inspect_reason = agent_reason, agent_reason
        local nonterminal = registered_nonterminal(row)
        local shared_agent_row = row and row.kind == "agent" and not nonterminal
        if not agent_reason then
            if not nonterminal then
                focus_reason, inspect_reason =
                    agent_actions.focus.reason, agent_actions.inspect.reason
            end
            if not shared_agent_row and (not current or current.id ~= row.session_id) then
                focus_reason = "agent session is not current"
            end
        end
        local terminal = row and row.terminal_entry
        local terminal_actions = terminal and terminal_ui.actions(terminal)
        local accept_label, accept_reason = accept_help(row, current, agent_actions, nonterminal)
        return help.show({
            row_reason = reason,
            accept_label = accept_label,
            accept_reason = accept_reason,
            accept_terminal = row
                    and row.kind == "terminal"
                    and terminal_actions
                    and terminal_actions[terminal.terminal.running and "open" or "history"]
                or nil,
            inspect_terminal = terminal_actions and not row.agent_id and terminal_actions.inspect
                or nil,
            terminal_actions = terminal_actions,
            showing_completed = row and state.completed_by_id[row.session_id],
            rename_reason = parked_tab and "open the tab before renaming it" or nil,
            focus_reason = focus_reason,
            inspect_reason = inspect_reason,
            agent_actions = shared_agent_row and agent_actions or nil,
            focus_label = shared_agent_row
                    and (current and current.id == row.session_id and "Focus" or accept_label)
                or nil,
            acknowledge = agent_actions.acknowledge,
            busy = state.pending_action ~= nil or state.refreshing,
            keymaps = keymaps,
            mode = state.options.mode,
        })
    end)
    local function close_help_or_sidebar()
        if help.is_showing() then
            return help.close()
        end
        return M.close()
    end
    map("close", close_help_or_sidebar)
    map("close_alt", close_help_or_sidebar)
    -- Native clicks select rows and let Neovim start dragging the split.
    map("accept_mouse", function()
        if select_mouse() then
            accept()
        end
    end)
end

local function only_with_sidebar(lhs)
    local count = vim.v.count
    local tab = vim.api.nvim_get_current_tabpage()
    local win = attached_window(tab)
    if not state.options.enabled or not state.open or not win then
        local keys = (count > 0 and tostring(count) or "") .. vim.keycode(lhs)
        vim.cmd.normal({ args = { keys }, bang = true })
        return
    end

    local target = count > 0 and vim.fn.win_getid(math.min(count, vim.fn.winnr("$")))
        or vim.api.nvim_get_current_win()
    if target == win then
        target = editor.editing_window(tab)
    end
    if target then
        local ok, err = editor.only_window(target)
        if not ok then
            log.error(tostring(err))
        end
    end
end

local function install_only_mappings()
    local mapped = {}
    for _, mapping in ipairs(vim.api.nvim_get_keymap("n")) do
        mapped[vim.keycode(mapping.lhs)] = true
    end
    if mapped[vim.keycode("<C-w>")] then
        return
    end
    for _, lhs in ipairs({ "<C-w>o", "<C-w><C-o>" }) do
        if not mapped[vim.keycode(lhs)] then
            vim.keymap.set("n", lhs, function()
                only_with_sidebar(lhs)
            end, { desc = "Keep one editing window and the Sess sidebar" })
        end
    end
end

function M.configure(options, git_enabled)
    if git_enabled ~= nil then
        state.git_enabled = git_enabled
    end
    local previous_expansion = state.options.active_expand
    state.options = vim.tbl_deep_extend("force", vim.deepcopy(state.options), options or {})
    if state.options.active_expand ~= previous_expansion then
        state.expanded = {}
    end
    if state.options.enabled then
        install_only_mappings()
    end
end

function M.setup_preferences(group, exclude_filetypes)
    local saved, err = storage.read_sidebar_state()
    if err then
        report_error(err)
    end
    saved = saved or { open = false }
    state.width = saved.width
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = group,
        callback = function()
            if not state.options.enabled or not state.was_opened then
                return
            end
            capture_width()
            local open = state.open
            -- :close may have invalidated a view just before :quit, without
            -- giving the deferred WinClosed reconciliation time to run.
            for tab, pane in pairs(state.windows) do
                if explicitly_closed(tab, pane) then
                    open = false
                    break
                end
            end
            local changes = {}
            if open ~= saved.open then
                changes.open = open
            end
            if state.width ~= saved.width then
                changes.width = state.width
            end
            if next(changes) == nil then
                return
            end
            local ok, write_err = storage.write_sidebar_state(changes)
            if not ok then
                log.error("failed to save sidebar state: " .. tostring(write_err))
            end
        end,
    })
    if not saved.open then
        return
    end
    -- Check startup targets before session restoration can replace the layout.
    -- A missing target is a new file, not a directory launch.
    for _, target in ipairs(vim.fn.argv(-1, -1)) do
        if vim.fn.isdirectory(target) == 0 then
            return
        end
    end
    return function()
        if not state.options.enabled or state.open then
            return
        end
        if vim.tbl_contains(exclude_filetypes or {}, vim.bo.filetype) then
            return
        end
        local content_win = vim.api.nvim_get_current_win()
        local opened, open_err = M.open()
        if not opened then
            log.error(open_err or "failed to open sidebar")
        elseif valid_window(content_win) then
            pcall(vim.api.nvim_set_current_win, content_win)
        end
    end
end

local function close_sidebar()
    if not state.open then
        return true
    end
    if not help.close() then
        return false, "failed to close sidebar help"
    end
    stop_polling()
    local closed, err = close_owned_windows()
    if not closed then
        start_polling()
        sync_attention()
        return false, "failed to close sidebar window: " .. tostring(err)
    end
    finish_close()
    return true
end

function M.open(enter)
    if state.cleanup_in_progress then
        return false, "sidebar cleanup in progress"
    end
    return run_operation("open", function()
        if not state.options.enabled then
            return false, "sidebar is disabled"
        end
        if state.open then
            local prepared, err = prepare_tabs()
            if prepared then
                refresh_initial_workloads()
            end
            return prepared, err
        end
        local snapshot_ok, snapshot = pcall(api().active.initial_snapshot)
        if not snapshot_ok then
            return false, tostring(snapshot)
        end
        state.instance, state.pending_action = {}, nil
        state.refresh_diagnostics, state.workload_diagnostics = {}, {}
        state.completed_by_id, state.workloads_by_id = {}, {}
        git.clear_cache()
        state.open = true
        local prepared, err = prepare_tabs()
        local win = attached_window()
        if not prepared or not render_window(true) then
            local closed, close_err = close_sidebar()
            return false,
                (err or "sidebar has no editing window") .. (closed and "" or ("; " .. close_err))
        end
        local installed, map_err = pcall(install_mappings)
        if not installed then
            local closed, close_err = close_sidebar()
            return false, tostring(map_err) .. (closed and "" or ("; " .. close_err))
        end
        local committed, render_err = commit(snapshot, true)
        if not committed then
            close_sidebar()
            return false, render_err
        end
        if enter ~= false and win then
            local focused, focus_err = pcall(vim.api.nvim_set_current_win, win)
            if not focused then
                local closed, close_err = close_sidebar()
                return false, tostring(focus_err) .. (closed and "" or ("; " .. close_err))
            end
        end
        state.was_opened = true
        start_polling()
        if M.is_open() then
            request_refresh({ workloads = true })
        else
            state.initial_workloads_pending = true
        end
        queue_git_refresh()
        return true
    end)
end

function M.focus()
    local opened, err = M.open()
    if not opened then
        return false, err
    end
    return run_operation("focus", function()
        local win = attached_window()
        if not state.open or not win then
            return false, "sidebar window is unavailable in the current tab"
        end
        return pcall(vim.api.nvim_set_current_win, win)
    end)
end

function M.close()
    if state.cleanup_in_progress then
        return false, "sidebar cleanup in progress"
    end
    return run_operation("close", function()
        save_view()
        return close_sidebar()
    end)
end

function M.toggle()
    if state.open then
        return M.close()
    end
    return M.open(false)
end

function M.is_open()
    return state.open and attached_window() ~= nil
end

--- True only when the committed sidebar shows the full current session name.
function M.session_visible(item)
    local win = attached_window()
    local name = item and item.metadata and item.metadata.name
    if
        not win
        or not state.open
        or state.rendering
        or not presentation_intact()
        or type(name) ~= "string"
        or name == ""
        or vim.fn.pumvisible() == 1
    then
        return false
    end
    for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(candidate).relative ~= "" then
            return false -- The sidebar may be covered by another UI.
        end
    end
    local dimensions = vim.fn.getwininfo(win)[1]
    local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
    if not dimensions or view.leftcol ~= 0 then
        return false
    end
    local width = vim.api.nvim_win_get_width(win) - dimensions.textoff
    for index, row in ipairs(state.rows) do
        if row.kind == "session" and row.current and row.session_id == item.id then
            local line = state.row_lines[index]
            local part = row.session_name_part and row.display_parts[row.session_name_part]
            return line ~= nil
                and line >= dimensions.topline
                and line <= dimensions.botline
                and part ~= nil
                and part.text == name
                and vim.fn.strdisplaywidth(row.display) <= width
                and vim.api.nvim_win_call(win, function()
                    return vim.fn.foldclosed(line) == -1
                end)
        end
    end
    return false
end

-- Return the committed agent only while the same editing view owns the row.
function M.tabline_agent(session, tab, win, buf)
    local agent = state.tabline_agents[tab]
    if not agent or not M.is_open() or session ~= state.snapshot.current_id or win ~= agent.win then
        return
    end
    local terminal_views = require("sess.terminal.views")
    buf = terminal_views.live_buffer(buf)
    if buf ~= agent.buf or not valid_buffer(buf) then
        return
    end
    local terminal = agent.terminal
    if vim.bo[buf].buftype == "terminal" then
        local job = vim.b[buf].terminal_job_id
        if
            not terminal
            or not job
            or job ~= terminal.job
            or terminal.name ~= vim.api.nvim_buf_get_name(buf)
            or terminal.workload ~= terminal_views.agent_workload_identity(buf, job)
            or require("sess.agent.terminal_probe").job_exited(buf, job)
        then
            return
        end
    elseif terminal then
        return
    end
    return agent.name, agent.status, agent.seen
end

-- Internal UI seam: report only an attached edge split in the current tab.
function M.tabline_geometry()
    local win = attached_window()
    if not state.open or not win then
        return nil
    end
    local col = vim.api.nvim_win_get_position(win)[2]
    local width = vim.api.nvim_win_get_width(win)
    local at_edge = col == 0 or col + width == vim.o.columns
    if not at_edge or width >= vim.o.columns - 1 then
        return nil
    end
    return { win = win, col = col, width = width }
end

-- Called outside tabline evaluation; never probes metadata or mutates sessions.
function M.redraw_heading()
    local buffer_heading_visible = not tabline.heading_visible()
    if
        not M.is_open()
        or editor.is_transient_ui_suspended()
        or state.buffer_heading_visible == buffer_heading_visible
    then
        return
    end
    save_view()
    local ok, err = render(state.rows, state.selected_key)
    if not ok then
        report_error(err)
    end
end

function M.refresh(workloads)
    if not state.open then
        return false, "sidebar is closed"
    end
    if state.pending_action then
        return false, "sidebar action in progress"
    end
    if editor.is_transient_ui_suspended() then
        return true
    end
    local attached, attach_err = prepare_current()
    if not attached then
        return false, attach_err
    end
    capture_width()
    if state.refreshing then
        if workloads ~= false then
            state.refresh_token.refresh_terminals = true
            state.refresh_token.refresh_workloads = true
            state.refresh_token.refresh_marks = true
        end
        return true
    end
    return request_refresh({ marks = true, workloads = workloads ~= false })
end

function M.stop()
    stop_polling()
    return true
end

local function suspend_transient()
    if not help.close() then
        return false, "failed to close sidebar help"
    end
    if state.open then
        capture_width(false)
    end
    stop_polling()
    return true
end

local function resume_transient()
    if state.open then
        -- Layout-driven width changes are not updates to the user's preference.
        for tab, pane in pairs(state.windows) do
            if attached_window(tab) == pane.win then
                remember_width(pane)
            end
        end
        start_polling()
        queue_switch_refresh()
    end
    return true
end

local function reconcile_lost_window(tab, pane)
    if state.windows[tab] ~= pane or attached_window(tab) == pane.win then
        return
    end
    retire_window(tab)
    -- Losing a tab retires just its view. Losing the pane in a surviving tab
    -- (including repurposing its window) is a global sidebar close.
    if state.open and explicitly_closed(tab, pane) then
        local closed, err = M.close()
        if not closed then
            report_error(err)
        end
    end
end

local function has_other_content(tab, sidebar_win)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if win ~= sidebar_win then
            local config = vim.api.nvim_win_get_config(win)
            local buffer = vim.bo[vim.api.nvim_win_get_buf(win)]
            -- Display-only overlays with retained buffers need not keep a tab open.
            if
                config.relative == ""
                or config.focusable ~= false
                or buffer.buftype ~= "nofile"
                or buffer.bufhidden ~= "hide"
            then
                return true
            end
        end
    end
    return false
end

local function reconcile_sidebar_only_tab(tab, sidebar_win)
    if
        not state.open
        or attached_window(tab) ~= sidebar_win
        or editor.is_transient_ui_suspended()
        or not vim.api.nvim_tabpage_is_valid(tab)
        or not valid_window(sidebar_win)
        or vim.api.nvim_win_get_buf(sidebar_win) ~= state.buf
    then
        return
    end

    if editor.editing_window(tab) then
        return
    end

    if #vim.api.nvim_list_tabpages() > 1 and not has_other_content(tab, sidebar_win) then
        -- Let the native close destroy the empty tab without affecting other views.
        local ok, err = pcall(vim.api.nvim_win_close, sidebar_win, false)
        if not ok then
            report_error(err)
        end
        return
    end

    -- Keep an editing root in the final tab or beside remaining content.
    local ok, err = pcall(function()
        local buf = vim.api.nvim_create_buf(true, false)
        vim.api.nvim_open_win(buf, tab == vim.api.nvim_get_current_tabpage(), {
            win = sidebar_win,
            split = state.options.position == "left" and "right" or "left",
            width = vim.o.columns - 1 - preferred_split_width(),
        })
        if attached_window(tab) == sidebar_win then
            remember_width(state.windows[tab])
        end
    end)
    if not ok then
        report_error(err)
    end
end

vim.api.nvim_create_autocmd("User", {
    group = sidebar_group,
    pattern = { "SessCreated", "SessLoaded" },
    callback = on_git_session_enter,
})

vim.api.nvim_create_autocmd({ "BufWritePost", "FocusGained", "TermLeave" }, {
    group = sidebar_group,
    callback = queue_git_refresh,
})

vim.api.nvim_create_autocmd("User", {
    group = sidebar_group,
    pattern = "SessLoaded",
    callback = function()
        queue_switch_refresh(true)
    end,
})

vim.api.nvim_create_autocmd("User", {
    group = sidebar_group,
    pattern = {
        "SessCreated",
        "SessUnloaded",
        "SessDeleted",
        "SessRenamed",
        "SessWorkspaceSwitched",
    },
    callback = function(event)
        local session = type(event.data) == "table" and event.data.session
        if
            event.match == "SessDeleted"
            and type(session) == "table"
            and type(session.id) == "string"
        then
            git.forget(session.id)
        end
        if not state.open then
            return
        end
        local instance = state.instance
        vim.schedule(function()
            if
                state.open
                and state.instance == instance
                and state.switch_refresh ~= instance
                and not editor.is_transient_ui_suspended()
            then
                if M.is_open() then
                    local ok, snapshot = pcall(api().active.initial_snapshot)
                    if ok then
                        redraw_view(snapshot)
                    else
                        report_error(snapshot)
                    end
                end
                M.refresh()
            end
        end)
    end,
})

vim.api.nvim_create_autocmd("TabLeave", {
    group = sidebar_group,
    callback = function()
        if not editor.is_transient_ui_suspended() then
            save_view()
            capture_width()
        end
        stop_attention()
    end,
})
vim.api.nvim_create_autocmd({ "WinEnter", "TabEnter", "BufWinEnter" }, {
    group = sidebar_group,
    callback = function(event)
        if not state.open or editor.is_transient_ui_suspended() then
            return
        end
        local tab = vim.api.nvim_get_current_tabpage()
        local pane = state.windows[tab]
        if event.event == "BufWinEnter" and pane and valid_window(pane.win) then
            reconcile_lost_window(tab, pane)
            if not state.open then
                return
            end
        end
        -- WinEnter precedes TabEnter. BufWinEnter handles :tabnew inheriting a
        -- transient buffer until its real editing buffer is installed.
        if not pane then
            local prepared, err = prepare_tab(tab)
            if not prepared then
                report_error(err)
            end
        end
        local win = attached_window(tab)
        if event.event == "WinEnter" and not help.close_if_origin_changed() then
            report_error("failed to close sidebar help on window change")
        end
        if event.event == "TabEnter" then
            if not help.close() then
                report_error("failed to close sidebar help on tab change")
            end
            restore_view(state.view, win)
            if not win then
                cancel_refresh()
            end
        end
        if win and (event.event == "TabEnter" or not pane) then
            if state.snapshot and vim.api.nvim_win_get_width(win) ~= state.rendered_width then
                redraw_view()
            else
                sync_attention(true)
            end
            refresh_initial_workloads()
        end
    end,
})
vim.api.nvim_create_autocmd("WinScrolled", {
    group = sidebar_group,
    callback = function(event)
        local win = attached_window()
        local key = win and tostring(win)
        if
            key
            and (event.match == key or vim.v.event[key])
            and not editor.is_transient_ui_suspended()
        then
            sync_attention(true)
        end
    end,
})
vim.api.nvim_create_autocmd("User", {
    group = sidebar_group,
    pattern = "SessTerminalViewOpened",
    callback = function()
        queue_terminal_refresh(true)
    end,
})
vim.api.nvim_create_autocmd("User", {
    group = sidebar_group,
    pattern = "SessTerminalWorkloadChanged",
    callback = function()
        queue_terminal_refresh(true)
    end,
})
vim.api.nvim_create_autocmd("User", {
    group = sidebar_group,
    -- Ordinary output can change agent status, but does not invalidate inventory or marks.
    pattern = {
        "SessTerminalViewChanged",
        "SessAgentCompletionSeen",
        "SessAgentProgramStatusChanged",
    },
    callback = function()
        queue_terminal_refresh()
    end,
})
vim.api.nvim_create_autocmd("TabClosedPre", {
    group = sidebar_group,
    callback = function()
        local pane = state.windows[vim.api.nvim_get_current_tabpage()]
        if pane and not valid_window(pane.win) then
            -- Distinguish :close | tabclose from a pane destroyed by tabclose.
            pane.closed_before_tab = true
        end
    end,
})
vim.api.nvim_create_autocmd("WinClosed", {
    group = sidebar_group,
    callback = function(args)
        local win = tonumber(args.match)
        if not win or not state.open or state.closing_windows then
            return
        end
        for tab, pane in pairs(state.windows) do
            if pane.win == win then
                if tab == vim.api.nvim_get_current_tabpage() then
                    save_view()
                    capture_width()
                end
                -- WinClosed precedes native tab removal. Wait to distinguish
                -- an explicit split close from a tab that is being destroyed.
                vim.schedule(function()
                    reconcile_lost_window(tab, pane)
                end)
                return
            end
        end
        if valid_window(win) and not editor.is_transient_ui_suspended() then
            local tab = vim.api.nvim_win_get_tabpage(win)
            local sidebar_win, instance = attached_window(tab), state.instance
            vim.schedule(function()
                if state.instance ~= instance or editor.is_transient_ui_suspended() then
                    return
                end
                if sidebar_win then
                    reconcile_sidebar_only_tab(tab, sidebar_win)
                elseif vim.api.nvim_tabpage_is_valid(tab) and not state.windows[tab] then
                    -- An editing split closing may free room for the view.
                    local prepared, err = prepare_tab(tab)
                    if not prepared then
                        report_error(err)
                    elseif attached_window(tab) and tab == vim.api.nvim_get_current_tabpage() then
                        queue_switch_refresh()
                    end
                end
            end)
        end
    end,
})
vim.api.nvim_create_autocmd("BufWinLeave", {
    group = sidebar_group,
    callback = function(event)
        if not state.open or state.closing_windows or event.buf ~= state.buf then
            return
        end
        local instance = state.instance
        vim.schedule(function()
            if state.instance == instance then
                for tab, pane in pairs(state.windows) do
                    reconcile_lost_window(tab, pane)
                end
            end
        end)
    end,
})
vim.api.nvim_create_autocmd("BufWipeout", {
    group = sidebar_group,
    callback = function(args)
        if state.buf ~= args.buf then
            return
        end
        save_view()
        state.cleanup_in_progress = true
        if state.open and not state.closing_windows then
            local closed, err = close_owned_windows()
            finish_close()
            if not help.close() then
                report_error("failed to close sidebar help after buffer wipe")
            end
            if not closed then
                report_error("failed to close sidebar window after buffer wipe: " .. tostring(err))
            end
        end
        state.buf = nil
        -- Reject nested open through the rest of the wipe event.
        vim.schedule(function()
            state.cleanup_in_progress = false
        end)
    end,
})

vim.api.nvim_create_autocmd({ "TermOpen", "TermClose", "BufUnload" }, {
    group = sidebar_group,
    callback = function(event)
        -- Neovim may delete the buffer in an earlier TermClose callback.
        if
            event.event == "TermClose"
            or (valid_buffer(event.buf) and vim.bo[event.buf].buftype == "terminal")
        then
            queue_terminal_refresh(true)
        end
    end,
})

vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, {
    group = sidebar_group,
    callback = function(event)
        if not state.open or editor.is_transient_ui_suspended() then
            return
        end
        if event.event == "VimResized" then
            local prepared, err = prepare_tabs()
            if not prepared then
                report_error(err)
            end
            refresh_initial_workloads()
        end
        if M.is_open() then
            capture_width()
            if
                state.snapshot
                and vim.api.nvim_win_get_width(attached_window()) ~= state.rendered_width
            then
                redraw_view()
            else
                sync_attention(true)
            end
        end
    end,
})

local tab_events = {
    "TabEnter",
    "TabClosed",
    "WinEnter",
    "WinClosed",
    "BufEnter",
    "BufWinEnter",
    "BufFilePost",
    "TermOpen",
    "TermRequest",
}
if vim.fn.exists("##TabMoved") == 1 then
    tab_events[#tab_events + 1] = "TabMoved"
end
local pending_tab_redraw
local function redraw_tabs()
    if
        state.options.mode ~= "tabs"
        or not state.open
        or editor.is_transient_ui_suspended()
        or state.switch_refresh == state.instance
        or pending_tab_redraw == state.instance
    then
        return
    end
    local instance = state.instance
    pending_tab_redraw = instance
    vim.schedule(function()
        if pending_tab_redraw == instance then
            pending_tab_redraw = nil
        end
        if
            state.instance == instance
            and M.is_open()
            and state.snapshot
            and state.switch_refresh ~= instance
            and not editor.is_transient_ui_suspended()
        then
            redraw_view()
        end
    end)
end

vim.api.nvim_create_autocmd("User", {
    group = sidebar_group,
    pattern = "SessTerminalViewDirectoryChanged",
    callback = redraw_tabs,
})

vim.api.nvim_create_autocmd("User", {
    group = sidebar_group,
    pattern = {
        "SessTerminalViewProgramChanged",
        "SessTmuxTerminalDirectoryChanged",
        "SessDirectTerminalDirectoryChanged",
    },
    callback = function(event)
        local buf = event.data and event.data.buf
        if not buf or not M.is_open() then
            return
        end
        for _, row in ipairs(state.rows or {}) do
            if row.kind == "tab" and row.bufnr == buf then
                redraw_tabs()
                return
            end
        end
    end,
})

vim.api.nvim_create_autocmd(tab_events, {
    group = sidebar_group,
    callback = function(event)
        if event.event ~= "TermRequest" or tab_name.is_title_request(event) then
            redraw_tabs()
        end
    end,
})

local registered, registration_err = editor.register_transient_owner({
    suspend = suspend_transient,
    resume = resume_transient,
})
if not registered then
    log.warn("sidebar transient owner registration failed: " .. tostring(registration_err))
end

return M
