local log = require("sess.log")
local scope = require("sess.lifecycle.operation_scope")
local path = require("sess.path")
local state = require("sess.state")
local tmux = require("sess.terminal.tmux")

local M = {}
local views = {}

function M.is_managed(buf)
    return views[buf] ~= nil
end

function M.label_parts(buf)
    local association = views[buf]
    if not association then
        return nil
    end
    if association.kind == "history" then
        local label = association.record.id:sub(1, 8)
        local folder = association.record.start_cwd or association.root
        if folder then
            local directory = folder == association.root and "./"
                or (folder == "/" and folder or vim.fs.basename(folder))
            label = label .. " · " .. directory
        end
        return "history", label
    end
    if association.cwd and association.cwd == association.root then
        return "live", "./"
    end
    return "live", path.display(association.cwd, association.root)
end

-- nil selects ordinary job discovery. False marks a managed view without a live pane.
function M.agent_workload(buf, job)
    local association = views[buf]
    if not association then
        return nil
    end
    if association.kind ~= "live" or association.job ~= job then
        return false
    end
    return association.workload or false
end

local function display(action, record, kind, existing, reconnect)
    local origin = vim.api.nvim_get_current_win()
    local buf, opened
    local ok, err = pcall(function()
        if reconnect then
            vim.api.nvim_set_current_win(reconnect.win)
            if vim.api.nvim_win_get_buf(reconnect.win) ~= reconnect.buf then
                error("the previous terminal view changed")
            end
            buf = vim.api.nvim_create_buf(true, false)
            vim.api.nvim_win_set_buf(reconnect.win, buf)
        else
            vim.cmd({ cmd = "tabnew", mods = { noautocmd = true } })
            opened = vim.api.nvim_get_current_tabpage()
            if
                vim.api.nvim_win_is_valid(origin)
                and opened == vim.api.nvim_win_get_tabpage(origin)
            then
                opened = nil
                error("could not create a tab for the persistent terminal")
            end
            buf = vim.api.nvim_get_current_buf()
        end
        if existing then
            vim.api.nvim_win_set_buf(0, existing)
            vim.api.nvim_buf_delete(buf, {})
            vim.bo[existing].buflisted = true
            return
        end
        local session = state.get_current_session()
        local root = session and session.id == record.owner and session.metadata.cwd or nil
        views[buf] = {
            record = record,
            kind = kind,
            root = root,
            cwd = record.cwd or record.start_cwd or root,
        }
        vim.api.nvim_create_autocmd("BufWipeout", {
            buffer = buf,
            once = true,
            callback = function()
                views[buf] = nil
            end,
        })
        vim.bo[buf].bufhidden = "hide"
        if vim.api.nvim_get_current_buf() ~= buf then
            error("the terminal view changed before attachment")
        end
        action(buf, views[buf])
    end)
    if not ok then
        if
            reconnect
            and vim.api.nvim_win_is_valid(reconnect.win)
            and vim.api.nvim_win_get_buf(reconnect.win) == buf
        then
            pcall(vim.api.nvim_win_set_buf, reconnect.win, reconnect.buf)
        end
        if opened and vim.api.nvim_tabpage_is_valid(opened) then
            local windows = vim.api.nvim_tabpage_list_wins(opened)
            if #windows == 1 and vim.api.nvim_win_get_buf(windows[1]) == buf then
                local close = {
                    cmd = "tabclose",
                    count = vim.api.nvim_tabpage_get_number(opened),
                    bang = true,
                }
                pcall(vim.cmd, close)
            end
        end
        if buf and vim.api.nvim_buf_is_valid(buf) then
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
        if vim.api.nvim_win_is_valid(origin) then
            pcall(vim.api.nvim_set_current_win, origin)
        end
        return false, tostring(err)
    end
    if
        reconnect
        and vim.api.nvim_buf_is_valid(reconnect.buf)
        and #vim.fn.win_findbuf(reconnect.buf) == 0
    then
        vim.bo[reconnect.buf].buflisted = false
    end
    if opened then
        -- Tab creation suppresses autocmds while the view can still roll back.
        vim.schedule(function()
            if vim.api.nvim_get_current_tabpage() == opened then
                local notified, notify_err = pcall(vim.api.nvim_exec_autocmds, "User", {
                    pattern = "SessTerminalViewOpened",
                    modeline = false,
                })
                if not notified then
                    log.warn("persistent terminal view opened: " .. tostring(notify_err))
                end
            end
        end)
    end
    return true
end

function M.cleanup(owner, diagnostics, record)
    local buffers = vim.tbl_keys(views)
    for _, buf in ipairs(buffers) do
        local association = views[buf]
        if
            association
            and association.record.owner == owner
            and (not record or tmux.same(record, association.record))
            and vim.api.nvim_buf_is_valid(buf)
        then
            local ok, err = pcall(vim.api.nvim_buf_delete, buf, { force = true })
            if not ok then
                diagnostics[#diagnostics + 1] = "could not close local persistent terminal buffer: "
                    .. tostring(err)
            end
        end
    end
end

local function active(association)
    return association.kind == "live"
        and association.job
        and vim.fn.jobwait({ association.job }, 0)[1] == -1
end

local function watch_completion(buf, association)
    vim.defer_fn(function()
        if views[buf] ~= association or vim.v.exiting ~= vim.NIL then
            return
        end
        if scope.is_busy() then
            watch_completion(buf, association)
            return
        end
        if not active(association) then
            return
        end

        tmux.check_completion(association.record, function(completed, record, checked)
            if views[buf] ~= association or vim.v.exiting ~= vim.NIL then
                return
            end
            if checked then
                association.workload = not association.exited
                        and record
                        and record.running
                        and record
                    or nil
            end
            if not completed or scope.is_busy() then
                watch_completion(buf, association)
            elseif vim.bo[buf].buftype == "terminal" and not vim.bo[buf].modified then
                -- Only the local tmux client is in this buffer. The pane retains its output.
                local ok, err = pcall(vim.api.nvim_buf_delete, buf, { force = true })
                if not ok then
                    log.warn(
                        "could not close completed persistent terminal view: " .. tostring(err)
                    )
                end
            end
            if record and record.cwd and record.cwd ~= association.cwd then
                association.cwd = record.cwd
                local notified, notify_err = pcall(vim.api.nvim_exec_autocmds, "User", {
                    pattern = "SessTerminalViewDirectoryChanged",
                    modeline = false,
                })
                if not notified then
                    log.warn("persistent terminal view directory changed: " .. tostring(notify_err))
                end
            end
        end)
    end, 500)
end

local function existing_view(record)
    local reconnect
    for buf, association in pairs(views) do
        if
            association.kind == "live"
            and vim.api.nvim_buf_is_loaded(buf)
            and tmux.same(record, association.record)
        then
            if active(association) and tmux.attached(record, association.pid) then
                return buf
            end
            local win = vim.fn.win_findbuf(buf)[1]
            if win then
                reconnect = { buf = buf, win = win }
            end
        end
    end
    return nil, reconnect
end

local function attach(record, reconnect)
    local argv, attach_err = tmux.attach(record)
    if not argv then
        return false, attach_err
    end
    return display(function(buf, association)
        local job = vim.fn.jobstart(argv, {
            term = true,
            env = { TMUX = "", TMUX_PANE = "" },
            on_exit = function()
                association.exited = true
                association.workload = nil
            end,
        })
        if job <= 0 then
            error("could not start the tmux client")
        end
        association.job = job
        association.pid = vim.fn.jobpid(job)
        local attached, client_err
        vim.wait(750, function()
            attached, client_err = tmux.attached(record, association.pid)
            return attached or not active(association)
        end, 20)
        if not attached then
            error(client_err or "the tmux client could not attach to the terminal")
        end
        association.workload = not association.exited and record or nil
        watch_completion(buf, association)
    end, record, "live", nil, reconnect)
end

function M.open(expected, focus, show_history)
    local record, err = tmux.resolve(expected)
    if not record then
        return false, err
    end
    if record.running then
        local existing, reconnect = existing_view(record)
        if existing then
            local windows = vim.fn.win_findbuf(existing)
            if #windows > 0 then
                if focus then
                    vim.api.nvim_set_current_win(windows[1])
                end
                return true
            end
            return display(nil, record, "live", existing)
        end

        local opened, open_err = attach(record, reconnect)
        if opened then
            return true
        end
        -- A short-lived command can finish before the client attaches.
        local completed = tmux.resolve(record)
        if not completed or completed.running then
            return false, open_err
        end
        record = completed
    end
    if show_history then
        return M.history(record)
    end
    return true
end

function M.history(record)
    local content, err = tmux.capture(record)
    if not content then
        return false, err
    end
    return display(function(buf)
        vim.api.nvim_buf_set_name(buf, ("[Sess history %s:%d]"):format(record.id:sub(1, 8), buf))
        local channel = vim.api.nvim_open_term(buf, {})
        -- Allow for the visible pane and reflow when a capture came from a
        -- wider client than this editor. Tmux remains the bound on input.
        vim.bo[buf].scrollback = 100000
        vim.api.nvim_chan_send(channel, content)
    end, record, "history")
end

function M.reconcile(owner, diagnostics)
    local records, err, warnings = tmux.discover(owner)
    if not records then
        diagnostics[#diagnostics + 1] = "persistent terminal discovery failed: " .. err
        return
    end
    vim.list_extend(diagnostics, warnings)
    table.sort(records, function(a, b)
        return tonumber(a.session:sub(2)) < tonumber(b.session:sub(2))
    end)
    local original = vim.api.nvim_get_current_win()
    local known = {}
    for _, record in ipairs(records) do
        known[record.id] = true
        if record.running then
            local ok, open_err = M.open(record, false)
            if not ok then
                diagnostics[#diagnostics + 1] = "could not open persistent terminal "
                    .. record.id
                    .. ": "
                    .. open_err
            end
        end
    end
    local missing = {}
    for buf, association in pairs(views) do
        local record = association.record
        if
            association.kind == "live"
            and record.owner == owner
            and not known[record.id]
            and not missing[record.id]
            and vim.api.nvim_buf_is_valid(buf)
        then
            missing[record.id] = true
            diagnostics[#diagnostics + 1] = "persistent terminal is missing: " .. record.id
        end
    end
    if vim.api.nvim_win_is_valid(original) then
        vim.api.nvim_set_current_win(original)
    end
end

return M
