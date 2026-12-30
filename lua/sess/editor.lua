local M = {}

local tab_name = require("sess.tab_name")
local terminal_views = require("sess.terminal.views")
local view_tab = require("sess.view_tab")

local parking
local buffer_protectors = {}
local editing_windows = {}
local sidebars = {}
local sidebar_layout

local function resolve_tab(tab)
    return (tab == nil or tab == 0) and vim.api.nvim_get_current_tabpage() or tab
end

-- A repurposed window is no longer ours, even if it still has the same ID.
function M.sidebar_window(tab)
    tab = resolve_tab(tab)
    local sidebar = sidebars[tab]
    if
        not sidebar
        or not vim.api.nvim_win_is_valid(sidebar.win)
        or vim.api.nvim_win_get_tabpage(sidebar.win) ~= tab
        or vim.api.nvim_win_get_buf(sidebar.win) ~= sidebar.buf
    then
        return
    end
    local config = vim.api.nvim_win_get_config(sidebar.win)
    if config.relative == "" and not config.external then
        return sidebar.win
    end
end

function M.is_sidebar_window(win)
    return type(win) == "number"
        and vim.api.nvim_win_is_valid(win)
        and M.sidebar_window(vim.api.nvim_win_get_tabpage(win)) == win
end

function M.set_sidebar_window(tab, win, buf)
    sidebars[resolve_tab(tab)] = win and { win = win, buf = buf } or nil
end

function M.set_sidebar_layout(owner)
    sidebar_layout = owner
end

-- Explicit layout construction can prepare a panel while refresh is suspended.
function M.prepare_sidebar(tab, width)
    if not sidebar_layout then
        return true
    end
    local called, ok, err = pcall(sidebar_layout.prepare, resolve_tab(tab), width)
    if not called or ok == false then
        return false, (called and err) or ok or "sidebar preparation failed"
    end
    return true
end

local function protect_buffers()
    for _, protect in ipairs(buffer_protectors) do
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            protect(buf)
        end
    end
end

-- Transient UI owners may dismiss temporary windows while the editor changes
-- layouts. Persistent surfaces can use the same boundary to pause refreshes.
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
    for _, sidebar in pairs(sidebars) do
        if sidebar.buf == buf then
            return true
        end
    end
    return M.is_ui2_buffer(buf) or M.is_transient_buffer(buf) or is_transient_only_buffer(buf)
end

local function is_session_excluded_window(win)
    return M.is_sidebar_window(win) or M.is_ui2_window(win) or M.is_transient_window(win)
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
    return config.relative == "" and not config.external and not is_session_excluded_window(win)
end

local function matches_editing_root(win, tab, panel)
    return is_editing_window(win, tab) and M.sidebar_window(tab) == panel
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
        for tab in pairs(sidebars) do
            if not vim.api.nvim_tabpage_is_valid(tab) then
                sidebars[tab] = nil
            end
        end
    end,
})

function M.editing_cwd()
    local win = M.editing_window()
    return win and vim.fn.getcwd(win, 0) or vim.fn.getcwd(-1, 0)
end

local function prune_layout(node)
    if type(node) ~= "table" then
        return nil
    end

    if node[1] == "leaf" then
        if is_session_excluded_window(node[2]) then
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

-- Axis spans include any separators *inside* the subtree. Separators between
-- siblings are not part of their weights.
local function span(node, axis, measure_leaf)
    if node[1] == "leaf" then
        return measure_leaf(node[2], axis)
    end
    local first, last, edge
    for _, child in ipairs(node[2]) do
        local start, finish, win = span(child, axis, measure_leaf)
        first = math.min(first or start, start)
        if not last or finish > last then
            last, edge = finish, win
        end
    end
    return first, last, edge
end

local function geometry(win, axis)
    local start = vim.api.nvim_win_get_position(win)[axis]
    local size = axis == 2 and vim.api.nvim_win_get_width(win) or vim.api.nvim_win_get_height(win)
    return start, start + size, win
end

-- Fold both axes over the pruned tree so the sidebar does not contribute to
-- the proportions and each split leaf is measured only once.
local function capture_weights(node, windows)
    if node[1] == "leaf" then
        local win = node[2]
        local pos = vim.api.nvim_win_get_position(win)
        local saved = windows[win]
        return pos[1], pos[2], pos[1] + saved.height, pos[2] + saved.width
    end

    local horizontal = node[1] == "row"
    local weights = {}
    local top, left, bottom, right
    for i, child in ipairs(node[2]) do
        local child_top, child_left, child_bottom, child_right = capture_weights(child, windows)
        local size = horizontal and child_right - child_left or child_bottom - child_top
        weights[i] = math.max(1, size)
        top = math.min(top or child_top, child_top)
        left = math.min(left or child_left, child_left)
        bottom = math.max(bottom or child_bottom, child_bottom)
        right = math.max(right or child_right, child_right)
    end
    node[3] = weights
    return top, left, bottom, right
end

-- Capture live buffer identities, not their contents. Unnamed/terminal buffer
-- identities only survive within this process.
function M.capture()
    local view = {
        tabs = {},
        buffers = {},
        listing = {},
        current = vim.api.nvim_get_current_tabpage(),
        sidebar_focused = M.is_sidebar_window(vim.api.nvim_get_current_win()),
        cwd = vim.fn.getcwd(-1, -1),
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
        local panel = M.sidebar_window(tab)
        local entry = {
            layout = prune_layout(vim.fn.winlayout(index)),
            windows = {},
            floats = {},
            current = vim.api.nvim_tabpage_get_win(tab),
            name = tab_name.get(tab),
            sidebar_width = panel and vim.api.nvim_win_get_width(panel),
        }

        entry.cwd = vim.fn.haslocaldir(-1, index) == 1 and vim.fn.getcwd(-1, index) or nil

        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
            local config = vim.api.nvim_win_get_config(win)
            local buf = vim.api.nvim_win_get_buf(win)
            if not is_session_excluded_window(win) then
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
                        winfixbuf = vim.wo[win].winfixbuf,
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
            if entry.layout[1] ~= "leaf" then
                capture_weights(entry.layout, entry.windows)
            end
            table.insert(view.tabs, entry)
        end
    end

    return view
end

M.view_tab_editing_window = view_tab.editing_window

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
        if not M.is_ui2_window(win) and not M.is_sidebar_window(win) then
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
    local win = M.editing_window()
    if not win then
        return false
    end
    local current = vim.api.nvim_win_get_buf(win)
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
            not is_session_excluded_buffer(buf)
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
-- including plugin buffers with bufhidden=wipe/delete/unload. User callbacks
-- can still destroy state or override lifetime options mid-transition.
local function preserve_buffers(fn, keep_split_options)
    local options = keep_split_options and {}
        or { hidden = vim.o.hidden, autowrite = vim.o.autowrite, autowriteall = vim.o.autowriteall }
    local hidden = {}
    local function protect_buffer(buf)
        if not vim.api.nvim_buf_is_valid(buf) then
            return
        end
        local bufhidden = vim.bo[buf].bufhidden
        if bufhidden == "hide" or is_session_excluded_buffer(buf) then
            return
        end
        -- Keep native window-close checks for ordinary file buffers.
        if keep_split_options and bufhidden == "" and vim.bo[buf].buftype == "" then
            return
        end
        if hidden[buf] == nil then
            hidden[buf] = bufhidden
        end
        vim.bo[buf].bufhidden = "hide"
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

local function is_clean_empty_buffer(buf)
    return buf
        and vim.api.nvim_buf_is_valid(buf)
        and not vim.bo[buf].modified
        and vim.api.nvim_buf_get_name(buf) == ""
        and vim.api.nvim_buf_line_count(buf) == 1
        and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
end

local function shows_restore_placeholder(win, buf)
    return vim.api.nvim_win_get_buf(win) == buf and is_clean_empty_buffer(buf)
end

local function close_editing_area(tab, keep, keep_going)
    local first_err
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if win ~= keep and not is_session_excluded_window(win) then
            local closed, err = close_window(win)
            if not closed then
                if not keep_going then
                    error(err)
                end
                first_err = first_err or err
            end
        end
    end
    return first_err == nil, first_err
end

function M.only_window(win)
    local tab = vim.api.nvim_get_current_tabpage()
    return preserve_buffers(function()
        return transient_call(function()
            if not is_editing_window(win, tab) or vim.api.nvim_get_current_tabpage() ~= tab then
                return false, "target editing window is no longer in the current tab"
            end
            vim.api.nvim_set_current_win(win)
            return close_editing_area(tab, win, true)
        end)
    end, true)
end

function M.hide(drain_callbacks, tab)
    tab = resolve_tab(tab)
    local panel = M.sidebar_window(tab)
    local keep = M.editing_window(tab)
    if not keep then
        error("no editing window available for layout replacement")
    end
    local function verify_root(parked)
        if not matches_editing_root(keep, tab, panel) then
            error("editing root or sidebar changed during layout replacement")
        end
        if parked and not shows_restore_placeholder(keep, parked) then
            error("editing root buffer changed during layout replacement")
        end
    end
    vim.api.nvim_set_current_win(keep)
    verify_root()

    -- The root window is reused for a different view. Do not copy its old
    -- buffer lock to the parking buffer or to splits created from the root.
    if not is_clean_empty_buffer(parking) then
        parking = vim.api.nvim_create_buf(false, true)
    end
    protect_buffers()
    vim.wo[keep].winfixbuf = false
    local parked = parking
    vim.api.nvim_win_set_buf(keep, parked)
    verify_root(parked)

    for _, other in ipairs(vim.api.nvim_list_tabpages()) do
        if other ~= tab and vim.api.nvim_tabpage_is_valid(other) then
            protect_buffers()
            verify_root(parked)
            vim.cmd({
                cmd = "tabclose",
                range = { vim.api.nvim_tabpage_get_number(other) },
                mods = { silent = true },
            })
            verify_root(parked)
        end
    end

    if drain_callbacks ~= false then
        -- Let queued callbacks observe live buffers before destructive teardown.
        -- A reversible switch need not synchronously drain pending job events.
        vim.wait(0)
        verify_root(parked)
    end
    close_editing_area(tab, keep)
    verify_root(parked)

    vim.api.nvim_set_current_win(keep)
    verify_root(parked)

    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if not is_session_excluded_buffer(buf) then
            vim.bo[buf].buflisted = false
        end
    end
    verify_root(parked)
    return tab, keep, panel, parked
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
    local tab, root, panel, parked = M.hide(options and options.drain_callbacks == true or false)
    local function verify_root()
        if
            not matches_editing_root(root, tab, panel)
            or not shows_restore_placeholder(root, parked)
        then
            error("editing root or sidebar changed while opening an empty layout")
        end
    end
    command("cd", cwd)
    verify_root()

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

    local changed, change_err = pcall(function()
        verify_root()
        vim.api.nvim_win_set_buf(root, empty)
    end)
    if not changed then
        if is_clean_empty_buffer(empty) and #vim.fn.win_findbuf(empty) == 0 then
            pcall(vim.api.nvim_buf_delete, empty, {})
        end
        error(tostring(change_err))
    end
    if not matches_editing_root(root, tab, panel) or vim.api.nvim_win_get_buf(root) ~= empty then
        error("editing root or sidebar changed while opening an empty layout")
    end
    vim.api.nvim_set_current_win(root)
    tab_name.set(tab)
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

local function layout(node, tab, win)
    local valid, is_valid = pcall(vim.api.nvim_win_is_valid, win)
    if
        not valid
        or not is_valid
        or not is_editing_window(win, vim.api.nvim_get_current_tabpage())
    then
        return false, "editing window changed while restoring session layout"
    end
    if not shows_restore_placeholder(win, tab.placeholder) then
        return false, "window buffer changed while restoring session layout"
    end

    if node[1] == "leaf" then
        if tab.expected[win] then
            return false, "split reused an editing window while restoring session layout"
        end
        tab.mapping[node[2]] = win
        tab.expected[win] = tab.placeholder
        tab.leaves[#tab.leaves + 1] = node[2]
        return true
    end

    local children, handles = node[2], { win }

    for i = 2, #children do
        local focused, focus_err = pcall(vim.api.nvim_set_current_win, handles[i - 1])
        if not focused then
            return false, tostring(focus_err)
        end
        if
            vim.api.nvim_get_current_win() ~= handles[i - 1]
            or not shows_restore_placeholder(handles[i - 1], tab.placeholder)
        then
            return false, "editing window changed while restoring session layout"
        end

        local split, split_err =
            pcall(vim.cmd, node[1] == "row" and "rightbelow vsplit" or "rightbelow split")
        if not split then
            return false, tostring(split_err)
        end
        handles[i] = vim.api.nvim_get_current_win()
    end

    for i, child in ipairs(children) do
        local restored, restore_err = layout(child, tab, handles[i])
        if not restored then
            return false, restore_err
        end
    end

    return true
end

local function minimum_size(node, min_width, min_height)
    if node[1] == "leaf" then
        return min_width, min_height
    end
    local row = node[1] == "row"
    local width, height = 0, 0
    for i, child in ipairs(node[2]) do
        local w, h = minimum_size(child, min_width, min_height)
        local separator = i > 1 and 1 or 0
        if row then
            width = width + w + separator
            height = math.max(height, h)
        else
            width = math.max(width, w)
            height = height + h + separator
        end
    end
    return width, height
end

-- Live views and disk records share a split tree format. A logically open
-- sidebar gets as much of its preferred width as each incoming layout allows.
function M.check_layout(tabs)
    local preferred = sidebar_layout and sidebar_layout.preferred_width()
    local tabline = (vim.o.showtabline == 2 or (vim.o.showtabline == 1 and #tabs > 1)) and 1 or 0
    local min_width, min_height = math.max(1, vim.o.winminwidth), math.max(1, vim.o.winminheight)
    if vim.go.winbar ~= "" then
        min_height = min_height + 1
    end
    local widths = {}
    for index, tab in ipairs(tabs) do
        if not tab.layout then
            return false, "session tab " .. index .. " has no editing layout"
        end
        local statusline = (
            vim.o.laststatus >= 2 or (vim.o.laststatus == 1 and tab.layout[1] ~= "leaf")
        )
                and 1
            or 0
        local available_height = vim.o.lines - vim.o.cmdheight - tabline - statusline
        local available_width = vim.o.columns
        local width, height = minimum_size(tab.layout, min_width, min_height)
        if width > available_width or height > available_height then
            return false,
                ("session layout in tab %d does not fit: needs %dx%d, has %dx%d"):format(
                    index,
                    width,
                    height,
                    available_width,
                    available_height
                )
        end
        local panel_space = available_width - width - 1
        local panel_height = available_height
            - ((vim.o.laststatus == 1 and statusline == 0) and 1 or 0)
        -- Neovim counts 'winminwidth' for the sidebar when splitting the
        -- editing area, even if it allowed the sidebar to open narrower.
        if preferred and panel_space >= min_width and height <= panel_height then
            widths[index] = math.min(math.max(min_width, preferred), panel_space)
        end
    end
    return true, nil, widths
end

local function resize_layout(node, mapping)
    if node[1] == "leaf" then
        return
    end
    local row = node[1] == "row"
    local children, weights = node[2], node[3]
    local function size(child)
        return span(child, row and 2 or 1, function(leaf, axis)
            return geometry(mapping[leaf], axis)
        end)
    end
    local available, total = 0, 0
    for i, child in ipairs(children) do
        local first, last = size(child)
        available, total = available + last - first, total + weights[i]
    end
    local assigned, used = 0, 0
    local move = row and vim.fn.win_move_separator or vim.fn.win_move_statusline
    -- The final child takes the remaining space without moving a boundary.
    for i = 1, #children - 1 do
        local child = children[i]
        assigned = assigned + weights[i]
        local first, last, edge = size(child)
        local target = math.floor(available * assigned / total + 0.5) - used
        local delta = target - (last - first)
        if delta ~= 0 then
            if move(edge, delta) == 0 then
                error("could not move the split boundary")
            end
            first, last = size(child)
        end
        used = used + last - first
    end
    for _, child in ipairs(children) do
        resize_layout(child, mapping)
    end
end

local function verify_snapshot_buffers(buffers)
    for buf in pairs(buffers) do
        if not vim.api.nvim_buf_is_valid(buf) then
            error("required snapshot buffer was deleted: " .. buf)
        end
    end
end

local function focus_restored(win, sidebar, focus, target)
    if
        not sidebar
        or vim.api.nvim_win_get_width(win) >= vim.o.winwidth
        or vim.wo[win].winfixwidth
    then
        return focus(target)
    end
    -- Neovim treats 'winwidth' as a preference on entry. Don't let it steal
    -- space from the fitted layout when restoring the saved focus.
    vim.wo[win].winfixwidth = true
    local ok, err = pcall(focus, target)
    if vim.api.nvim_win_is_valid(win) then
        vim.wo[win].winfixwidth = false
    end
    if not ok then
        error(err)
    end
end

local function restore_impl(view, rollback, options)
    local widths = options and options.sidebar_widths
    if not rollback and not widths then
        local fits, fit_err, planned_widths = M.check_layout(view.tabs)
        if not fits then
            error(fit_err)
        end
        widths = planned_widths
    end
    local strict_buffers = options and options.strict_buffers
    if strict_buffers then
        verify_snapshot_buffers(view.buffers)
    end

    -- A failed restore can leave one of its new tabs selected. Reuse the
    -- original host if it survived so rollback keeps its panel and focus.
    local original_host = rollback and vim.api.nvim_tabpage_is_valid(view.current) and view.current
    local host, root, panel, parked = M.hide(false, original_host or nil)
    local selected
    local restored_tabs = {}
    local diagnostics = {}
    local tabs = {}
    local selected_index
    for index, tab in ipairs(view.tabs) do
        if tab.id == view.current then
            table.insert(tabs, 1, index)
            selected_index = index
        else
            tabs[#tabs + 1] = index
        end
    end

    local function verify_panel(tab, expected)
        if M.sidebar_window(tab) ~= expected then
            error("sidebar changed during layout restore")
        end
    end

    for index, source_index in ipairs(tabs) do
        local tab = view.tabs[source_index]
        local width = (rollback and tab.sidebar_width) or (widths and widths[source_index])
        local tab_id = host
        local restore_placeholder
        if index > 1 then
            restore_placeholder = vim.api.nvim_create_buf(false, true)
            vim.cmd("tab sbuffer " .. restore_placeholder)
            tab_id = vim.api.nvim_get_current_tabpage()
            root = vim.api.nvim_get_current_win()
            if tab_id == host or vim.api.nvim_win_get_buf(root) ~= restore_placeholder then
                error("new tab changed while restoring session layout")
            end
        end
        verify_panel(host, panel)
        if vim.api.nvim_get_current_tabpage() ~= tab_id or not is_editing_window(root, tab_id) then
            error("editing root changed during layout restore")
        end
        local previous_panel = M.sidebar_window(tab_id)
        if width or previous_panel then
            local prepared, prepare_err = M.prepare_sidebar(tab_id, width or false)
            if not prepared then
                error(prepare_err)
            end
        end
        local tab_panel = M.sidebar_window(tab_id)
        if
            (width and (not tab_panel or (previous_panel and previous_panel ~= tab_panel)))
            or (not width and tab_panel)
        then
            error("sidebar changed during layout restore")
        end
        if tab_id == host then
            panel = tab_panel
        end
        if vim.api.nvim_get_current_tabpage() ~= tab_id or not is_editing_window(root, tab_id) then
            error("editing root changed during layout restore")
        end

        -- New tabs inherit the previous window's local cwd. Clear inherited
        -- scopes before applying this tab's own saved scopes.
        command("cd", view.cwd)
        if tab.cwd then
            command("tcd", tab.cwd)
        end
        tab_name.set(0, tab.name)
        verify_panel(host, panel)
        verify_panel(tab_id, tab_panel)

        local restored = {
            id = tab_id,
            panel = tab_panel,
            sidebar_width = width,
            source = tab,
            mapping = {},
            expected = {},
            leaves = {},
            placeholder = restore_placeholder or parked,
        }
        local laid_out, layout_err = layout(tab.layout, restored, root)
        if not laid_out then
            error(layout_err)
        end
        verify_panel(host, panel)
        verify_panel(tab_id, tab_panel)
        restored_tabs[#restored_tabs + 1] = restored
    end

    -- Settle the split dimensions before installing buffers, so live terminal
    -- views never see the intermediate sizes used to build the layout.
    for _, tab in ipairs(restored_tabs) do
        vim.api.nvim_set_current_tabpage(tab.id)
        verify_panel(host, panel)
        verify_panel(tab.id, tab.panel)
        local function settle_sidebar_width()
            if tab.sidebar_width and vim.api.nvim_win_get_width(tab.panel) ~= tab.sidebar_width then
                local prepared, prepare_err = M.prepare_sidebar(tab.id, tab.sidebar_width)
                if not prepared then
                    error(prepare_err)
                end
            end
        end
        settle_sidebar_width()
        local resized, resize_err = pcall(resize_layout, tab.source.layout, tab.mapping)
        if not resized then
            diagnostics[#diagnostics + 1] = "failed to restore window sizes: "
                .. tostring(resize_err)
        end
        -- Moving an editing separator can borrow space from the pane when
        -- a saved proportion hits a minimum. Reassert the planned boundary.
        verify_panel(tab.id, tab.panel)
        settle_sidebar_width()
        for _, leaf in ipairs(tab.leaves) do
            local win, saved = tab.mapping[leaf], tab.source.windows[leaf]
            if
                not is_editing_window(win, tab.id)
                or not shows_restore_placeholder(win, tab.placeholder)
            then
                error("window buffer changed while restoring session layout")
            end
            if vim.api.nvim_buf_is_valid(saved.buf) then
                vim.wo[win].winfixbuf = false
                vim.api.nvim_win_set_buf(win, saved.buf)
                if
                    not vim.api.nvim_win_is_valid(win)
                    or vim.api.nvim_win_get_buf(win) ~= saved.buf
                then
                    error("window buffer changed while restoring session layout")
                end
                tab.expected[win] = saved.buf
            elseif strict_buffers then
                error("required snapshot buffer was deleted: " .. saved.buf)
            end
        end
        for _, float in ipairs(tab.source.floats) do
            local buffer_valid, is_buffer_valid = pcall(vim.api.nvim_buf_is_valid, float.saved.buf)
            if buffer_valid and is_buffer_valid then
                local config = vim.deepcopy(float.config)
                if config.relative == "win" then
                    config.win = tab.mapping[config.win] or vim.api.nvim_get_current_win()
                end

                local opened, win = pcall(vim.api.nvim_open_win, float.saved.buf, false, config)
                if not opened then
                    error(tostring(win))
                end
                tab.mapping[float.id], tab.expected[win] = win, float.saved.buf
                local called, call_err = pcall(vim.api.nvim_win_call, win, function()
                    vim.wo[win].winfixbuf = float.saved.winfixbuf == true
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

        if tab.placeholder ~= parked then
            remove_restore_placeholder(tab.placeholder, diagnostics)
        end
        for old, saved in pairs(tab.source.windows) do
            local win = tab.mapping[old]
            vim.api.nvim_win_call(win, function()
                vim.wo[win].winfixbuf = saved.winfixbuf == true
                if saved.cwd then
                    command("lcd", saved.cwd)
                end
                vim.fn.winrestview(saved.view)
            end)
        end
        local focus = tab.mapping[tab.source.current or M.view_tab_editing_window(tab.source)]
        if focus then
            focus_restored(focus, tab.panel, vim.api.nvim_set_current_win, focus)
            if tab.source.id == view.current then
                selected = focus
            end
        end
    end

    for buf, listed in pairs(view.listing) do
        if vim.api.nvim_buf_is_valid(buf) and (rollback or view.buffers[buf]) then
            vim.bo[buf].buflisted = listed
        end
    end

    focus_restored(
        vim.api.nvim_tabpage_get_win(host),
        panel,
        vim.api.nvim_set_current_tabpage,
        host
    )
    if selected_index and selected_index > 1 then
        vim.cmd.tabmove(selected_index)
    end
    if rollback and view.sidebar_focused and panel then
        vim.api.nvim_set_current_win(panel)
    elseif selected then
        focus_restored(selected, panel, vim.api.nvim_set_current_win, selected)
    end

    -- Applying cwd, switching tabs and setting the buffer listing can run
    -- callbacks after a split's initial buffer assignment has been checked.
    verify_panel(host, panel)
    for _, tab in ipairs(restored_tabs) do
        verify_panel(tab.id, tab.panel)
        for win, buf in pairs(tab.expected) do
            if
                not vim.api.nvim_win_is_valid(win)
                or vim.api.nvim_win_get_tabpage(win) ~= tab.id
                or vim.api.nvim_win_get_buf(win) ~= buf
            then
                error("window buffer changed while restoring session layout")
            end
        end
    end

    if strict_buffers then
        verify_snapshot_buffers(view.buffers)
    end
    return diagnostics
end

function M.restore(view, rollback, options)
    local restored, err = transient_call(function()
        return restore_impl(view, rollback, options)
    end)
    if restored == false and err then
        error(err)
    end
    return restored
end

-- Reuse an existing window. Open a tab only if requested and no window shows the buffer.
function M.focus_buffer(bufnr, preferred_winid, open_tab)
    local valid, is_valid = pcall(vim.api.nvim_buf_is_valid, bufnr)
    if not valid or not is_valid then
        return false, "buffer is unavailable"
    end

    local function contains(win)
        if M.is_sidebar_window(win) then
            return false
        end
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
