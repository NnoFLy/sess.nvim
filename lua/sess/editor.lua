local M = {}

local tab_name = require("sess.tab_name")
local terminal_views = require("sess.terminal.views")

local parking
local buffer_protectors = {}
local editing_windows = {}

local function protect_buffers()
    for _, protect in ipairs(buffer_protectors) do
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            protect(buf)
        end
    end
end

-- Transient UI owners temporarily remove their windows while the editor
-- changes layouts or writes Vim session files. The adapter knows only this
-- generic boundary; each owner keeps its own logical state.
local transient_owners = {}
local transient_suspend_depth = 0

function M.register_transient_owner(owner)
    if type(owner) ~= "table" then
        return false, "transient owner must be a table"
    end
    if type(owner.suspend) ~= "function" or type(owner.resume) ~= "function" then
        return false, "transient owner must provide suspend and resume callbacks"
    end
    transient_owners[#transient_owners + 1] = owner
    return true
end

function M.is_transient_ui_suspended()
    return transient_suspend_depth > 0
end

local function transient_call(fn)
    local outer = transient_suspend_depth == 0
    local suspended = {}

    -- Establish the guard before callbacks run. A callback may invoke another
    -- editor operation, which must share this suspension rather than suspend
    -- every owner recursively.
    transient_suspend_depth = transient_suspend_depth + 1
    if outer then
        for _, owner in ipairs(transient_owners) do
            local called, ok, err = pcall(owner.suspend)
            if not called or ok == false then
                -- Keep the guard active while already-suspended owners roll
                -- back; their callbacks may also perform editor operations.
                for index = #suspended, 1, -1 do
                    pcall(suspended[index].resume)
                end
                transient_suspend_depth = transient_suspend_depth - 1
                return false, (called and err) or ok or "transient UI suspend failed"
            end
            suspended[#suspended + 1] = owner
        end
    end

    local results = { xpcall(fn, debug.traceback) }
    local called = table.remove(results, 1)

    local resume_error
    if outer then
        -- Keep the guard active through resume callbacks as well.
        for index = #suspended, 1, -1 do
            local resumed, ok, err = pcall(suspended[index].resume)
            if not resumed or ok == false then
                resume_error = resume_error
                    or (resumed and err)
                    or ok
                    or "transient UI resume failed"
            end
        end
    end
    transient_suspend_depth = transient_suspend_depth - 1

    if not called then
        return false, results[1]
    end
    if resume_error then
        return false, "transient UI resume failed: " .. tostring(resume_error)
    end
    return unpack(results)
end

-- Deprecated test/integration seams retained without giving the adapter
-- persistence knowledge. Lifecycle code uses the path-based methods below.
local legacy_snapshot = function() end
local legacy_load = function() end

local function command(cmd, path)
    vim.cmd({ cmd = cmd, args = path and { path } or {}, magic = { file = false, bar = false } })
end

-- Neovim's ui2 windows are owned by the editor, not by a session. Keep them
-- out of captured views and do not close them while changing sessions.
local ui2
local function get_ui2()
    if ui2 == nil then
        local ok, module = pcall(require, "vim._core.ui2")
        ui2 = ok and module or false
    end

    return ui2 or nil
end

function M.is_ui2_window(win)
    local module = get_ui2()
    if not module then
        return false
    end

    for _, target in pairs(module.wins or {}) do
        if target == win then
            return true
        end
    end

    return false
end

function M.is_ui2_buffer(buf)
    local module = get_ui2()
    if not module then
        return false
    end

    for _, target in pairs(module.bufs or {}) do
        if target == buf then
            return true
        end
    end

    return false
end

-- Transient UI is an editor-owned surface, not session content. Owners mark
-- their buffers (or windows) with this generic marker; the editor adapter does
-- not need to know which UI owns them.
function M.is_transient_buffer(buf)
    local valid, is_valid = pcall(vim.api.nvim_buf_is_valid, buf)
    return valid and is_valid and vim.b[buf].sess_transient_ui == true
end

function M.is_transient_window(win)
    local valid, is_valid = pcall(vim.api.nvim_win_is_valid, win)
    if not valid or not is_valid then
        return false
    end

    if vim.w[win].sess_transient_ui == true then
        return true
    end

    local buffer_ok, buf = pcall(vim.api.nvim_win_get_buf, win)
    return buffer_ok and M.is_transient_buffer(buf) or false
end

local function is_transient_only_buffer(buf)
    local called, windows = pcall(vim.fn.win_findbuf, buf)
    if not called or type(windows) ~= "table" or #windows == 0 then
        return false
    end

    for _, win in ipairs(windows) do
        if not M.is_transient_window(win) then
            return false
        end
    end
    return true
end

local function is_session_excluded_buffer(buf)
    return M.is_ui2_buffer(buf)
        or vim.b[buf].sess_mark_window
        or M.is_transient_buffer(buf)
        or is_transient_only_buffer(buf)
end

local function is_session_excluded_window(win, buf)
    return M.is_ui2_window(win)
        or vim.w[win].sess_mark_window
        or (buf and vim.b[buf].sess_mark_window)
        or M.is_transient_window(win)
end

local function is_editing_window(win, tab)
    if
        not win
        or not vim.api.nvim_win_is_valid(win)
        or vim.api.nvim_win_get_tabpage(win) ~= tab
    then
        return false
    end
    local config = vim.api.nvim_win_get_config(win)
    return config.relative == ""
        and not config.external
        and not is_session_excluded_window(win, vim.api.nvim_win_get_buf(win))
end

local function remember_editing_window(tab, win)
    editing_windows[tab] = { win = win, buf = vim.api.nvim_win_get_buf(win) }
end

function M.editing_window(tab)
    tab = tab or vim.api.nvim_get_current_tabpage()
    if type(tab) ~= "number" or not vim.api.nvim_tabpage_is_valid(tab) then
        return nil
    end
    if tab == 0 then
        tab = vim.api.nvim_get_current_tabpage()
    end
    local win = vim.api.nvim_tabpage_get_win(tab)
    if is_editing_window(win, tab) then
        remember_editing_window(tab, win)
        return win
    end
    local previous = editing_windows[tab]
    if
        previous
        and is_editing_window(previous.win, tab)
        and vim.api.nvim_win_get_buf(previous.win) == previous.buf
    then
        return previous.win
    end
    for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if is_editing_window(candidate, tab) then
            return candidate
        end
    end
end

local editing_group = vim.api.nvim_create_augroup("sess-editor-windows", { clear = true })
vim.api.nvim_create_autocmd({ "WinLeave", "BufEnter" }, {
    group = editing_group,
    callback = function()
        local tab, win = vim.api.nvim_get_current_tabpage(), vim.api.nvim_get_current_win()
        if is_editing_window(win, tab) then
            remember_editing_window(tab, win)
        end
    end,
})
vim.api.nvim_create_autocmd("TabClosed", {
    group = editing_group,
    callback = function()
        for tab in pairs(editing_windows) do
            if not vim.api.nvim_tabpage_is_valid(tab) then
                editing_windows[tab] = nil
            end
        end
    end,
})

local function prune_layout(node)
    if type(node) ~= "table" then
        return nil
    end

    if node[1] == "leaf" then
        if M.is_transient_window(node[2]) then
            return nil
        end
        return { "leaf", node[2] }
    end

    local children = {}
    for _, child in ipairs(node[2] or {}) do
        local kept = prune_layout(child)
        if kept then
            children[#children + 1] = kept
        end
    end

    if #children <= 1 then
        return children[1]
    end

    return { node[1], children }
end

-- Capture live buffer identities, not their contents. Unnamed/terminal buffers
-- can only be resumed in this process; persisted Vimscript cannot preserve jobs.
function M.capture()
    local view = {
        tabs = {},
        buffers = {},
        listing = {},
        current = vim.api.nvim_get_current_tabpage(),
        cwd = vim.fn.getcwd(-1, -1),
        this_session = vim.v.this_session,
    }

    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if not is_session_excluded_buffer(buf) then
            view.listing[buf] = vim.bo[buf].buflisted
            if vim.bo[buf].buflisted then
                view.buffers[buf] = true
            end
        end
    end

    for index, tab in ipairs(vim.api.nvim_list_tabpages()) do
        local entry = {
            layout = prune_layout(vim.fn.winlayout(index)),
            windows = {},
            floats = {},
            current = vim.api.nvim_tabpage_get_win(tab),
            name = tab_name.get(tab),
        }

        entry.cwd = vim.fn.haslocaldir(-1, index) == 1 and vim.fn.getcwd(-1, index) or nil

        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
            local config = vim.api.nvim_win_get_config(win)
            local buf = vim.api.nvim_win_get_buf(win)
            if not is_session_excluded_window(win, buf) then
                view.buffers[buf] = true

                -- nvim_win_call changes window context, not the effective cwd.
                local cwd = vim.fn.haslocaldir(win, index) == 1 and vim.fn.getcwd(win, index) or nil
                local saved = vim.api.nvim_win_call(win, function()
                    return {
                        buf = buf,
                        view = vim.fn.winsaveview(),
                        width = vim.api.nvim_win_get_width(win),
                        height = vim.api.nvim_win_get_height(win),
                        cwd = cwd,
                    }
                end)

                if config.relative == "" and not config.external then
                    entry.windows[win] = saved
                else
                    table.insert(entry.floats, { id = win, config = config, saved = saved })
                end
            elseif entry.current == win then
                entry.current = M.editing_window(tab)
            end
        end

        entry.id = tab
        if entry.layout then
            table.insert(view.tabs, entry)
        end
    end

    return view
end

function M.view_tab_editing_window(tab)
    if tab.windows[tab.current] then
        return tab.current
    end
    local layout = tab.layout
    while layout[1] ~= "leaf" do
        layout = layout[2][1]
    end
    return layout[2]
end

-- Bare directory launches may only take over a verified empty editor.
function M.is_empty_startup(bufhidden, parked, allow_parking)
    bufhidden = bufhidden or function(buf)
        return vim.bo[buf].bufhidden
    end
    if #vim.api.nvim_list_tabpages() ~= 1 then
        return false
    end
    local ordinary_windows = 0
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if not M.is_ui2_window(win) then
            ordinary_windows = ordinary_windows + 1
            local config = vim.api.nvim_win_get_config(win)
            if config.relative ~= "" or config.external then
                return false
            end
        end
    end
    if ordinary_windows ~= 1 or vim.fn.haslocaldir() ~= 0 or vim.fn.haslocaldir(-1, 0) ~= 0 then
        return false
    end
    local current = vim.api.nvim_get_current_buf()
    local options = vim.bo[current]
    local hidden = bufhidden(current)
    if
        not options.buflisted
        or not options.modifiable
        or options.readonly
        or options.filetype ~= ""
        or (hidden ~= "" and not (allow_parking and current == parking and hidden == "hide"))
    then
        return false
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if
            not M.is_ui2_buffer(buf)
            and (not parked or buf == current or not parked[buf])
            and (
                vim.bo[buf].buftype ~= ""
                or vim.bo[buf].modified
                or vim.api.nvim_buf_get_name(buf) ~= ""
                or (buf ~= current and vim.bo[buf].buflisted)
                or (
                    vim.api.nvim_buf_is_loaded(buf)
                    and (
                        vim.api.nvim_buf_line_count(buf) ~= 1
                        or vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= ""
                    )
                )
            )
        then
            return false
        end
    end
    return true
end

-- Prevent normal window/buffer switches from writing or destroying buffers,
-- including plugin buffers with bufhidden=wipe/delete/unload. Sourced code or
-- callbacks can still destroy state or override lifetime options mid-transition.
local function preserve_buffers(fn, keep_split_options)
    local options = keep_split_options and {}
        or { hidden = vim.o.hidden, autowrite = vim.o.autowrite, autowriteall = vim.o.autowriteall }
    local hidden = {}
    local function protect_buffer(buf)
        if vim.api.nvim_buf_is_valid(buf) and not is_session_excluded_buffer(buf) then
            local bufhidden = vim.bo[buf].bufhidden
            -- Keep native :only checks for ordinary file buffers.
            if keep_split_options and bufhidden == "" and vim.bo[buf].buftype == "" then
                return
            end
            if hidden[buf] == nil then
                hidden[buf] = bufhidden
            end
            vim.bo[buf].bufhidden = "hide"
        end
    end
    buffer_protectors[#buffer_protectors + 1] = protect_buffer

    local ok, result = xpcall(function()
        protect_buffers()

        if not keep_split_options then
            vim.o.hidden, vim.o.autowrite, vim.o.autowriteall = true, false, false
        end

        -- Startup rechecks the layout against buffer options before protection.
        return {
            fn(function(buf)
                local value = vim.bo[buf].bufhidden
                return value == "hide" and hidden[buf] or value
            end),
        }
    end, debug.traceback)

    table.remove(buffer_protectors)
    local action_ok = ok and result[1] ~= false
    local action_err = ok and result[2] or result
    local cleanup_errors = {}

    for buf, value in pairs(hidden) do
        if vim.api.nvim_buf_is_valid(buf) then
            local restored, err =
                pcall(vim.api.nvim_set_option_value, "bufhidden", value, { buf = buf })
            if not restored then
                table.insert(cleanup_errors, tostring(err))
            end
        end
    end

    for name, value in pairs(options) do
        local restored, err = pcall(vim.api.nvim_set_option_value, name, value, {})
        if not restored then
            table.insert(cleanup_errors, tostring(err))
        end
    end

    if #cleanup_errors > 0 then
        local action_message = action_ok and "" or tostring(action_err) .. "; "
        return false,
            action_message .. "option cleanup failed: " .. table.concat(cleanup_errors, "; ")
    end

    if not action_ok then
        return false, tostring(action_err or "editor action failed")
    end

    return true, result[1]
end

function M.protected(fn)
    return preserve_buffers(function()
        return transient_call(fn)
    end)
end

function M.only_window(win)
    local tab = vim.api.nvim_get_current_tabpage()
    return preserve_buffers(function()
        return transient_call(function()
            local number = vim.fn.win_id2win(win)
            if vim.api.nvim_get_current_tabpage() ~= tab or number == 0 then
                return false, "target window is no longer in the current tab"
            end
            local command = win == vim.api.nvim_get_current_win() and {} or { count = number }
            return pcall(vim.cmd.only, command)
        end)
    end, true)
end

-- Startup preflight/no-op paths must not suspend or recreate plugin UI. Only
-- actual editor transitions use the transient-owner protocol in protected().
function M.preserve_startup(fn)
    return preserve_buffers(fn)
end

local function close_window(win)
    protect_buffers()
    local valid, is_valid = pcall(vim.api.nvim_win_is_valid, win)
    if not valid or not is_valid then
        return true
    end

    local closed, err = pcall(vim.api.nvim_win_close, win, false)
    if not closed then
        return false, tostring(err)
    end

    return true
end

function M.hide()
    -- Close views, not buffers. No bang: errors must not force-discard data.
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local valid, config = pcall(vim.api.nvim_win_get_config, win)
        if
            valid
            and (config.relative ~= "" or config.external)
            and not is_session_excluded_window(win, vim.api.nvim_win_get_buf(win))
        then
            local closed, err = close_window(win)
            if not closed then
                error(err)
            end
        end
    end

    protect_buffers()
    local tabs_closed, tabs_err = pcall(vim.cmd, "silent tabonly")
    if not tabs_closed then
        error(tostring(tabs_err))
    end

    -- Tab teardown can queue plugin callbacks that still refer to the buffers
    -- being hidden. Let those callbacks observe the live buffers before the
    -- caller performs any destructive unload step.
    local drained, drain_err = pcall(vim.wait, 0)
    if not drained then
        error(tostring(drain_err))
    end

    -- BufWinLeave is too late to change a pending wipe. Refresh protection
    -- after the callback drain, before closing any newly created views.
    protect_buffers()
    local current_tab = vim.api.nvim_get_current_tabpage()
    local keep
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(current_tab)) do
        local config = vim.api.nvim_win_get_config(win)
        if
            config.relative == ""
            and not config.external
            and not is_session_excluded_window(win, vim.api.nvim_win_get_buf(win))
        then
            keep = win
            break
        end
    end

    if keep then
        vim.api.nvim_set_current_win(keep)
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(current_tab)) do
            if
                win ~= keep
                and not is_session_excluded_window(win, vim.api.nvim_win_get_buf(win))
            then
                local closed, err = close_window(win)
                if not closed then
                    error(err)
                end
            end
        end
    end

    if not parking or not vim.api.nvim_buf_is_valid(parking) then
        parking = vim.api.nvim_create_buf(false, true)
    end

    protect_buffers()
    local parked, park_err = pcall(vim.api.nvim_win_set_buf, 0, parking)
    if not parked then
        error(tostring(park_err))
    end

    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if not is_session_excluded_buffer(buf) then
            vim.bo[buf].buflisted = false
        end
    end
end

local function is_clean_empty_buffer(buf)
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
        return false
    end

    if vim.bo[buf].modified or vim.api.nvim_buf_get_name(buf) ~= "" then
        return false
    end

    return vim.api.nvim_buf_line_count(buf) == 1
        and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
end

local function remove_restore_placeholder(buf, diagnostics)
    if
        M.is_transient_buffer(buf)
        or not is_clean_empty_buffer(buf)
        or #vim.fn.win_findbuf(buf) > 0
    then
        return
    end

    local removed, remove_err = pcall(vim.api.nvim_buf_delete, buf, {})
    if not removed then
        table.insert(
            diagnostics,
            "failed to remove temporary restore buffer: " .. tostring(remove_err)
        )
    end
end

local function empty_impl(cwd, options)
    M.hide()
    command("cd", cwd)

    local empty
    if options and options.reuse_clean and is_clean_empty_buffer(parking) then
        empty = parking
        if vim.bo[empty].buftype == "nofile" then
            vim.bo[empty].buftype = ""
        end
        vim.bo[empty].bufhidden = "hide"
        vim.bo[empty].buflisted = true
    else
        empty = vim.api.nvim_create_buf(true, false)
    end

    local changed, change_err = pcall(vim.api.nvim_win_set_buf, 0, empty)
    if not changed then
        pcall(vim.api.nvim_buf_delete, empty, { force = true })
        error(tostring(change_err))
    end
    tab_name.set(0)
    vim.v.this_session = ""
end

function M.empty(cwd, options)
    local emptied, err = transient_call(function()
        return empty_impl(cwd, options)
    end)
    if emptied == false and err then
        error(err)
    end
    return emptied
end

local function layout(node, windows, win, mapping)
    local valid, is_valid = pcall(vim.api.nvim_win_is_valid, win)
    if not valid or not is_valid then
        return false, "window disappeared while restoring session layout"
    end

    if node[1] == "leaf" then
        local saved = windows[node[2]]
        if not saved then
            return true
        end

        mapping[node[2]] = win
        local buffer_valid, is_buffer_valid = pcall(vim.api.nvim_buf_is_valid, saved.buf)
        if buffer_valid and is_buffer_valid then
            local changed, change_err = pcall(vim.api.nvim_win_set_buf, win, saved.buf)
            if not changed then
                return false, tostring(change_err)
            end
        end

        local called, call_err = pcall(vim.api.nvim_win_call, win, function()
            if saved.cwd then
                command("lcd", saved.cwd)
            end

            vim.fn.winrestview(saved.view)
        end)
        if not called then
            return false, tostring(call_err)
        end

        return true
    end

    local children, handles = node[2], { win }

    for i = 2, #children do
        local focused, focus_err = pcall(vim.api.nvim_set_current_win, handles[i - 1])
        if not focused then
            return false, tostring(focus_err)
        end

        local split, split_err =
            pcall(vim.cmd, node[1] == "row" and "rightbelow vsplit" or "rightbelow split")
        if not split then
            return false, tostring(split_err)
        end
        handles[i] = vim.api.nvim_get_current_win()
    end

    for i, child in ipairs(children) do
        local restored, restore_err = layout(child, windows, handles[i], mapping)
        if not restored then
            return false, restore_err
        end
    end

    return true
end

local function restore_impl(view, rollback)
    M.hide()
    command("cd", view.cwd)

    local selected
    local restored_tabs = {}
    local diagnostics = {}
    local tabs = {}
    for _, tab in ipairs(view.tabs) do
        if tab.layout then
            tabs[#tabs + 1] = tab
        end
    end

    for index, tab in ipairs(tabs) do
        local restore_placeholder
        if index > 1 then
            vim.cmd("tabnew")
            restore_placeholder = vim.api.nvim_get_current_buf()
        end

        -- New tabs inherit the previous window's local cwd. Clear inherited
        -- scopes before applying this tab's own saved scopes.
        command("cd", view.cwd)
        if tab.cwd then
            command("tcd", tab.cwd)
        end
        tab_name.set(0, tab.name)

        local mapping = {}
        local laid_out, layout_err =
            layout(tab.layout, tab.windows, vim.api.nvim_get_current_win(), mapping)
        if not laid_out then
            error(layout_err)
        end

        local restored_tab = { id = vim.api.nvim_get_current_tabpage(), windows = {} }
        restored_tabs[#restored_tabs + 1] = restored_tab
        for old, win in pairs(mapping) do
            restored_tab.windows[#restored_tab.windows + 1] = {
                id = old,
                win = win,
                saved = tab.windows[old],
            }
        end

        for _, float in ipairs(tab.floats) do
            local buffer_valid, is_buffer_valid = pcall(vim.api.nvim_buf_is_valid, float.saved.buf)
            if buffer_valid and is_buffer_valid then
                local config = vim.deepcopy(float.config)
                if config.relative == "win" then
                    config.win = mapping[config.win] or vim.api.nvim_get_current_win()
                end

                local opened, win = pcall(vim.api.nvim_open_win, float.saved.buf, false, config)
                if not opened then
                    error(tostring(win))
                end
                mapping[float.id] = win
                local called, call_err = pcall(vim.api.nvim_win_call, win, function()
                    if float.saved.cwd then
                        command("lcd", float.saved.cwd)
                    end

                    vim.fn.winrestview(float.saved.view)
                end)
                if not called then
                    error(tostring(call_err))
                end
            end
        end

        remove_restore_placeholder(restore_placeholder, diagnostics)

        if mapping[tab.current] then
            local focused, focus_err = pcall(vim.api.nvim_set_current_win, mapping[tab.current])
            if not focused then
                error(tostring(focus_err))
            end
        end

        if tab.id == view.current then
            selected = vim.api.nvim_get_current_win()
        end
    end

    -- Build every tab before applying dimensions: with showtabline=1, sizing
    -- the first tab while it is alone gives the hidden tabline's row to
    -- cmdheight. Repeated captures/restores would keep accumulating that row.
    for _, tab in ipairs(restored_tabs) do
        -- Resize in the owning tab so Neovim uses its command/status-line space.
        local focused, focus_err = pcall(vim.api.nvim_set_current_tabpage, tab.id)
        if not focused then
            error(tostring(focus_err))
        end

        for _, window in ipairs(tab.windows) do
            local width_ok, width_err =
                pcall(vim.api.nvim_win_set_width, window.win, window.saved.width)
            if not width_ok then
                table.insert(
                    diagnostics,
                    string.format(
                        "failed to restore window %s width: %s",
                        window.id,
                        tostring(width_err)
                    )
                )
            end

            local height_ok, height_err =
                pcall(vim.api.nvim_win_set_height, window.win, window.saved.height)
            if not height_ok then
                table.insert(
                    diagnostics,
                    string.format(
                        "failed to restore window %s height: %s",
                        window.id,
                        tostring(height_err)
                    )
                )
            end
        end
    end

    for buf, listed in pairs(view.listing) do
        if vim.api.nvim_buf_is_valid(buf) and (rollback or view.buffers[buf]) then
            vim.bo[buf].buflisted = listed
        end
    end

    if selected then
        local focused, focus_err = pcall(vim.api.nvim_set_current_win, selected)
        if not focused then
            error(tostring(focus_err))
        end
    end

    vim.v.this_session = view.this_session

    return diagnostics
end

function M.restore(view, rollback)
    local restored, err = transient_call(function()
        return restore_impl(view, rollback)
    end)
    if restored == false and err then
        error(err)
    end
    return restored
end

-- Source a persisted snapshot selected by the lifecycle/storage layers.
-- The editor adapter intentionally does not resolve or validate session IDs.
M.snapshot = legacy_snapshot
M.load = legacy_load
M._legacy_snapshot = legacy_snapshot
M._legacy_load = legacy_load

local function leave_terminal_mode()
    if vim.api.nvim_get_mode().mode ~= "t" then
        return true
    end

    local normal_mode_keys = vim.api.nvim_replace_termcodes("<C-\\><C-N>", true, false, true)
    local feed_ok, feed_error = pcall(vim.api.nvim_feedkeys, normal_mode_keys, "nx", false)
    if not feed_ok then
        return false, "failed to leave terminal mode: " .. tostring(feed_error)
    end

    if vim.api.nvim_get_mode().mode == "t" then
        return false, "failed to leave terminal mode"
    end

    return true
end

function M.source_snapshot(snapshot_path, content)
    if type(content) ~= "string" then
        return false, "secure session snapshot content is required"
    end

    protect_buffers()
    local terminal_mode_left, terminal_error = leave_terminal_mode()
    if not terminal_mode_left then
        return false, terminal_error
    end

    -- :mksession remembers the empty starting buffer for cleanup. Autocommands
    -- or bufhidden=wipe may remove it first; guard only that generated cleanup
    -- so E517 cannot abort the rest of the snapshot. Do not rewrite stored data
    -- or suppress other Vimscript errors.
    content = content:gsub("(\nif exists%('s:wipebuf'%) && )", "%1bufexists(s:wipebuf) && ")

    -- Storage reads the snapshot through its descriptor-relative, no-follow
    -- boundary. Execute the validated content in memory; :source would reopen
    -- a pathname and reintroduce the leaf-replacement race.
    local module = get_ui2()
    local ui2_active = false
    if module and type(module.check_targets) == "function" then
        for _, win in pairs(module.wins or {}) do
            if vim.api.nvim_win_is_valid(win) then
                ui2_active = true
                break
            end
        end
    end

    local sourced, source_err = pcall(vim.api.nvim_exec, content, false)
    -- Generated :only/:tabonly commands can close editor-owned UI2 floats.
    -- Reconcile their targets even when snapshot execution fails, before rollback.
    local refreshed, refresh_err = true, nil
    if ui2_active then
        refreshed, refresh_err = pcall(module.check_targets)
    end
    if not sourced then
        error(tostring(source_err) .. (refreshed and "" or "; UI2: " .. tostring(refresh_err)))
    end
    if not refreshed then
        error("failed to restore UI2 targets: " .. tostring(refresh_err))
    end
    vim.v.this_session = snapshot_path
    return true
end

local function open_descriptor_path(fd)
    for _, prefix in ipairs({ "/proc/self/fd", "/dev/fd" }) do
        local candidate = prefix .. "/" .. tostring(fd)
        local stat = vim.uv.fs_stat(candidate)
        if stat and stat.type == "file" then
            return candidate
        end
    end
    return nil
end

local function float_for_snapshot(win, saved)
    -- Neovim skips floats in :mksession. Keep the actual window alive so its
    -- buffer, folds, local options and plugin state survive the projection.
    vim.api.nvim_win_set_config(win, {
        relative = "editor",
        width = saved.width,
        height = saved.height,
        row = 0,
        col = 0,
        hide = true,
    })
end

local function restore_snapshot_splits(node, slot, scratch)
    local api = vim.api
    if node[1] == "leaf" then
        api.nvim_win_set_config(node[2], { win = slot, split = "right", hide = false })
        api.nvim_win_close(slot, false)
        return
    end
    local slots = { slot }
    for index = 2, #node[2] do
        slots[index] = api.nvim_open_win(scratch, false, {
            win = slots[index - 1],
            split = node[1] == "row" and "right" or "below",
        })
    end
    for index, child in ipairs(node[2]) do
        restore_snapshot_splits(child, slots[index], scratch)
    end
end

local function write_filtered_snapshot(write)
    local api = vim.api
    local is_managed = require("sess.terminal.views").is_managed
    local managed = vim.tbl_filter(is_managed, api.nvim_list_bufs())
    if #managed == 0 then
        return write()
    end

    local original = M.capture()
    local focus = api.nvim_get_current_win()
    local projections, anchor, projected_focus = {}, nil, nil
    for index, tab in ipairs(original.tabs) do
        local excluded, kept = {}, nil
        for _, win in ipairs(api.nvim_tabpage_list_wins(tab.id)) do
            local saved = tab.windows[win]
            if saved then
                if is_managed(saved.buf) then
                    excluded[#excluded + 1] = win
                else
                    kept = kept or win
                end
            end
        end
        anchor = anchor or kept
        if tab.id == original.current then
            projected_focus = kept
        end
        if #excluded > 0 then
            projections[#projections + 1] = {
                excluded = excluded,
                kept = kept,
                tab = tab,
                index = index,
            }
        end
    end

    local eventignore = vim.o.eventignore
    vim.o.eventignore = "all"
    local ok, err = preserve_buffers(function()
        local scratch, fallback, listed = nil, nil, {}
        local wrote, result, write_err = pcall(function()
            for _, buf in ipairs(managed) do
                listed[buf] = vim.bo[buf].buflisted
                vim.bo[buf].buflisted = false
            end
            if #projections > 0 then
                scratch = api.nvim_create_buf(false, false)
                if not anchor then
                    fallback = api.nvim_open_win(scratch, true, { split = "right" })
                    anchor = fallback
                end
            end
            for _, entry in ipairs(projections) do
                local tab = entry.tab
                if entry.kept then
                    if vim.list_contains(entry.excluded, tab.current) then
                        api.nvim_set_current_win(entry.kept)
                    end
                    entry.changed = true
                    for _, win in ipairs(entry.excluded) do
                        float_for_snapshot(win, tab.windows[win])
                    end
                elseif not fallback or api.nvim_win_get_tabpage(fallback) ~= tab.id then
                    local number = api.nvim_tabpage_get_number(tab.id)
                    entry.vars = vim.fn.gettabvar(number, "")
                    entry.slot = api.nvim_open_win(scratch, false, {
                        win = entry.excluded[1],
                        split = "right",
                    })
                    api.nvim_set_current_win(anchor)
                    for _, win in ipairs(entry.excluded) do
                        api.nvim_win_set_config(win, { win = anchor, split = "right" })
                        float_for_snapshot(win, tab.windows[win])
                    end
                    for _, float in ipairs(tab.floats) do
                        api.nvim_win_set_config(float.id, { win = anchor, split = "right" })
                        entry.moved_floats = entry.moved_floats or {}
                        entry.moved_floats[#entry.moved_floats + 1] = float
                        float_for_snapshot(float.id, float.saved)
                    end
                    api.nvim_win_close(entry.slot, false)
                    entry.slot, entry.closed = nil, true
                else
                    entry.kept, entry.changed = fallback, true
                    api.nvim_set_current_win(fallback)
                    for _, win in ipairs(entry.excluded) do
                        float_for_snapshot(win, tab.windows[win])
                    end
                end
            end
            api.nvim_set_current_win(
                api.nvim_win_get_config(focus).hide and (projected_focus or anchor) or focus
            )
            return write()
        end)

        local restore_errors = {}
        for _, entry in ipairs(projections) do
            local restored, restore_err = pcall(function()
                local tab = entry.tab
                local slot = entry.slot
                if entry.closed then
                    vim.cmd("tab sbuffer " .. scratch)
                    vim.cmd.tabmove(entry.index - 1)
                    slot = api.nvim_get_current_win()
                    command("cd", original.cwd)
                    if tab.cwd then
                        command("tcd", tab.cwd)
                    end
                    for name, value in pairs(entry.vars) do
                        api.nvim_tabpage_set_var(0, name, value)
                    end
                elseif entry.changed then
                    slot = entry.kept == fallback and fallback
                        or api.nvim_open_win(scratch, false, { win = entry.kept, split = "right" })
                end
                if not slot then
                    return
                end
                api.nvim_set_current_win(slot)
                -- Rebuild the split tree around a scratch window using the
                -- original handles for the leaves.
                for win, saved in pairs(tab.windows) do
                    if api.nvim_win_get_config(win).relative == "" then
                        float_for_snapshot(win, saved)
                    end
                end
                restore_snapshot_splits(tab.layout, slot, scratch)
                for _, float in ipairs(entry.moved_floats or {}) do
                    api.nvim_win_set_config(float.id, {
                        win = next(tab.windows),
                        split = "right",
                        hide = false,
                    })
                    api.nvim_win_set_config(float.id, float.config)
                end
                for win, saved in pairs(tab.windows) do
                    api.nvim_win_set_width(win, saved.width)
                    api.nvim_win_set_height(win, saved.height)
                    api.nvim_win_call(win, function()
                        vim.fn.winrestview(saved.view)
                    end)
                end
                api.nvim_set_current_win(tab.current)
            end)
            if not restored then
                restore_errors[#restore_errors + 1] = tostring(restore_err)
            end
        end
        for buf, was_listed in pairs(listed) do
            vim.bo[buf].buflisted = was_listed
        end
        api.nvim_set_current_win(focus)
        if scratch and #vim.fn.win_findbuf(scratch) == 0 then
            api.nvim_buf_delete(scratch, {})
        end
        if #restore_errors > 0 then
            return false,
                "could not restore live editor after writing the session snapshot: "
                    .. table.concat(restore_errors, "; ")
        end
        if not wrote then
            return false, tostring(result)
        end
        return result, write_err
    end)
    vim.o.eventignore = eventignore
    return ok, not ok and err or nil
end

local terminal_focus_prefix = '" sess-terminal-focus '

function M.snapshot_terminal_focus(content)
    local id, position =
        content:match("\n" .. vim.pesc(terminal_focus_prefix) .. "([0-9a-f]+) (%d+)\r?\n")
    if not id or #id ~= 32 or #position > 10 then
        return
    end
    local tab = tonumber(position)
    if tab > 0 then
        return { id = id, tab = tab }
    end
end

local function write_snapshot_metadata(destination, terminal_focus)
    local tabs = vim.opt.sessionoptions:get()
    local tabpages = vim.tbl_contains(tabs, "tabpages") and vim.api.nvim_list_tabpages()
        or { vim.api.nvim_get_current_tabpage() }
    local lines = {}
    for number, tab in ipairs(tabpages) do
        local name = tab_name.get(tab)
        if name then
            -- The tab number and variable are fixed metadata. Serialize user
            -- text as a single-quoted Vimscript value before appending it.
            lines[#lines + 1] = ("call settabvar(%d, '%s', %s)"):format(
                number,
                tab_name.variable,
                vim.fn.string(name)
            )
        end
    end
    if terminal_focus then
        lines[#lines + 1] = terminal_focus
    end
    if #lines == 0 then
        return true
    end

    -- Restore names before the optional companion script and SessionLoadPost
    -- can observe or reorder the tabs. The destination is still temporary.
    local ok, result = pcall(function()
        local snapshot = vim.fn.readfile(destination)
        local index
        for i, line in ipairs(snapshot) do
            if line:match("^let s:sx = ") or line == "doautoall SessionLoadPost" then
                index = i
                break
            end
        end
        if not index then
            error("Neovim session footer is missing")
        end
        for i = #lines, 1, -1 do
            table.insert(snapshot, index, lines[i])
        end
        return vim.fn.writefile(snapshot, destination)
    end)
    if not ok or result ~= 0 then
        return false, "failed to write metadata to session snapshot: " .. tostring(result)
    end
    return true
end

-- Write a snapshot to the caller-provided temporary path. Storage owns the
-- replacement policy and supplies this path. When a descriptor is supplied,
-- pass the descriptor itself to :mksession so Vim cannot redirect the write
-- by replacing the temporary pathname.
function M.write_snapshot(snapshot_path, legacy_item, fd)
    if M.snapshot ~= legacy_snapshot then
        return transient_call(function()
            return M.snapshot(legacy_item)
        end)
    end

    local destination = snapshot_path
    if fd then
        destination = open_descriptor_path(fd)
        if not destination then
            return false, "secure snapshot descriptor path is unavailable"
        end
    end

    return transient_call(function()
        local terminal_focus
        local id = legacy_item
            and terminal_views.focus_identity(vim.api.nvim_get_current_buf(), legacy_item.id)
        if id then
            local tab = vim.tbl_contains(vim.opt.sessionoptions:get(), "tabpages")
                    and vim.fn.tabpagenr()
                or 1
            terminal_focus = (terminal_focus_prefix .. "%s %d"):format(id, tab)
        end
        return write_filtered_snapshot(function()
            local ok, err = pcall(vim.cmd, {
                cmd = "mksession",
                bang = true,
                args = { destination },
                magic = { file = false, bar = false },
            })
            if not ok then
                return false, tostring(err)
            end
            return write_snapshot_metadata(destination, terminal_focus)
        end)
    end)
end

-- Reuse an existing window. Open a tab only if requested and no window shows the buffer.
function M.focus_buffer(bufnr, preferred_winid, open_tab)
    local valid, is_valid = pcall(vim.api.nvim_buf_is_valid, bufnr)
    if not valid or not is_valid then
        return false, "buffer is unavailable"
    end

    local function contains(win)
        local ok, value = pcall(vim.api.nvim_win_get_buf, win)
        return ok and (value == bufnr or terminal_views.live_buffer(value) == bufnr)
    end

    local function focus(win)
        local ok, err = pcall(vim.api.nvim_set_current_win, win)
        if not ok then
            return false, tostring(err)
        end
        if not contains(win) then
            return false, "agent window is no longer available"
        end
        local shown = vim.api.nvim_win_get_buf(win)
        if shown ~= bufnr then
            local called, resumed, resume_err = pcall(terminal_views.resume_history, win, shown)
            if not called or not resumed then
                return false, called and resume_err or tostring(resumed)
            end
        end
        return true, win
    end

    if preferred_winid then
        local ok, win_valid = pcall(vim.api.nvim_win_is_valid, preferred_winid)
        if ok and win_valid and contains(preferred_winid) then
            return focus(preferred_winid)
        end
    end

    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
            if contains(win) then
                local switched, switch_err = pcall(vim.api.nvim_set_current_tabpage, tab)
                if not switched then
                    return false, tostring(switch_err)
                end
                return focus(win)
            end
        end
    end

    if open_tab then
        local ok, err = pcall(vim.cmd, "tab sbuffer " .. bufnr)
        if not ok then
            return false, tostring(err)
        end
        local win = vim.api.nvim_get_current_win()
        if contains(win) then
            return true, win
        end
    end
    return false, "agent target is unavailable"
end

return M
