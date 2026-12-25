local api = require("sess.api.session")
local catalog = require("sess.session")
local editor = require("sess.editor")
local operations = require("sess.terminal.operations")
local scope = require("sess.lifecycle.operation_scope")
local state = require("sess.state")
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")

local M = {}

local function terminal_job(buf)
    if
        vim.api.nvim_buf_is_loaded(buf)
        and vim.bo[buf].buftype == "terminal"
        and not views.is_managed(buf)
        and not editor.is_transient_buffer(buf)
    then
        return vim.b[buf].terminal_job_id
    end
end

local function builtin_job(buf)
    local job = terminal_job(buf)
    if
        type(job) == "number"
        and vim.fn.jobwait({ job }, 0)[1] == -1
        and terminal_job(buf) == job
    then
        return job
    end
end

local function in_current_view(buf)
    return vim.bo[buf].buflisted
        or vim.iter(vim.fn.win_findbuf(buf)):any(function(win)
            return not editor.is_transient_window(win)
        end)
end

local function buffers(owner, current)
    if owner ~= current then
        return state.get_view_buffers(owner)
    end
    return vim.tbl_filter(in_current_view, vim.api.nvim_list_bufs())
end

function M.list(all)
    local current = state.get_current_session()
    local sessions, err, diagnostics
    if all then
        sessions, err, diagnostics = catalog.list()
        if err then
            return nil, err, diagnostics
        end
    elseif current then
        sessions, diagnostics = { current }, {}
    else
        return nil, "no current session; use :Sess term: to list terminals across sessions"
    end

    local current_id = current and current.id
    local records, discover_err, warnings = tmux.discover(not all and current_id or nil)
    if discover_err then
        diagnostics[#diagnostics + 1] = "persistent terminal discovery failed: " .. discover_err
    end
    vim.list_extend(diagnostics, warnings or {})
    local by_owner = {}
    for _, record in ipairs(records or {}) do
        if record.running then
            local owned = by_owner[record.owner] or {}
            owned[#owned + 1] = record
            by_owner[record.owner] = owned
        end
    end

    local entries, builtin = {}, {}
    for _, session in ipairs(sessions) do
        for _, record in ipairs(by_owner[session.id] or {}) do
            entries[#entries + 1] = { kind = "persistent", session = session, terminal = record }
        end
        for _, buf in ipairs(buffers(session.id, current_id)) do
            local job = builtin_job(buf)
            if job then
                builtin[#builtin + 1] = {
                    kind = "builtin",
                    session = session,
                    buf = buf,
                    job = job,
                    name = vim.api.nvim_buf_get_name(buf),
                }
            end
        end
    end
    return vim.list_extend(entries, builtin), nil, diagnostics
end

local open_builtin = scope.wrap(function(entry)
    if
        not state.is_current_session(entry.session.id)
        or builtin_job(entry.buf) ~= entry.job
        or not in_current_view(entry.buf)
    then
        return false, "the built-in terminal is no longer available in this session"
    end
    if #vim.fn.win_findbuf(entry.buf) > 0 then
        local ok, err = editor.focus_buffer(entry.buf)
        return ok, not ok and err or nil
    end
    vim.cmd.sbuffer({ args = { tostring(entry.buf) }, mods = { tab = vim.fn.tabpagenr() } })
    return true
end, true)

function M.available(entry, all)
    local owner = entry.session.id
    if not all and not state.is_current_session(owner) then
        return false, "the current Sess session changed"
    end
    if entry.kind == "persistent" then
        local actual, err = tmux.resolve(entry.terminal)
        if not actual or not actual.running then
            return false, err or "the persistent terminal has exited"
        end
        return true
    end
    if
        builtin_job(entry.buf) ~= entry.job
        or not vim.list_contains(buffers(owner, state.get_current_session_id()), entry.buf)
    then
        return false, "the built-in terminal is no longer available"
    end
    return true
end

function M.builtin_directory(entry)
    if entry.kind == "builtin" and terminal_job(entry.buf) == entry.job then
        return require("sess.terminal.direct_directory").get(entry.buf)
    end
end

local function preview_lines(output, err)
    if not output then
        return nil, err
    end
    local lines = vim.split(output:gsub("\27%[[0-?]*[ -/]*[@-~]", ""), "\n", { plain = true })
    return vim.list_slice(lines, math.max(1, #lines - 99))
end

function M.preview(entry)
    local ok, err = M.available(entry, true)
    if not ok then
        return nil, err
    end
    if entry.kind == "persistent" then
        return preview_lines(tmux.capture(entry.terminal))
    end
    return vim.api.nvim_buf_get_lines(entry.buf, -101, -1, false)
end

function M.preview_async(entry, callback)
    if entry.kind ~= "persistent" then
        callback(M.preview(entry))
        return
    end
    return tmux.capture_preview_async(entry.terminal, function(output, err)
        callback(preview_lines(output, err))
    end)
end

function M.open(entry, all)
    local available, availability_err = M.available(entry, all)
    if not available then
        return false, availability_err
    end
    local owner = entry.session.id
    local diagnostics = {}
    if not state.is_current_session(owner) then
        -- Recheck on open after the load, which can run hooks and reconnect clients.
        local ok, err, _, warnings = api.load(owner)
        diagnostics = warnings or {}
        if not ok then
            return false, err, nil, diagnostics
        end
    end
    local ok, err, _, warnings
    if entry.kind == "persistent" then
        ok, err, _, warnings = operations.act("open", entry.terminal)
    else
        ok, err = open_builtin(entry)
    end
    return ok, err, nil, vim.list_extend(diagnostics, warnings or {})
end

return M
