local log = require("sess.log")
local scope = require("sess.lifecycle.operation_scope")
local path = require("sess.path")
local state = require("sess.state")
local tmux = require("sess.terminal.tmux")

local M = {}
local views = {}

local function can_dismiss(buf)
    return vim.api.nvim_buf_is_valid(buf)
        and vim.bo[buf].buftype == "terminal"
        and not vim.bo[buf].modified
        and not scope.is_busy()
end

local dismiss_namespace = vim.api.nvim_create_namespace("sess.terminal.dismiss")
local escape_buf
local function dismiss_on_key(key, typed)
    local buf = vim.api.nvim_get_current_buf()
    local previous_prefix = escape_buf == buf
    escape_buf = nil
    local association = views[buf]
    if
        key == ""
        or not association
        or not association.completed
        or vim.api.nvim_get_mode().mode ~= "t"
    then
        return
    end
    local name = vim.fn.keytrans(key)
    if name == "<C-\\>" or name == "<C-Bslash>" then
        escape_buf = buf
        return
    end
    if
        typed == ""
        or name == "<Cmd>"
        or (previous_prefix and (name == "<C-N>" or name == "<C-O>"))
        or not can_dismiss(buf)
    then
        return
    end
    vim.schedule(function()
        if views[buf] == association and can_dismiss(buf) then
            local ok, err = pcall(vim.api.nvim_buf_delete, buf, { force = true })
            if not ok then
                log.warn("could not close completed persistent terminal view: " .. tostring(err))
            end
        end
    end)
    return ""
end

local function mark_completed(association)
    association.completed = true
    vim.on_key(dismiss_on_key, dismiss_namespace)
end

local function forget_view(buf)
    local completed = views[buf].completed
    views[buf] = nil
    if completed then
        for _, association in pairs(views) do
            if association.completed then
                return
            end
        end
        escape_buf = nil
        vim.on_key(nil, dismiss_namespace)
    end
end

local function remember_view(buf, association)
    vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = buf,
        once = true,
        callback = function()
            forget_view(buf)
        end,
    })
    views[buf] = association
end

function M.is_managed(buf)
    return views[buf] ~= nil
end

function M.live_buffer(buf)
    local association = views[buf]
    return association and association.live or buf
end

function M.label_parts(buf)
    local association = views[buf]
    if not association then
        return nil
    end
    if association.kind == "history" or association.kind == "browse" then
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

local function notify_view(pattern)
    local notified, err = pcall(vim.api.nvim_exec_autocmds, "User", {
        pattern = pattern,
        modeline = false,
    })
    if not notified then
        log.warn(pattern .. ": " .. tostring(err))
    end
end

local function display(action, record, kind, existing, reconnect, placement)
    local origin = vim.api.nvim_get_current_win()
    local buf, opened_win, opened_tab
    local ok, err = pcall(function()
        if reconnect then
            vim.api.nvim_set_current_win(reconnect.win)
            if vim.api.nvim_win_get_buf(reconnect.win) ~= reconnect.buf then
                error("the previous terminal view changed")
            end
            buf = vim.api.nvim_create_buf(true, false)
            vim.api.nvim_win_set_buf(reconnect.win, buf)
        else
            vim.cmd({
                cmd = placement and "new" or "tabnew",
                mods = vim.tbl_extend("force", placement or {}, { noautocmd = true }),
            })
            local win = vim.api.nvim_get_current_win()
            if win == origin then
                error("could not create a window for the persistent terminal")
            end
            opened_win = win
            if not placement or placement.tab ~= nil then
                opened_tab = vim.api.nvim_get_current_tabpage()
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
        remember_view(buf, {
            record = record,
            kind = kind,
            root = root,
            cwd = record.cwd or record.start_cwd or root,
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
        if
            opened_win
            and vim.api.nvim_win_is_valid(opened_win)
            and vim.api.nvim_win_get_buf(opened_win) == buf
        then
            pcall(vim.api.nvim_win_close, opened_win, true)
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
    -- Window creation suppresses autocmds while the view can still roll back.
    local view_buf = existing or buf
    vim.schedule(function()
        if vim.v.exiting ~= vim.NIL or not vim.api.nvim_buf_is_valid(view_buf) then
            return
        end
        if opened_tab == vim.api.nvim_get_current_tabpage() then
            notify_view("SessTerminalViewOpened")
        else
            notify_view("SessTerminalViewChanged")
        end
    end)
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

local function watch_pane(buf, association)
    vim.defer_fn(function()
        if views[buf] ~= association or vim.v.exiting ~= vim.NIL then
            return
        end
        if scope.is_busy() then
            watch_pane(buf, association)
            return
        end
        if not active(association) then
            return
        end

        tmux.check_completion(association.record, function(completed, record, checked)
            if views[buf] ~= association or vim.v.exiting ~= vim.NIL then
                return
            end
            if scope.is_busy() then
                watch_pane(buf, association)
                return
            end
            local previous = association.workload
            if checked then
                association.workload = not association.exited
                        and record
                        and record.running
                        and record
                    or nil
            end
            local workload = association.workload
            local tick = vim.api.nvim_buf_get_changedtick(buf)
            local changed = tick ~= association.changedtick
                or (previous and previous.pid) ~= (workload and workload.pid)
                or (previous and previous.command) ~= (workload and workload.command)
                or (previous and previous.title) ~= (workload and workload.title)
            association.changedtick = tick
            if completed then
                mark_completed(association)
            else
                watch_pane(buf, association)
            end
            if record and record.cwd and record.cwd ~= association.cwd then
                association.cwd = record.cwd
                notify_view("SessTerminalViewDirectoryChanged")
            end
            if changed then
                notify_view("SessTerminalViewChanged")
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

local function render_capture(buf, record, label, content, ready)
    vim.api.nvim_buf_set_name(buf, ("[Sess %s %s:%d]"):format(label, record.id:sub(1, 8), buf))
    local channel
    if ready then
        -- In-place history is a pager. A TermOpen hook that starts Terminal
        -- mode would immediately resume the live view.
        local eventignore = vim.o.eventignore
        vim.opt.eventignore:append("TermOpen")
        local ok, result = pcall(vim.api.nvim_open_term, buf, {})
        vim.o.eventignore = eventignore
        if not ok then
            error(result)
        end
        channel = result
    else
        channel = vim.api.nvim_open_term(buf, {})
    end
    -- Allow for the visible pane and reflow when a capture came from a
    -- wider client than this editor. Tmux remains the bound on input.
    vim.bo[buf].scrollback = 100000
    if ready then
        local attached = vim.api.nvim_buf_attach(buf, false, {
            on_lines = function()
                vim.schedule(ready)
                return true
            end,
        })
        if not attached then
            error("could not track terminal scrollback output")
        end
    end
    vim.api.nvim_chan_send(channel, content)
end

local function shows(win, buf)
    return vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf
end

function M.resume_history(win, buf, insert)
    local history = views[buf]
    if not history or not shows(win, buf) then
        return false, "the terminal history window changed"
    end
    local live = history.live
    if not live or views[live] == nil or not vim.api.nvim_buf_is_loaded(live) then
        return false, "the live terminal view is unavailable"
    end
    vim.api.nvim_win_set_buf(win, live)
    if not shows(win, live) then
        return false, "the terminal window changed before live input resumed"
    end
    if insert and vim.api.nvim_get_current_win() == win then
        vim.cmd.startinsert()
    end
    return true
end

local wheel_up = "<ScrollWheelUp>"
local function replay_wheel()
    vim.api.nvim_feedkeys(vim.keycode(wheel_up), "in", false)
end

local function browse_history(win, live, association, content, wheel, leave_terminal)
    local buf = vim.api.nvim_create_buf(false, true)
    local ok, err = pcall(function()
        remember_view(buf, {
            record = association.record,
            kind = "browse",
            live = live,
            root = association.root,
            cwd = association.cwd,
        })
        vim.bo[buf].bufhidden = "wipe"
        if leave_terminal then
            vim.cmd.stopinsert()
        end
        vim.api.nvim_win_set_buf(win, buf)
        if not shows(win, buf) then
            error("the terminal window changed before history was displayed")
        end
        render_capture(buf, association.record, "scrollback", (content:gsub("\n$", "")), function()
            if not shows(win, buf) then
                return
            end
            vim.api.nvim_win_call(win, function()
                vim.cmd.normal({ args = { "G" }, bang = true })
            end)
            if
                wheel
                and vim.api.nvim_get_current_win() == win
                and vim.fn.getmousepos().winid == win
            then
                replay_wheel()
            end
        end)

        local function resume()
            if scope.is_busy() then
                return
            end
            local returned, resume_err = M.resume_history(vim.api.nvim_get_current_win(), buf, true)
            if not returned and resume_err then
                log.warn("persistent terminal scrollback: " .. resume_err)
            end
        end
        for _, key in ipairs({ "i", "I", "a", "A" }) do
            vim.keymap.set("n", key, resume, { buffer = buf, desc = "Resume live terminal input" })
        end
        vim.api.nvim_create_autocmd("TermEnter", {
            buffer = buf,
            callback = function()
                local entered_win = vim.api.nvim_get_current_win()
                vim.cmd.stopinsert()
                vim.schedule(function()
                    if
                        vim.api.nvim_get_current_win() == entered_win and shows(entered_win, buf)
                    then
                        resume()
                    end
                end)
            end,
        })
    end)
    if not ok then
        if shows(win, buf) and vim.api.nvim_buf_is_valid(live) then
            pcall(vim.api.nvim_win_set_buf, win, live)
        end
        if vim.api.nvim_buf_is_valid(buf) then
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
        return false, tostring(err)
    end
    return true
end

local function map_scrollback(buf, association)
    local function can_browse()
        return not association.completed and not association.exited and not scope.is_busy()
    end
    local function browse(wheel)
        local win = vim.api.nvim_get_current_win()
        local terminal_mode = vim.api.nvim_get_mode().mode == "t"
        if can_browse() and (not wheel or vim.fn.getmousepos().winid == win) then
            local content, err = tmux.capture_scrollback(association.record, wheel)
            if
                not shows(win, buf)
                or vim.api.nvim_get_current_win() ~= win
                or views[buf] ~= association
            then
                return
            end
            if content and can_browse() then
                local opened
                opened, err = browse_history(win, buf, association, content, wheel, terminal_mode)
                if opened then
                    return
                end
            end
            if err then
                log.warn("persistent terminal scrollback: " .. err)
            end
        end
        if wheel then
            replay_wheel()
        end
    end
    local browse_key = "<Plug>(SessTerminalScrollback)"
    vim.keymap.set("n", browse_key, function()
        browse(false)
    end, { buffer = buf })
    -- Execute the native escape before opening history, including on completed
    -- terminals where the typed escape must never dismiss the final output.
    vim.keymap.set("t", "<C-\\><C-N>", "<C-\\><C-N>" .. browse_key, {
        buffer = buf,
        desc = "Browse persistent terminal scrollback",
    })
    vim.keymap.set({ "n", "t" }, wheel_up, function()
        browse(true)
    end, { buffer = buf, desc = "Scroll persistent terminal history" })
end

local function attach(record, reconnect, placement, show_completed)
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
        if show_completed then
            local current = tmux.resolve(record)
            if current and not current.running then
                -- A dead pane may still have the dimensions it had before this client attached.
                error("the persistent terminal completed before its view was ready")
            end
        end
        association.workload = not association.exited and record or nil
        association.changedtick = vim.api.nvim_buf_get_changedtick(buf)
        map_scrollback(buf, association)
        watch_pane(buf, association)
    end, record, "live", nil, reconnect, placement)
end

local function show_capture(record, label, placement)
    local content, err = tmux.capture(record)
    if not content then
        return false, err
    end
    local completed = label == "completed"
    return display(function(buf, association)
        render_capture(buf, record, label, content)
        if completed then
            mark_completed(association)
        end
    end, record, completed and "live" or "history", nil, nil, placement)
end

function M.open(expected, options)
    options = options or {}
    local record, err = tmux.resolve(expected)
    if not record then
        return false, err
    end
    if record.running then
        local existing, reconnect = existing_view(record)
        if existing then
            local windows = vim.fn.win_findbuf(existing)
            if #windows > 0 then
                if options.focus then
                    vim.api.nvim_set_current_win(windows[1])
                end
                return true
            end
            for buf, association in pairs(views) do
                local win = association.live == existing and vim.fn.win_findbuf(buf)[1]
                if win then
                    if options.focus then
                        vim.api.nvim_set_current_win(win)
                        return M.resume_history(win, buf)
                    end
                    return true
                end
            end
            return display(nil, record, "live", existing, nil, options.placement)
        end

        local opened, open_err =
            attach(record, reconnect, options.placement, options.completed == "dismiss")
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
    if options.completed == "dismiss" then
        return show_capture(record, "completed", options.placement)
    elseif options.completed == "history" then
        return M.history(record)
    end
    return true
end

function M.history(record)
    return show_capture(record, "history")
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
            local ok, open_err = M.open(record)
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
