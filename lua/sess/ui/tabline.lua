local detector = require("sess.agent.detect")
local terminal_probe = require("sess.agent.terminal_probe")
local opts = require("sess.api.opts")
local editor = require("sess.editor")
local agent_status = require("sess.ui.agent_status")
local display = require("sess.ui.display")
local icons = require("sess.ui.icons")
local state = require("sess.state")
local tab_name = require("sess.tab_name")
local terminal_views = require("sess.terminal.views")

local M = {}
local built_in = "%!v:lua.require'sess.ui.tabline'.provider()"
local expression
local rendered_geometry
local renderer_confirmed = false
local sync_pending = false
local reconcile_provider
local terminal_tabs = {}
local terminals_by_buffer = {}
local agent_session
local agent_refresh_pending = false
local next_terminal = 1
local focused_terminal
local last_focused_terminal
local label_redraw_pending = false
local sweep_interval = 2000
local minimum_probe_interval = 250

local function native_tabline()
    for _, ui in ipairs(vim.api.nvim_list_uis()) do
        if ui.ext_tabline then
            return false
        end
    end
    return true
end

local function tabline_visible()
    local show = vim.o.showtabline
    return show ~= 0 and (show ~= 1 or vim.fn.tabpagenr("$") > 1) and native_tabline()
end

local function built_in_visible()
    return expression == built_in and vim.o.tabline == built_in and tabline_visible()
end

local function matches_terminal(buf, target, job)
    return target
        and target.job == job
        and target.buffer_name == vim.api.nvim_buf_get_name(buf)
        and target.workload == terminal_views.agent_workload_identity(buf, job)
end

local function park_terminal(target, reason)
    target.inactive = reason
    target.name, target.status, target.seen = nil, nil, nil
    for index, candidate in ipairs(terminal_tabs) do
        if candidate == target then
            table.remove(terminal_tabs, index)
            if index < next_terminal then
                next_terminal = next_terminal - 1
            end
            break
        end
    end
    if focused_terminal == target then
        focused_terminal = nil
    end
end

local function terminal_is_displayed(buf)
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        if editor.editing_window(vim.api.nvim_win_get_tabpage(win)) == win then
            return true
        end
    end
    return false
end

local function refresh_agent_labels(delay)
    if agent_refresh_pending or #terminal_tabs == 0 then
        return
    end
    agent_refresh_pending = true
    vim.defer_fn(function()
        local session = agent_session
        if
            vim.v.exiting ~= vim.NIL
            or not built_in_visible()
            or session ~= state.get_current_session_id()
        then
            terminal_tabs, terminals_by_buffer, agent_session = {}, {}, nil
            focused_terminal, last_focused_terminal, next_terminal = nil, nil, 1
            agent_refresh_pending = false
            return
        end
        if #terminal_tabs == 0 then
            agent_refresh_pending = false
            return
        end

        next_terminal = (next_terminal - 1) % #terminal_tabs + 1
        local next_target = terminal_tabs[next_terminal]
        local now = vim.uv.now()
        local target = focused_terminal
        if
            not target
            or target == last_focused_terminal
            or (target.checked_at and now - target.checked_at < sweep_interval)
        then
            target = next_target
        end
        last_focused_terminal = focused_terminal
        if target == next_target then
            next_terminal = next_terminal + 1
        end
        target.checked_at = now
        local buf = target.buf
        local changed = false
        if
            not vim.api.nvim_buf_is_valid(buf)
            or vim.bo[buf].buftype ~= "terminal"
            or not matches_terminal(buf, target, vim.b[buf].terminal_job_id)
            or not terminal_is_displayed(buf)
        then
            park_terminal(target, "view")
            terminals_by_buffer[buf] = nil
            changed = true
        elseif not terminal_probe.job_alive(buf) then
            changed = target.name ~= nil or target.status ~= nil
            -- A failed job query is not proof of exit. Retry on the next sweep.
            if terminal_probe.job_exited(buf, target.job) then
                park_terminal(target, "exited")
            else
                target.name, target.status, target.seen = nil, nil, nil
            end
        elseif terminal_probe.workload(buf, target.job) == false then
            park_terminal(target, "workload")
            changed = true
        else
            local name, status, seen, ok = nil, nil, nil, true
            local registered = session and state.get_registered_agent(session, buf)
            if registered then
                name = registered.name
            else
                ok, name = pcall(detector.terminal_agent, buf)
            end
            if ok and type(name) == "string" and opts.tabline_agent_status_enabled() then
                local agents = require("sess.api.agent")
                local status_ok, observed, metadata =
                    pcall(agents.status_for_terminal, session, buf, name, registered)
                status = status_ok and icons.status[observed] and observed or "unknown"
                if status_ok and type(metadata) == "table" then
                    seen = metadata.seen
                end
            end
            if
                ok
                and session == state.get_current_session_id()
                and terminals_by_buffer[buf] == target
                and not target.inactive
            then
                name = type(name) == "string" and name:gsub("[%c]", " ") or nil
                changed = name ~= target.name or status ~= target.status or seen ~= target.seen
                target.name, target.status, target.seen = name, status, seen
            end
        end
        agent_refresh_pending = false
        if #terminal_tabs > 0 then
            -- Spread checks over the sweep and cap the rate even with many terminals.
            refresh_agent_labels(
                math.max(minimum_probe_interval, math.floor(sweep_interval / #terminal_tabs))
            )
        end
        if changed then
            vim.cmd.redrawtabline()
        end
    end, delay)
end

local function sync_sidebar()
    if sync_pending then
        return
    end
    sync_pending = true
    vim.schedule(function()
        sync_pending = false
        if reconcile_provider then
            reconcile_provider()
        end
        local sidebar = package.loaded["sess.ui.sidebar"]
        if sidebar then
            sidebar.redraw_heading()
        end
    end)
end

local function geometry()
    if not expression or vim.o.tabline ~= expression or not tabline_visible() then
        return nil
    end
    local sidebar = package.loaded["sess.ui.sidebar"]
    return sidebar and sidebar.tabline_geometry() or nil
end

--- Opt in for an exact native 'tabline' expression, or pass false to disable.
--- Does not set 'tabline' or 'showtabline'.
function M.setup(value)
    if value ~= false and (type(value) ~= "string" or value == "") then
        return false, "tabline expression must be a non-empty string or false"
    end
    expression = value or nil
    rendered_geometry = nil
    renderer_confirmed = false
    sync_sidebar()
    vim.cmd.redrawtabline()
    return true
end

local function display_name(tab, win, buf, session, terminal)
    local sidebar = package.loaded["sess.ui.sidebar"]
    local agent, status, seen
    if sidebar and session and not (terminal and terminal.inactive) then
        agent, status, seen = sidebar.tabline_agent(session.id, tab, win, buf)
    end
    if agent then
        agent = agent:gsub("[%c]", " ")
    elseif terminal then
        agent, status, seen = terminal.name, terminal.status, terminal.seen
    end
    local custom = tab_name.get(tab)
    if agent and opts.terminal_icons_enabled() then
        agent = icons.agent .. " " .. agent
    end
    return custom or agent or tab_name.for_buffer(buf, session and session.metadata.cwd),
        status,
        seen
end

--- Return plain text for use in either a buffer or the native tabline.
function M.tab_name(tab)
    if tab == nil or tab == 0 then
        tab = vim.api.nvim_get_current_tabpage()
    end
    local win = editor.editing_window(tab)
    local buf = win and vim.api.nvim_win_get_buf(win)
    local session = state.get_current_session()
    local session_id = session and session.id
    local terminal = session_id == agent_session and terminals_by_buffer[buf]
    if
        terminal
        and (
            vim.bo[buf].buftype ~= "terminal"
            or not matches_terminal(buf, terminal, vim.b[buf].terminal_job_id)
        )
    then
        terminal = nil
    end
    return (display_name(tab, win, buf, session, terminal))
end

--- Return an escaped label for a tabpage handle (current by default).
function M.label(tab)
    return (M.tab_name(tab):gsub("%%", "%%%%"))
end

--- Wrap trusted native tabline format text; preserve it verbatim on fallback.
function M.render(content)
    local offset = geometry()
    if offset then
        renderer_confirmed = true
    end
    if not vim.deep_equal(rendered_geometry, offset) then
        rendered_geometry = offset
        sync_sidebar()
    end
    if not offset then
        return content
    end
    local title = display.truncate_end("ACTIVE SESSIONS", offset.width)
    title = "%T%#SessSidebarTitle#"
        .. title
        .. string.rep(" ", offset.width - vim.fn.strdisplaywidth(title))
    -- A bounded group keeps content (and its native click/highlight codes)
    -- out of the heading, even with long or wide-character filenames.
    local function bounded(width)
        return "%-" .. width .. "." .. width .. "(" .. content .. "%T%#TabLineFill#%)"
    end
    if offset.col == 0 then
        return title .. "%#TabLineFill# " .. bounded(vim.o.columns - offset.width - 1)
    end
    return bounded(offset.col) .. title
end

local status_highlights = {
    blocked = "SessSidebarBlocked",
    done = "SessSidebarDone",
    done_seen = "SessSidebarIdle",
    working = "SessSidebarWorking",
    unknown = "SessSidebarUnknown",
    idle = "SessSidebarIdle",
}

local function tab_status_parts(tab, style)
    if not tab.agent then
        return {}
    end
    return agent_status.parts(tab.agent, { style = style, highlights = status_highlights })
end

local function set_status_parts(tabs, style)
    local width = 0
    for _, tab in ipairs(tabs) do
        tab.parts = tab_status_parts(tab, style)
        tab.status_width = #tab.parts > 0 and 1 or 0
        for _, part in ipairs(tab.parts) do
            tab.status_width = tab.status_width + display.display_width(part.text)
        end
        width = width + tab.status_width
    end
    return width
end

local function fit_auto(tabs, full_status_width)
    if full_status_width == 0 then
        return
    end
    local offset = geometry()
    local available = vim.o.columns
    if offset then
        available = offset.col == 0 and available - offset.width - 1 or offset.col
    end
    local names_width, widest_name = 0, 0
    for _, tab in ipairs(tabs) do
        available = available - #tab.prefix - 1 -- ASCII tab number, separator, and trailing space.
        tab.name_width = display.display_width(tab.name)
        names_width = names_width + tab.name_width
        widest_name = math.max(widest_name, tab.name_width)
    end
    if names_width + full_status_width <= available then
        return
    end
    if names_width + set_status_parts(tabs, "compact") <= available then
        return
    end

    -- Keep compact attention markers before allocating cells to names.
    for _, tab in ipairs(tabs) do
        if #tab_status_parts(tab, "attention") > 0 then
            available = available - tab.status_width
        else
            tab.parts = {}
        end
    end
    local low, high = 0, widest_name
    while low < high do
        local cap = math.floor((low + high + 1) / 2)
        local width = 0
        for _, tab in ipairs(tabs) do
            width = width + math.min(tab.name_width, cap)
        end
        if width <= available then
            low = cap
        else
            high = cap - 1
        end
    end
    local ellipsis = display.display_width(icons.ellipsis) == 1 and icons.ellipsis or "."
    for _, tab in ipairs(tabs) do
        tab.name = display.truncate_end(tab.name, low, ellipsis)
    end
end

local function render_tabs(tabs, style)
    local status_width = set_status_parts(tabs, style == "auto" and "full" or style)
    if style == "auto" then
        fit_auto(tabs, status_width)
    end
    local parts = {}
    for number, tab in ipairs(tabs) do
        local highlight = "%#" .. tab.highlight .. "#"
        parts[#parts + 1] = "%" .. number .. "T" .. highlight .. tab.prefix
        parts[#parts + 1] = tab.name:gsub("%%", "%%%%")
        if #tab.parts > 0 then
            parts[#parts + 1] = " "
            for _, part in ipairs(tab.parts) do
                parts[#parts + 1] = part.highlight and "%#" .. part.highlight .. "#" or highlight
                parts[#parts + 1] = part.text:gsub("%%", "%%%%")
            end
            parts[#parts + 1] = highlight
        end
        parts[#parts + 1] = " "
    end
    return table.concat(parts) .. "%T%#TabLineFill#"
end

--- Render the built-in native tab list with tab-number click targets.
function M.provider()
    local tabs = {}
    local current = vim.api.nvim_get_current_tabpage()
    local session = state.get_current_session()
    local session_id = session and session.id
    local collect_terminals = built_in_visible()
    local show_agent_status = opts.tabline_agent_status_enabled()
    local previous = session_id == agent_session and terminals_by_buffer or {}
    local terminals, by_buffer = {}, {}
    local focused
    for number, tab in ipairs(vim.api.nvim_list_tabpages()) do
        local highlight = tab == current and "TabLineSel" or "TabLine"
        local win = editor.editing_window(tab)
        local buf = win and vim.api.nvim_win_get_buf(win)
        local terminal
        if collect_terminals and buf and vim.bo[buf].buftype == "terminal" then
            terminal = by_buffer[buf]
            if not terminal then
                local job = vim.b[buf].terminal_job_id
                if job then
                    terminal = previous[buf]
                    if not matches_terminal(buf, terminal, job) then
                        terminal = {
                            buf = buf,
                            job = job,
                            buffer_name = vim.api.nvim_buf_get_name(buf),
                            workload = terminal_views.agent_workload_identity(buf, job),
                        }
                    end
                    by_buffer[buf] = terminal
                    if not terminal.inactive then
                        terminals[#terminals + 1] = terminal
                    end
                end
            end
            if terminal and not terminal.inactive and tab == current then
                focused = terminal
            end
        end
        local name, status, seen = display_name(tab, win, buf, session, terminal)
        tabs[number] = {
            name = name,
            prefix = " " .. number .. ": ",
            highlight = highlight,
            agent = show_agent_status and status and { status = status, seen = seen } or nil,
        }
    end
    terminal_tabs, terminals_by_buffer, agent_session = terminals, by_buffer, session_id
    focused_terminal = focused
    -- Job checks and discovery run in the event loop, outside tabline evaluation.
    refresh_agent_labels(0)
    return M.render(render_tabs(tabs, opts.tabline_status_style()))
end

-- Partial :set operations preserve Neovim's hidden insecure-option flag.
-- Full API assignments would promote sandboxed expressions to trusted code.
local function replace_preserving_trust(value)
    for _, change in ipairs({ { "-=", vim.o.tabline }, { "+=", value } }) do
        vim.api.nvim_cmd({
            cmd = "set",
            args = { "tabline" .. change[1] .. vim.fn.escape(change[2], ' \\"\t\n') },
            magic = { bar = false, file = false },
            mods = { noautocmd = true },
        }, {})
    end
end

--- Clear confirmation before evaluating a captured provider, including failures.
function M.begin_render()
    if renderer_confirmed then
        renderer_confirmed = false
        sync_sidebar()
    end
    return 0
end

-- Only inspect executable tokens; text and quoted literals are not references.
local function has_script_local_reference(value)
    local is_format = value:sub(1, 2) ~= "%!"
    local in_expression = not is_format
    local i = is_format and 1 or 3
    local quote
    while i <= #value do
        local char = value:sub(i, i)
        local pair = value:sub(i, i + 1)
        if quote then
            if (quote == '"' and char == "\\") or (quote == "'" and pair == "''") then
                i = i + 1
            elseif char == quote then
                quote = nil
            end
        elseif not in_expression then
            if pair == "%%" then
                i = i + 1
            elseif pair == "%{" then
                in_expression = true
                i = i + 1
            end
        elseif char == "'" or char == '"' then
            quote = char
        elseif
            (pair == "s:" and not value:sub(i - 1, i - 1):match("[%w_]"))
            or value:sub(i, i + 4) == "<SID>"
        then
            return true
        elseif is_format and char == "}" then
            in_expression = false
        end
        i = i + 1
    end
    return false
end

--- Decorate an existing native tabline, or supply the built-in clickable UI.
--- Never changes tabline visibility.
function M.install()
    local original = vim.o.tabline
    if original == "" or original == built_in then
        vim.o.tabline = built_in
        return M.setup(built_in)
    end
    if has_script_local_reference(original) then
        expression = nil
        rendered_geometry = nil
        renderer_confirmed = false
        reconcile_provider = nil
        sync_sidebar()
        require("sess.log").warn(
            "tabline: raw script-local tabline left unchanged; use explicit <SNR> references"
        )
        return true
    end
    -- Keep expression evaluation in Neovim, in the original caller context.
    -- The bridge catches sandbox prohibition without executing any Lua there.
    local bridge = vim.api.nvim_exec2(
        [[
        let s:blocked = v:false
        function! s:begin() abort
            try
                call v:lua.require'sess.ui.tabline'.begin_render()
            catch /^Vim\%((\a\+)\)\=:E48:/
                let s:blocked = v:true
            endtry
            return 0
        endfunction
        function! s:wrap(content) abort
            try
                return v:lua.require'sess.ui.tabline'.render(a:content)
            catch /^Vim\%((\a\+)\)\=:E48:/
                let s:blocked = v:true
                return a:content
            endtry
        endfunction
        function! s:blocked() abort
            return s:blocked
        endfunction
        echo expand('<SID>')
    ]],
        { output = true }
    ).output
    local content = original:sub(1, 2) == "%!" and "(" .. original:sub(3) .. ")"
        or vim.fn.string(original)
    local value = "%!" .. bridge .. "wrap([" .. bridge .. "begin(), " .. content .. "][1])"
    replace_preserving_trust(value)
    reconcile_provider = function()
        if not vim.fn.call(bridge .. "blocked", {}) then
            return
        end
        reconcile_provider = nil
        if vim.o.tabline == value then
            replace_preserving_trust(original)
            M.setup(false)
            require("sess.log").warn("tabline: sandboxed tabline left unchanged")
        end
    end
    local ok, err = pcall(M.setup, value)
    if not ok then
        vim.schedule(function()
            require("sess.log").warn("tabline: " .. tostring(err))
        end)
    end
    return true
end

-- Once confirmed, ownership follows availability, not the previous frame's
-- window/width. Reattaching or resizing must not briefly restore the buffer title.
-- Buffer updates remain deferred out of tabline evaluation/textlock.
function M.heading_visible()
    return renderer_confirmed and geometry() ~= nil
end

function M.redraw_labels()
    if label_redraw_pending or not built_in_visible() then
        return
    end
    label_redraw_pending = true
    vim.schedule(function()
        label_redraw_pending = false
        if built_in_visible() then
            vim.cmd.redrawtabline()
        end
    end)
end

local group = vim.api.nvim_create_augroup("sess-tabline", { clear = true })
vim.api.nvim_create_autocmd(
    { "BufEnter", "BufFilePost", "WinEnter", "TermOpen", "TermClose", "TermRequest" },
    {
        group = group,
        callback = function(event)
            if event.event == "TermClose" then
                local target = terminals_by_buffer[event.buf]
                if
                    target
                    and (
                        not vim.api.nvim_buf_is_valid(event.buf)
                        or vim.b[event.buf].terminal_job_id == target.job
                    )
                then
                    park_terminal(target, "exited")
                end
            end
            if event.event ~= "TermRequest" or tab_name.is_title_request(event) then
                M.redraw_labels()
            end
        end,
    }
)
vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "SessTerminalViewChanged",
    callback = function()
        -- A workload change can invalidate both a sidebar row and the fallback.
        for buf, target in pairs(terminals_by_buffer) do
            if
                target.inactive == "workload"
                or target.workload ~= terminal_views.agent_workload_identity(buf, target.job)
            then
                park_terminal(target, "workload")
                terminals_by_buffer[buf] = nil
                M.redraw_labels()
            end
        end
    end,
})
vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = { "SessTerminalViewDirectoryChanged", "SessTerminalViewProgramChanged" },
    callback = M.redraw_labels,
})
vim.api.nvim_create_autocmd(
    { "TabEnter", "TabClosed", "WinClosed", "WinResized", "VimResized", "UIEnter", "UILeave" },
    {
        group = group,
        callback = sync_sidebar,
    }
)
vim.api.nvim_create_autocmd("OptionSet", {
    group = group,
    pattern = { "tabline", "showtabline" },
    callback = sync_sidebar,
})
-- A first render may be sandboxed long after setup's scheduled work finishes.
-- Check directly at idle: sandboxed Vimscript cannot schedule Lua, and scheduling
-- unconditionally from SafeState would keep the editor from settling at idle.
vim.api.nvim_create_autocmd("SafeState", {
    group = group,
    callback = function()
        if reconcile_provider then
            reconcile_provider()
        end
    end,
})

return M
