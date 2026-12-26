local api = require("sess.api.session")
local catalog = require("sess.session")
local editor = require("sess.editor")
local operations = require("sess.terminal.operations")
local scope = require("sess.lifecycle.operation_scope")
local state = require("sess.state")
local storage = require("sess.storage")
local target = require("sess.lifecycle.target")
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

function M.list(all, options)
    if options ~= nil and type(options) ~= "table" then
        return nil, "terminal list options must be a table"
    end
    options = options or {}
    if options.completed ~= nil and type(options.completed) ~= "boolean" then
        return nil, "terminal list option completed must be a boolean"
    end
    local current = state.get_current_session()
    local sessions, err, diagnostics, owner
    if options.session ~= nil then
        local item, reason
        item, err, reason, diagnostics = target.resolve(options.session)
        if not item then
            return nil, err, diagnostics
        end
        sessions, diagnostics, owner = { item }, diagnostics or {}, item.id
    elseif all then
        sessions, err, diagnostics = catalog.list()
        if err then
            return nil, err, diagnostics
        end
    elseif current then
        sessions, diagnostics, owner = { current }, {}, current.id
    else
        return nil, "no current session; use :Sess term: to list terminals across sessions"
    end

    local current_id = current and current.id
    local owners = {}
    for _, session in ipairs(sessions) do
        local identity, identity_err = storage.session_identity(session.id)
        if identity then
            owners[session.id] = identity
        else
            diagnostics[#diagnostics + 1] = "could not verify terminal owner "
                .. session.id
                .. ": "
                .. (identity_err or "unknown error")
        end
    end
    local records, discover_err, warnings = tmux.discover(owner)
    if discover_err then
        diagnostics[#diagnostics + 1] = "persistent terminal discovery failed: " .. discover_err
    end
    vim.list_extend(diagnostics, warnings or {})
    local by_owner, pane_records = {}, {}
    for _, record in ipairs(records or {}) do
        if owners[record.owner] and (record.running or options.completed) then
            local owned = by_owner[record.owner] or {}
            owned[#owned + 1] = record
            by_owner[record.owner] = owned
            pane_records[record.name] = record
        end
    end
    local facts = views.inventory_facts(pane_records)

    local entries, builtin = {}, {}
    for _, session in ipairs(sessions) do
        local identity = owners[session.id]
        if identity then
            for _, record in ipairs(by_owner[session.id] or {}) do
                local fact = facts[record.name] or {}
                record.cwd = fact.cwd or record.cwd
                entries[#entries + 1] = {
                    kind = "persistent",
                    session = session,
                    terminal = record,
                    view = fact.view,
                    can_remove = false,
                    remove_unavailable_reason = operations.remove_unavailable_reason,
                    proof = {
                        owner = session.id,
                        identity = identity,
                        terminal = vim.deepcopy(record),
                    },
                }
            end
            for _, buf in ipairs(buffers(session.id, current_id)) do
                local job = builtin_job(buf)
                if job then
                    local visible = vim.iter(vim.fn.win_findbuf(buf)):any(function(win)
                        return not editor.is_transient_window(win)
                    end)
                    builtin[#builtin + 1] = {
                        kind = "builtin",
                        session = session,
                        terminal = { running = true },
                        view = visible and "attached" or "detached",
                        can_remove = false,
                        buf = buf,
                        job = job,
                        name = vim.api.nvim_buf_get_name(buf),
                        proof = { owner = session.id, identity = identity, buf = buf, job = job },
                    }
                end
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

local function selection(entry, all, action)
    if
        type(entry) ~= "table"
        or type(entry.session) ~= "table"
        or type(entry.session.id) ~= "string"
        or (entry.kind ~= "persistent" and entry.kind ~= "builtin")
    then
        return nil, "invalid terminal entry"
    end
    local persistent = entry.kind == "persistent"
    local owner, proof, terminal = entry.session.id, entry.proof, entry.terminal
    local valid_owner, owner_err = storage.validate_id(owner)
    if not valid_owner then
        return nil, owner_err
    end
    if persistent and (type(terminal) ~= "table" or type(terminal.id) ~= "string") then
        return nil, "invalid persistent terminal entry"
    elseif not persistent and (type(entry.buf) ~= "number" or type(entry.job) ~= "number") then
        return nil, "invalid built-in terminal entry"
    end
    if action == "remove" then
        -- Snapshot flags are for rendering, never authorization.
        return nil,
            persistent and operations.remove_unavailable_reason
                or "only persistent terminals can be removed"
    end
    if not all and not state.is_current_session(owner) then
        return nil, "the current Sess session changed"
    end
    if
        action ~= nil
        and action ~= "open"
        and action ~= "history"
        and action ~= "browse"
        and action ~= "stop"
    then
        return nil, "unknown terminal action"
    end
    if persistent and terminal.owner ~= owner then
        return nil, operations.selection_error("the terminal owner changed")
    end
    if
        proof ~= nil
        and (
            type(proof) ~= "table"
            or type(proof.identity) ~= "table"
            or proof.owner ~= owner
            or (persistent and (type(terminal.running) ~= "boolean" or not vim.deep_equal(
                proof.terminal,
                terminal
            )))
            or (not persistent and (proof.buf ~= entry.buf or proof.job ~= entry.job))
        )
    then
        return nil, operations.selection_error("the terminal changed or has completed")
    end
    if action == "history" and (not persistent or terminal.running ~= false) then
        return nil, "only completed persistent terminals have retained history"
    elseif action == "browse" and (not persistent or terminal.running ~= true) then
        return nil, "only running persistent terminals can browse output"
    elseif action == "stop" and (not persistent or terminal.running ~= true) then
        return nil, "only running persistent terminals can be stopped"
    elseif action == "open" and persistent and terminal.running == false then
        return nil, "use open_history for completed persistent terminals"
    end
    if
        not proof
        and (
            action == "history"
            or action == "browse"
            or action == "stop"
            or (persistent and terminal.running == false)
        )
    then
        return nil, operations.selection_error("terminal selection proof is missing")
    end
    return { owner = owner, proof = proof, persistent = persistent }
end

local function available(entry, all, action)
    local selected, err = selection(entry, all, action)
    if not selected then
        return nil, err
    end
    local owner, proof = selected.owner, selected.proof
    if selected.persistent then
        if proof then
            return operations.resolve_selection(proof.terminal, proof.identity)
        end
        local actual, resolve_err = tmux.resolve(entry.terminal)
        if not actual or not actual.running then
            return nil, resolve_err or "the persistent terminal has exited"
        end
        return actual
    end
    if proof then
        local valid, validity_err = operations.validate_selection_owner(owner, proof.identity)
        if not valid then
            return nil, validity_err
        end
    end
    if
        builtin_job(entry.buf) ~= entry.job
        or not vim.list_contains(buffers(owner, state.get_current_session_id()), entry.buf)
    then
        local unavailable = "the built-in terminal is no longer available"
        return nil, proof and operations.selection_error(unavailable) or unavailable
    end
    return true
end

function M.available(entry, all, action)
    local actual, err = available(entry, all, action)
    return actual ~= nil, err
end

function M.act(action, entry, confirm)
    local selected, err = selection(entry, true, action)
    if not selected then
        return false, err
    end
    local proof = selected.proof
    if not proof then
        local ok, availability_err = M.available(entry, false, action)
        if not ok then
            return false, availability_err
        end
    end
    return operations.act(
        action,
        proof and vim.deepcopy(proof.terminal) or entry.terminal,
        confirm,
        proof and vim.deepcopy(proof.identity)
    )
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
    local actual, err = available(entry, true)
    if not actual then
        return nil, err
    end
    if entry.kind == "persistent" then
        return preview_lines(tmux.capture(actual))
    end
    return vim.api.nvim_buf_get_lines(entry.buf, -101, -1, false)
end

function M.preview_async(entry, callback)
    local selected, err = selection(entry, true)
    if not selected then
        callback(nil, err)
        return
    end
    if not selected.persistent or not entry.terminal.running then
        callback(M.preview(entry))
        return
    end
    local proof = selected.proof
    local identity = proof and vim.deepcopy(proof.identity)
    if identity then
        local valid, validity_err = operations.validate_selection_owner(selected.owner, identity)
        if not valid then
            callback(nil, validity_err)
            return
        end
    end
    return tmux.capture_preview_async(
        proof and proof.terminal or entry.terminal,
        function(output, capture_err)
            if output and identity then
                local valid, validity_err =
                    operations.validate_selection_owner(selected.owner, identity)
                if not valid then
                    callback(nil, validity_err)
                    return
                end
            end
            callback(preview_lines(output, capture_err))
        end
    )
end

function M.open(entry, all)
    local ready, availability_err = M.available(entry, all, "open")
    if not ready then
        return false, availability_err
    end
    entry = vim.deepcopy(entry)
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
        local proof = entry.proof
        ok, err, _, warnings = operations.act(
            "open",
            proof and proof.terminal or entry.terminal,
            nil,
            proof and proof.identity
        )
    else
        ok, err = M.available(entry, false, "open")
        if ok then
            ok, err = open_builtin(entry)
        end
    end
    return ok, err, nil, vim.list_extend(diagnostics, warnings or {})
end

return M
