local activity = require("sess.terminal.activity")
local buffer = require("sess.buffer")
local recovery = require("sess.terminal.agent_resume")
local log = require("sess.log")
local opts = require("sess.api.opts")
local scope = require("sess.lifecycle.operation_scope")
local path = require("sess.path")
local placeholder_buffer = require("sess.placeholder")
local state = require("sess.state")
local tmux = require("sess.terminal.tmux")

local M = {}
local views = {}
local layout_targets = {}
local function foreground_program(record)
    local command = record and record.command
    -- tmux may report its own name while the pane is starting. This is a
    -- display hint, not evidence that a shell command has started or finished.
    if
        command
        and command ~= "tmux"
        and not activity.is_shell(command)
        and not command:find("?", 1, true)
    then
        return command
    end
end

local function can_dismiss(buf)
    return vim.api.nvim_buf_is_valid(buf)
        and vim.bo[buf].buftype == "terminal"
        and not vim.bo[buf].modified
        and not scope.is_busy()
end

local function auto_closes(record)
    return record.interactive or record.auto_close
end

local function close_completed(buf, association)
    if views[buf] ~= association or not can_dismiss(buf) then
        return
    end
    local ok, err = pcall(vim.api.nvim_buf_delete, buf, { force = true })
    if not ok then
        log.warn("could not close completed persistent terminal view: " .. tostring(err))
    end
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
        close_completed(buf, association)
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
            if views[buf] == association then
                forget_view(buf)
            end
        end,
    })
    views[buf] = association
end

function M.is_managed(buf)
    return views[buf] ~= nil
end

local function focus_identity(record)
    -- Reboot recovery can replace the pane while keeping its logical identity.
    return record.agent_terminal or record.id
end

function M.focus_identity(buf, owner)
    local association = views[buf]
    if
        association
        and (association.kind == "live" or association.kind == "browse")
        and association.record.owner == owner
    then
        return focus_identity(association.record)
    end
end

function M.live_buffer(buf)
    local association = views[buf]
    return association and association.live or buf
end

function M.tab_directory(buf, owner)
    local association = views[buf]
    if association and association.kind == "live" and association.record.owner == owner then
        return association.reported_directory
    end
end

function M.label_parts(buf)
    local association = views[buf]
    if not association then
        return nil
    end
    if
        association.kind == "history"
        or association.kind == "browse"
        or association.kind == "output"
    then
        local label = association.record.id:sub(1, 8)
        local folder = association.record.start_cwd or association.root
        if folder then
            local directory = folder == association.root and "./"
                or (folder == "/" and folder or vim.fs.basename(folder))
            label = label .. " · " .. directory
        end
        return "history", label, folder
    end
    if association.program then
        return "live", association.program
    end
    if association.cwd and association.cwd == association.root then
        return "live", "./", association.cwd
    end
    return "live", path.display(association.cwd, association.root), association.cwd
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

-- A pane may switch workloads without replacing its terminal client or buffer.
function M.agent_workload_identity(buf, job)
    local workload = M.agent_workload(buf, job)
    if not workload then
        return workload
    end
    local command = workload.command or ""
    return string.format("%s:%d:%s:%s", workload.pid or "", #command, command, workload.title or "")
end

local function notify_view(pattern, data)
    local notified, err = pcall(vim.api.nvim_exec_autocmds, "User", {
        pattern = pattern,
        modeline = false,
        data = data,
    })
    if not notified then
        log.warn(pattern .. ": " .. tostring(err))
    end
end

local function unchanged_placeholder(buf, target)
    return target ~= nil
        and layout_targets[buf] == target
        and placeholder_buffer.is_unchanged(buf, target)
end

function M.remember_layout_target(buf, owner, id)
    vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = buf,
        once = true,
        callback = function()
            layout_targets[buf] = nil
        end,
    })
    local target = {
        owner = owner,
        id = id,
        tick = vim.api.nvim_buf_get_changedtick(buf),
        buftype = "nofile",
        bufhidden = "hide",
    }
    -- Track an unsafe slot without adopting it if it later looks pristine.
    if not placeholder_buffer.is_unchanged(buf, target) then
        target.tick = nil
    end
    layout_targets[buf] = target
end

function M.snapshot_identity(buf, owner)
    local target = layout_targets[buf]
    if target and target.owner == owner and unchanged_placeholder(buf, target) then
        return target.id
    end
    return M.focus_identity(buf, owner)
end

local function display(action, record, kind, existing, reconnect, placement)
    local origin = vim.api.nvim_get_current_win()
    local buf, opened_win, opened_tab, editor, association
    local reconnect_tick, reconnect_installed
    local reconnect_listed, reconnect_hidden = false, ""
    local function owns_reconnect_buffer()
        if not vim.api.nvim_buf_is_loaded(buf) or views[buf] ~= association then
            return false
        end
        local options = vim.bo[buf]
        if options.buflisted ~= reconnect_listed or options.bufhidden ~= reconnect_hidden then
            return false
        end
        if association and association.job then
            return options.buftype == "terminal"
                and options.channel == association.job
                and not options.modified
                and not options.modifiable
                and not options.readonly
        end
        return buffer.is_pristine(buf)
            and options.buftype == ""
            and vim.api.nvim_buf_get_changedtick(buf) == reconnect_tick
    end
    local function check_reconnect_buffer()
        if not owns_reconnect_buffer() then
            error("the new terminal attachment buffer changed")
        end
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            if not reconnect_installed or win ~= reconnect.win then
                error("the new terminal attachment buffer is in use")
            end
        end
    end
    local ok, err = pcall(function()
        if reconnect then
            if not reconnect.placeholder then
                vim.api.nvim_set_current_win(reconnect.win)
            end
            -- Record the scratch tick before making it listed triggers BufAdd.
            buf = vim.api.nvim_create_buf(false, false)
            reconnect_tick = vim.api.nvim_buf_get_changedtick(buf)
            check_reconnect_buffer()
            reconnect_listed = true
            vim.bo[buf].buflisted = true
            if
                vim.api.nvim_win_get_buf(reconnect.win) ~= reconnect.buf
                or (reconnect.placeholder and not reconnect.placeholder())
            then
                error("the previous terminal view changed")
            end
            check_reconnect_buffer()
            reconnect_installed = true
            vim.api.nvim_win_set_buf(reconnect.win, buf)
            check_reconnect_buffer()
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
            editor = require("sess.editor")
            local prepared, prepare_err = editor.prepare_sidebar()
            if not prepared then
                error(prepare_err, 0)
            end
            if vim.api.nvim_get_current_win() ~= win or vim.api.nvim_get_current_buf() ~= buf then
                error("the terminal window changed before attachment")
            end
        end
        if existing then
            vim.api.nvim_win_set_buf(0, existing)
            vim.api.nvim_buf_delete(buf, {})
            vim.bo[existing].buflisted = true
            return
        end
        local session = state.get_current_session()
        local root = session and session.id == record.owner and session.metadata.cwd or nil
        association = {
            record = record,
            kind = kind,
            root = root,
            cwd = record.cwd or record.start_cwd or root,
        }
        remember_view(buf, association)
        reconnect_hidden = "hide"
        vim.bo[buf].bufhidden = "hide"
        local function run_action()
            if vim.api.nvim_get_current_buf() ~= buf then
                error("the terminal view changed before attachment")
            end
            if reconnect then
                check_reconnect_buffer()
            end
            action(buf, association)
        end
        if reconnect and reconnect.placeholder then
            -- Install the buffer before nvim_win_call: changing buffers inside
            -- that call can change the selected window of an inactive tab.
            vim.api.nvim_win_call(reconnect.win, run_action)
        else
            run_action()
        end
        if
            reconnect
            and (
                not vim.api.nvim_win_is_valid(reconnect.win)
                or vim.api.nvim_win_get_buf(reconnect.win) ~= buf
            )
        then
            error("the terminal window changed before attachment completed")
        end
    end)
    if not ok then
        if
            reconnect_installed
            and vim.api.nvim_win_is_valid(reconnect.win)
            and vim.api.nvim_win_get_buf(reconnect.win) == buf
            and owns_reconnect_buffer()
        then
            pcall(vim.api.nvim_win_set_buf, reconnect.win, reconnect.buf)
        end
        if
            opened_win
            and vim.api.nvim_win_is_valid(opened_win)
            and vim.api.nvim_win_get_buf(opened_win) == buf
        then
            if
                opened_tab
                and vim.api.nvim_win_get_tabpage(opened_win) == opened_tab
                and editor
                and editor.sidebar_window(opened_tab)
                and #vim.api.nvim_tabpage_list_wins(opened_tab) == 2
            then
                -- Both splits belong to this operation. Close the tab rather
                -- than leave its sidebar as the only window during rollback.
                pcall(vim.cmd, {
                    cmd = "tabclose",
                    count = vim.api.nvim_tabpage_get_number(opened_tab),
                })
            end
            if
                vim.api.nvim_win_is_valid(opened_win)
                and vim.api.nvim_win_get_buf(opened_win) == buf
            then
                pcall(vim.api.nvim_win_close, opened_win, true)
            end
        end
        if buf and vim.api.nvim_buf_is_valid(buf) then
            if not reconnect then
                pcall(vim.api.nvim_buf_delete, buf, { force = true })
            elseif owns_reconnect_buffer() and #vim.fn.win_findbuf(buf) == 0 then
                local force = association ~= nil and association.job ~= nil
                local removed, delete_err = pcall(vim.api.nvim_buf_delete, buf, { force = force })
                if not removed then
                    err = tostring(err)
                        .. "; could not remove terminal attachment buffer: "
                        .. tostring(delete_err)
                end
            else
                if association and not association.job and views[buf] == association then
                    forget_view(buf)
                end
                err = tostring(err) .. "; retained changed terminal attachment buffer " .. buf
            end
        end
        if vim.api.nvim_win_is_valid(origin) then
            pcall(vim.api.nvim_set_current_win, origin)
        end
        return false, tostring(err)
    end
    if
        reconnect
        and not reconnect.placeholder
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

-- Local editor view evidence only. A missing association says nothing about
-- clients elsewhere. Do not query tmux or restore a view for inventory.
function M.inventory_facts(records)
    local facts = {}
    for buf, association in pairs(views) do
        local record = records[association.record.name]
        if record and vim.api.nvim_buf_is_loaded(buf) and tmux.same(record, association.record) then
            local fact = facts[record.name] or {}
            if record.running then
                if
                    (association.kind == "browse" or association.kind == "output")
                    and #vim.fn.win_findbuf(buf) > 0
                then
                    fact.view = "scrollback"
                elseif association.kind == "live" then
                    if
                        not association.completed
                        and not association.exited
                        and association.job == vim.b[buf].terminal_job_id
                        and active(association)
                        and views[buf] == association
                    then
                        fact.view = fact.view == "scrollback" and fact.view or "attached"
                        fact.cwd = association.reported_directory or fact.cwd
                    elseif association.exited and not fact.view then
                        fact.view = "detached"
                    end
                end
            elseif association.kind == "history" and #vim.fn.win_findbuf(buf) > 0 then
                fact.view = "history"
            end
            facts[record.name] = fact
        end
    end
    return facts
end

local function follow_pane_cwd(buf, cwd)
    -- :lcd expands environment variables even with file magic disabled.
    if not opts.terminal_follow_cwd_enabled() or not path.is_absolute(cwd) or cwd:find("[%c$]") then
        return
    end
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        pcall(vim.api.nvim_win_call, win, function()
            -- nvim_win_call does not switch the process CWD to the target window's.
            if vim.api.nvim_get_current_buf() ~= buf or vim.fn.getcwd(0, 0) == cwd then
                return
            end
            -- The pane directory can disappear between the tmux reply and :lcd.
            if vim.fn.isdirectory(cwd) ~= 1 then
                return
            end
            vim.cmd.lcd({
                args = { cwd },
                magic = { file = false, bar = false },
                mods = { noautocmd = true },
            })
        end)
    end
end

local function watch_pane(buf, association, urgent)
    -- An exit check supersedes any pending poll, including an in-flight reply.
    local ticket = {}
    association.watch = ticket
    local function is_current_check()
        return views[buf] == association
            and association.watch == ticket
            and vim.v.exiting == vim.NIL
    end
    vim.defer_fn(function()
        if not is_current_check() then
            return
        end
        if scope.is_busy() then
            watch_pane(buf, association, urgent)
            return
        end
        local client_active = active(association)
        -- A client exit alone does not mean the workload finished.
        tmux.check_completion(association.record, function(completed, record, checked)
            if not is_current_check() then
                return
            end
            if scope.is_busy() then
                watch_pane(buf, association, urgent)
                return
            end
            local previous = association.workload
            local previous_directory, previous_program =
                association.reported_directory, association.program
            -- Display evidence expires on any failed check. Do not use the
            -- launch/recovery directory (association.cwd) as a reported path.
            local observed_record = not association.exited and record or nil
            association.reported_directory = observed_record and observed_record.cwd or nil
            association.program = foreground_program(observed_record)
            if checked then
                association.workload = not association.exited
                        and record
                        and record.running
                        and record
                    or nil
            end
            local workload = association.workload
            local tick = vim.api.nvim_buf_get_changedtick(buf)
            local incarnation_changed = (previous and previous.server)
                    ~= (workload and workload.server)
                or (previous and previous.pid) ~= (workload and workload.pid)
            local changed = tick ~= association.changedtick
                or incarnation_changed
                or (previous and previous.command) ~= (workload and workload.command)
                or (previous and previous.title) ~= (workload and workload.title)
            association.changedtick = tick
            if completed then
                if auto_closes(association.record) then
                    close_completed(buf, association)
                else
                    mark_completed(association)
                end
            elseif client_active then
                watch_pane(buf, association)
            elseif urgent and not checked then
                -- The tmux server may still be shutting down. Retry once.
                watch_pane(buf, association)
            end
            if record and client_active and not association.exited then
                follow_pane_cwd(buf, record.cwd)
            end
            if record and record.cwd and record.cwd ~= association.cwd then
                association.cwd = record.cwd
                notify_view("SessTerminalViewDirectoryChanged")
            end
            local sample = record and recovery.observe(record)
            if sample and not vim.deep_equal(sample, association.recovery_observation) then
                local saved, err, current_sample, lock_diagnostic =
                    recovery.checkpoint(record, sample)
                if lock_diagnostic then
                    log.warn(lock_diagnostic)
                end
                if saved then
                    association.recovery_observation = current_sample
                    association.recovery_error = nil
                elseif association.recovery_error ~= err then
                    association.recovery_error = err
                    log.warn("could not checkpoint persistent terminal: " .. tostring(err))
                end
            end
            local event_data = {
                buf = buf,
                owner = association.record.owner,
                id = association.record.id,
                directory_changed = previous_directory ~= association.reported_directory,
                workload_changed = incarnation_changed or completed,
            }
            if previous_program ~= association.program then
                notify_view("SessTerminalViewProgramChanged", event_data)
            elseif event_data.directory_changed then
                notify_view("SessTmuxTerminalDirectoryChanged", event_data)
            end
            if event_data.workload_changed then
                -- Unlike a view change, this can invalidate a picker row's action proof.
                notify_view("SessTerminalWorkloadChanged", event_data)
            end
            if changed then
                notify_view("SessTerminalViewChanged")
            end
        end, not client_active)
    end, urgent and 25 or 500)
end

local function existing_view(record)
    local reconnect
    for buf, association in pairs(views) do
        if
            association.kind == "live"
            and vim.api.nvim_buf_is_loaded(buf)
            and tmux.same(record, association.record)
        then
            if active(association) then
                local attached, err = tmux.attached(record, association.pid)
                if attached then
                    return buf
                elseif err then
                    return nil, nil, err
                end
            end
            local win = vim.fn.win_findbuf(buf)[1]
            if win then
                reconnect = { buf = buf, win = win }
            end
        end
    end
    return nil, reconnect
end

local function render_capture(buf, content, ready, pager, configure)
    local eventignore = vim.o.eventignore
    if pager then
        vim.opt.eventignore:append({ "TermOpen", "TermClose" })
    end
    local channel
    local rendered = false
    local ok, err = pcall(function()
        channel = vim.api.nvim_open_term(buf, {})
        if configure then
            -- Opening a terminal resets some window options. Restore them and
            -- flush the layout before sending text so libvterm uses text width.
            configure(buf)
            vim.cmd.redraw()
        end
        -- Allow for the visible pane and reflow when a capture came from a
        -- wider client than this editor. Tmux remains the bound on input.
        vim.bo[buf].scrollback = 100000
        if ready then
            local attached = vim.api.nvim_buf_attach(buf, false, {
                on_lines = function()
                    vim.schedule(function()
                        if rendered then
                            ready()
                        end
                    end)
                    return true
                end,
            })
            if not attached then
                error("could not track terminal scrollback output")
            end
        end
        vim.api.nvim_chan_send(channel, content)
    end)
    if pager then
        local closed, result = true, 1
        if channel and channel > 0 then
            closed, result = pcall(vim.fn.chanclose, channel)
        end
        vim.o.eventignore = eventignore
        if ok and (not closed or result ~= 1) then
            error("could not close the scrollback renderer")
        end
    end
    if not ok then
        error(err)
    end
    rendered = true
end

local function shows(win, buf)
    return vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf
end

local attach

local function with_hidden(buf, action)
    local previous = vim.bo[buf].bufhidden
    vim.bo[buf].bufhidden = "hide"
    local ok, result, err = pcall(action)
    if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].bufhidden == "hide" then
        vim.bo[buf].bufhidden = previous
    end
    if not ok then
        return false, tostring(result)
    end
    return result, err
end

function M.resume_history(win, buf, insert, validate)
    local history = views[buf]
    if not history or history.kind ~= "browse" or not shows(win, buf) then
        return false, "the terminal history window changed"
    end
    local resolve = validate or function()
        return tmux.resolve(history.record)
    end
    local record, err = resolve()
    if not record then
        return false, err
    end
    if not record.running then
        return false, "the workload has completed; it is no longer a running terminal"
    end
    local live, _, probe_err = existing_view(record)
    if validate then
        record, err = resolve()
        if not record then
            return false, err
        end
    end
    if probe_err then
        return false, probe_err
    end
    if not shows(win, buf) then
        return false, "the terminal history window changed"
    end
    local resumed
    resumed, err = with_hidden(buf, function()
        if live then
            vim.api.nvim_win_set_buf(win, live)
            return shows(win, live), "the terminal window changed before live input resumed"
        end
        return attach(record, { win = win, buf = buf }, nil, true, validate)
    end)
    if not resumed then
        return false, err
    end
    local resumed_buf = vim.api.nvim_win_get_buf(win)
    if
        vim.api.nvim_buf_is_valid(buf)
        and not vim.bo[buf].modified
        and #vim.fn.win_findbuf(buf) == 0
    then
        local deleted, delete_err = pcall(vim.api.nvim_buf_delete, buf, { force = true })
        if not deleted then
            log.warn("could not close persistent terminal scrollback: " .. tostring(delete_err))
        end
    end
    if insert and shows(win, resumed_buf) and vim.api.nvim_get_current_win() == win then
        vim.cmd.startinsert()
    end
    return true
end

local wheel_up = "<ScrollWheelUp>"
local function replay_wheel()
    vim.api.nvim_feedkeys(vim.keycode(wheel_up), "in", false)
end

-- Copy effective window-local values, not global defaults or terminal-mode
-- scrolling controls. Buffer decorations (signs/extmarks) remain independent.
local history_options = {
    "number",
    "relativenumber",
    "numberwidth",
    "signcolumn",
    "foldcolumn",
    "statuscolumn",
    "wrap",
    "linebreak",
    "breakindent",
    "breakindentopt",
    "showbreak",
    "smoothscroll",
    "list",
    "listchars",
    "fillchars",
    "conceallevel",
    "concealcursor",
    "winbar",
    "winhighlight",
    "cursorline",
    "cursorlineopt",
    "cursorcolumn",
    "colorcolumn",
}

local function text_width(win)
    return math.max(1, vim.api.nvim_win_get_width(win) - vim.fn.getwininfo(win)[1].textoff)
end

-- A closed renderer cannot reflow itself. Map a browsing character by its
-- ordinal in the rendered non-whitespace stream, not by physical row number.
-- Whitespace at wrap boundaries may be trimmed by libvterm; only anchor an
-- actual non-whitespace byte and compare the whole stream before mapping.
-- When mapping fails, keep the saved view, relative to the end only if
-- the cursor was on the last row.
local function browsing_anchor(lines, saved)
    local stream, offset = {}, 0
    local ordinal
    for row, line in ipairs(lines) do
        if row == saved.lnum then
            local column = saved.col + 1
            if line:sub(column, column):match("%S") then
                ordinal = offset + #line:sub(1, column):gsub("%s", "")
            end
        end
        local text = line:gsub("%s", "")
        offset = offset + #text
        stream[#stream + 1] = text
    end
    return {
        stream = table.concat(stream),
        ordinal = ordinal,
        last = saved.lnum == #lines and #lines or nil,
    }
end

local function nonblank_position(lines, anchor)
    if not anchor.ordinal then
        return
    end
    local stream = {}
    for i, line in ipairs(lines) do
        stream[i] = line:gsub("%s", "")
    end
    if table.concat(stream) ~= anchor.stream then
        return
    end
    local offset = 0
    for row, line in ipairs(lines) do
        local next_offset = offset + #stream[row]
        if next_offset >= anchor.ordinal then
            for column in line:gmatch("()%S") do
                offset = offset + 1
                if offset == anchor.ordinal then
                    return row, column - 1
                end
            end
        end
        offset = next_offset
    end
end

local function restore_browsing(buf, saved, anchor)
    if anchor.ordinal then
        local row, col = nonblank_position(vim.api.nvim_buf_get_lines(buf, 0, -1, false), anchor)
        if row then
            local screen_row = saved.lnum - saved.topline
            saved.lnum = row
            saved.col = col
            saved.topline = math.max(1, row - screen_row)
            vim.fn.winrestview(saved)
            return
        end
    end
    if anchor.last then
        local delta = vim.api.nvim_buf_line_count(buf) - anchor.last
        saved.lnum = saved.lnum + delta
        saved.topline = math.max(1, saved.topline + delta)
    end
    vim.fn.winrestview(saved)
end

local function tab_stop(cell, width)
    -- HT stops at the last cell if there is no further tab stop in the row.
    return math.max(cell, math.min(cell + 8 - cell % 8, width - 1))
end

local function expand_tabs(line, width)
    local pieces, tabs, start, cells, bytes = {}, {}, 1, 0, 0
    for tab in line:gmatch("()\t") do
        local text = line:sub(start, tab - 1)
        cells = cells + vim.fn.strdisplaywidth(text)
        local stop = tab_stop(cells, width)
        local spaces = stop - cells
        if spaces > 0 then
            tabs[bytes + #text] = spaces
        end
        pieces[#pieces + 1] = text .. string.rep(" ", spaces)
        cells = stop
        bytes = bytes + #text + spaces
        start = tab + 1
    end
    pieces[#pieces + 1] = line:sub(start)
    return table.concat(pieces), tabs
end

local function cell_to_byte(line, tabs, anchor)
    if line == "" then
        return 0
    end
    local x, character, width = anchor.x, anchor.character, anchor.width
    local lo, hi, col, last, match = 0, 0, 0, 0, nil
    local function consider(byte)
        if match ~= nil and match ~= byte then
            return false
        end
        match = byte
        return true
    end
    -- Neovim's widths (including user overrides) are not tmux grid widths.
    -- Track possible tmux columns, then use the cell text from the same
    -- snapshot to identify a unique byte. An empty cell string is padding.
    while col < #line do
        local spaces = tabs[col]
        last = col
        if spaces then
            local first_stop, last_stop = tab_stop(lo, width), tab_stop(hi, width)
            local padding = character == "" and x > lo and x < last_stop
            local start = x >= lo
                and x <= hi
                and character == string.rep(" ", tab_stop(x, width) - x)
                and character ~= ""
            if padding or start then
                if padding and first_stop ~= last_stop then
                    return
                end
                local byte = start and col or col + spaces - (first_stop - x)
                if byte < col or not consider(byte) then
                    return
                end
            end
            col = col + spaces
            last = col - 1
            lo, hi = first_stop, last_stop
        else
            local size = vim.fn.byteidx(line:sub(col + 1), 1)
            local glyph = line:sub(col + 1, col + size)
            local wide = size > 1
            if
                (
                    (character == glyph and x >= lo and x <= hi)
                    or (wide and character == "" and x > lo and x <= hi + 1)
                ) and not consider(col)
            then
                return
            end
            lo, hi = lo + 1, math.min(width, hi + (wide and 2 or 1))
            col = col + size
        end
    end
    if x == width then
        return last -- pending wrap
    end
    if x >= lo and character:match("^ *$") and not consider(last) then
        return
    end
    return match
end

local function last_text_row(lines)
    local row = #lines
    while row > 0 and lines[row] == "" do
        row = row - 1
    end
    return row
end

local function capture_position(lines, anchor, width)
    local source, rendered, cursor_tabs = {}, {}, {}
    for i, line in ipairs(anchor.rows) do
        if line:find("\t", 1, true) then
            local expanded, tabs = expand_tabs(line, anchor.width)
            line = expanded
            if i == anchor.row then
                cursor_tabs = tabs
            end
        end
        source[i] = line:gsub(" +$", "")
    end
    for i, line in ipairs(lines) do
        rendered[i] = line:gsub(" +$", "")
    end
    local line = source[anchor.row]
    local col = cell_to_byte(line, cursor_tabs, anchor)
    if col == nil then
        return
    end
    if width == anchor.width then
        -- Earlier history may gain/lose rows when joined and rendered. Align
        -- from the last text row and verify the whole visible pane instead.
        local delta = last_text_row(rendered) - last_text_row(source)
        local matches = true
        for i = anchor.row - anchor.y, #source do
            if source[i] ~= rendered[i + delta] then
                matches = false
                break
            end
        end
        if matches then
            return anchor.row + delta, col
        end
    end
    if line == "" then
        return -- empty rows do not have a text position to track through reflow
    end
    -- Preserve whitespace positions too if only the row breaks have changed.
    if table.concat(source) == table.concat(rendered) then
        local offset = col
        for i = 1, anchor.row - 1 do
            offset = offset + #source[i]
        end
        for row, text in ipairs(rendered) do
            if offset < #text then
                return row, offset
            end
            offset = offset - #text
        end
    end
    -- Wrapping can change unrelated whitespace. For a cursor in a gap,
    -- map its next nonblank byte and verify that the whole gap is intact.
    local right = line:find("%S", col + 1)
    if not right then
        return
    end
    local row, next_col =
        nonblank_position(rendered, browsing_anchor(source, { lnum = anchor.row, col = right - 1 }))
    if not row or right == col + 1 then
        return row, next_col
    end
    local left = col
    while left > 0 and line:sub(left, left):match("%s") do
        left = left - 1
    end
    local span = right - left
    if
        left > 0
        and next_col >= span
        and rendered[row]:sub(next_col + 1 - span, next_col + 1) == line:sub(left, right)
    then
        return row, next_col - (right - 1 - col)
    end
end

local function restore_entry(win, buf, anchor)
    if anchor then
        local row, col =
            capture_position(vim.api.nvim_buf_get_lines(buf, 0, -1, false), anchor, text_width(win))
        if row then
            local screen_row = math.min(anchor.y, vim.api.nvim_win_get_height(win) - 1)
            vim.fn.winrestview({
                lnum = row,
                col = col,
                curswant = vim.fn.virtcol({ row, col + 1 }, true)[1] - 1,
                topline = math.max(1, row - screen_row),
            })
            return
        end
    end
    vim.cmd.normal({ args = { "G" }, bang = true })
end

local function restore_capture_text(buf, lines)
    local options = vim.bo[buf]
    local modifiable = options.modifiable
    options.modifiable = true
    local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, lines)
    options.modifiable = modifiable
    if not ok then
        error(err)
    end
    options.modified = false
end

local function window_display(win)
    local display = {}
    for _, name in ipairs(history_options) do
        display[name] = vim.wo[win][name]
    end
    return function(buf)
        assert(shows(win, buf), "the terminal window changed before applying the history layout")
        -- Scope writes to the displayed buffer. Writing via vim.wo[win]
        -- alone also changes the defaults for new buffers for local options.
        local local_options = vim.wo[win][0]
        for name, value in pairs(display) do
            local_options[name] = value
        end
    end
end

local function browse_history(win, live, association, content, anchor, wheel, leave_terminal)
    local configure = window_display(win)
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
        local swapped, swap_err = with_hidden(live, function()
            vim.api.nvim_win_set_buf(win, buf)
            return shows(win, buf), "the terminal window changed before history was displayed"
        end)
        assert(swapped, swap_err)
        configure(buf)
        vim.api.nvim_buf_set_name(
            buf,
            ("[Sess scrollback %s:%d]"):format(association.record.id:sub(1, 8), buf)
        )
        content = content:gsub("\n$", "")
        local entered = false
        render_capture(buf, content, function()
            if not shows(win, buf) then
                return
            end
            vim.api.nvim_win_call(win, function()
                restore_entry(win, buf, anchor)
            end)
            entered = true
            if
                wheel
                and vim.api.nvim_get_current_win() == win
                and vim.fn.getmousepos().winid == win
            then
                replay_wheel()
            end
        end, true, configure)
        local width = text_width(win)
        local warned_width
        local attempt = 0

        local function reflow()
            if not entered or scope.is_busy() or not shows(win, buf) or vim.bo[buf].modified then
                return
            end
            local resized = text_width(win)
            if resized ~= warned_width then
                warned_width = nil
            end
            if resized == width then
                return
            end
            attempt = attempt + 1
            local current_attempt = attempt
            local redrawn, redraw_err = pcall(vim.api.nvim_win_call, win, function()
                local saved = vim.fn.winsaveview()
                local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
                local anchor = browsing_anchor(lines, saved)
                local tick = vim.api.nvim_buf_get_changedtick(buf)
                local redisplay = window_display(win)
                local rendered, render_err = pcall(render_capture, buf, content, function()
                    if shows(win, buf) then
                        vim.api.nvim_win_call(win, function()
                            restore_browsing(buf, saved, anchor)
                        end)
                    end
                end, true, redisplay)
                if not rendered then
                    -- Reopening the terminal can clear the existing capture
                    -- even when no new output was sent. Put back its text and
                    -- view so the next attempt can use the same anchor.
                    if shows(win, buf) then
                        local changed = vim.api.nvim_buf_get_changedtick(buf) ~= tick
                        local function rollback()
                            if changed then
                                restore_capture_text(buf, lines)
                            end
                            redisplay(buf)
                            vim.fn.winrestview(saved)
                        end
                        local restored, restore_err = pcall(rollback)
                        if not restored then
                            error(
                                tostring(render_err)
                                    .. "; could not restore capture: "
                                    .. tostring(restore_err)
                            )
                        end
                        if changed then
                            -- Neovim may still flush the closed renderer on
                            -- its terminal refresh timer. Repair that update
                            -- too, unless a newer reflow has taken ownership.
                            vim.api.nvim_buf_attach(buf, false, {
                                on_lines = function()
                                    vim.schedule(function()
                                        if
                                            attempt == current_attempt
                                            and shows(win, buf)
                                            and not vim.bo[buf].modified
                                        then
                                            local repaired, repair_err =
                                                pcall(vim.api.nvim_win_call, win, rollback)
                                            if not repaired then
                                                log.warn(
                                                    "persistent terminal scrollback: could not restore capture: "
                                                        .. tostring(repair_err)
                                                )
                                            end
                                        end
                                    end)
                                    return true
                                end,
                            })
                        end
                    end
                    error(render_err)
                end
                width = text_width(win)
            end)
            if redrawn then
                warned_width = nil
            elseif not warned_width then
                warned_width = resized
                log.warn("persistent terminal scrollback: " .. tostring(redraw_err))
            end
        end
        -- Content-dependent gutters (signs/statuscolumn) can change textoff
        -- without WinResized or any buffer event. Observe the actual layout,
        -- guarded like resize handling, only while the owning view exists.
        local observer = assert(vim.uv.new_timer())
        local observers = { vim.api.nvim_create_autocmd("WinResized", { callback = reflow }) }
        local function stop_observing()
            observer:stop()
            observer:close()
            for _, id in ipairs(observers) do
                pcall(vim.api.nvim_del_autocmd, id)
            end
        end
        observers[#observers + 1] = vim.api.nvim_create_autocmd("BufWipeout", {
            buffer = buf,
            callback = stop_observing,
        })
        observers[#observers + 1] = vim.api.nvim_create_autocmd("WinClosed", {
            pattern = tostring(win),
            callback = stop_observing,
        })
        observer:start(100, 100, vim.schedule_wrap(reflow))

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
        vim.api.nvim_create_autocmd({ "WinEnter", "BufEnter" }, {
            buffer = buf,
            callback = function()
                -- Switching from another terminal can carry Terminal mode into
                -- history without TermEnter. Input would wipe its closed renderer.
                if vim.api.nvim_get_mode().mode == "t" then
                    vim.cmd.stopinsert()
                end
            end,
        })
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
    local pending = {}
    local function can_browse()
        return not association.completed and not association.exited and not scope.is_busy()
    end
    local function browse(wheel)
        local win = vim.api.nvim_get_current_win()
        local mode = vim.api.nvim_get_mode().mode
        local revision = scope.revision()
        local function finish(content, err, anchor)
            if
                not shows(win, buf)
                or vim.api.nvim_get_current_win() ~= win
                or views[buf] ~= association
                or vim.api.nvim_get_mode().mode ~= mode
                or scope.revision() ~= revision
            then
                return
            end
            if content and can_browse() then
                local opened
                opened, err =
                    browse_history(win, buf, association, content, anchor, wheel, mode == "t")
                if opened then
                    return
                end
            end
            if err then
                log.warn("persistent terminal scrollback: " .. err)
            end
            if wheel then
                replay_wheel()
            end
        end
        if not can_browse() or (wheel and vim.fn.getmousepos().winid ~= win) then
            if wheel then
                replay_wheel()
            end
        elseif wheel then
            finish(tmux.capture_scrollback(association.record, true))
        elseif not pending[win] then
            local request = {}
            pending[win] = request
            local cancel = vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave", "TermEnter" }, {
                buffer = buf,
                once = true,
                callback = function()
                    request.cancelled = true
                end,
            })
            tmux.capture_scrollback_async(association.record, function(content, err, anchor)
                pcall(vim.api.nvim_del_autocmd, cancel)
                if pending[win] == request then
                    pending[win] = nil
                    if not request.cancelled then
                        finish(content, err, anchor)
                    end
                end
            end)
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

attach = function(record, reconnect, placement, show_completed, validate)
    local argv, attach_err = tmux.attach(record)
    if not argv then
        return false, attach_err
    end
    return display(function(buf, association)
        if validate then
            -- Buffer and window callbacks can invalidate the owner while installing the view.
            local actual, selection_err = validate()
            if not actual then
                error(selection_err, 0)
            end
        end
        local job = vim.fn.jobstart(argv, {
            term = true,
            env = { TMUX = "", TMUX_PANE = "" },
            on_exit = function()
                association.exited = true
                association.workload = nil
                if views[buf] == association and association.watch and auto_closes(record) then
                    watch_pane(buf, association, true)
                end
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
        if validate then
            -- The client can finish attaching just before this workload exits.
            -- Keep the check inside display()'s rollback boundary.
            local actual, selection_err = validate()
            if not actual then
                error(selection_err, 0)
            end
        end
        if not attached or (validate and not active(association)) then
            error(client_err or "the tmux client could not attach to the terminal")
        end
        if show_completed and not validate then
            local current = tmux.resolve(record)
            if current and not current.running then
                -- A dead pane may still have the dimensions it had before this client attached.
                error("the persistent terminal completed before its view was ready")
            end
        end
        association.workload = not association.exited and record or nil
        association.changedtick = vim.api.nvim_buf_get_changedtick(buf)
        map_scrollback(buf, association)
        watch_pane(buf, association, auto_closes(record) and association.exited)
    end, record, "live", nil, reconnect, placement)
end

local function show_capture(record, label, placement, validate)
    local completed = label == "completed"
    local capture = (completed or (validate and not record.running)) and tmux.capture
        or tmux.capture_history
    local content, err = capture(record)
    if validate then
        local actual, selection_err = validate()
        if not actual then
            return false, selection_err
        end
    end
    local description = record.running and "terminal output" or "retained terminal output"
    if not content then
        return false, err or (description .. " is unavailable")
    end
    if validate then
        if type(content) ~= "string" or content:find("\0", 1, true) then
            return false, description .. " is corrupt"
        end
        if not content:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):find("%S") then
            return false, "no " .. description
        end
    end
    local kind = completed and "live" or (label == "output" and "output" or "history")
    return display(function(buf, association)
        vim.api.nvim_buf_set_name(buf, ("[Sess %s %s:%d]"):format(label, record.id:sub(1, 8), buf))
        render_capture(
            buf,
            completed and (content .. "\r\n" .. tmux.completion_prompt) or content,
            nil,
            validate ~= nil
        )
        if completed then
            mark_completed(association)
        elseif validate then
            vim.bo[buf].modifiable = false
            vim.bo[buf].readonly = true
        end
    end, record, kind, nil, nil, placement)
end

function M.open(expected, options)
    options = options or {}
    local resolve = options.validate or function()
        return tmux.resolve(expected)
    end
    local record, err = resolve()
    if not record then
        return false, err
    end
    if record.running then
        local existing, reconnect, probe_err = existing_view(record)
        if options.validate then
            record, err = resolve()
            if not record then
                return false, err
            end
        end
        if probe_err then
            return false, probe_err
        end
        for buf, association in pairs(views) do
            if association.kind == "browse" and tmux.same(record, association.record) then
                local win = vim.fn.win_findbuf(buf)[1]
                if win and (not existing or #vim.fn.win_findbuf(existing) == 0) then
                    if options.focus then
                        if not options.validate then
                            vim.api.nvim_set_current_win(win)
                            return M.resume_history(win, buf)
                        end
                        local resumed, resume_err =
                            M.resume_history(win, buf, nil, options.validate)
                        if resumed then
                            vim.api.nvim_set_current_win(win)
                        end
                        return resumed, resume_err
                    end
                    return true
                end
            end
        end
        if existing then
            local windows = vim.fn.win_findbuf(existing)
            if #windows > 0 then
                if options.focus then
                    vim.api.nvim_set_current_win(windows[1])
                end
                return true
            end
            return display(nil, record, "live", existing, nil, options.placement)
        end

        local opened, open_err = attach(
            record,
            reconnect,
            options.placement,
            options.completed == "dismiss",
            options.validate
        )
        if opened then
            return true
        elseif options.validate then
            local _, selection_err = resolve()
            return false, selection_err or open_err
        end
        -- A short-lived command can finish before the client attaches.
        local completed = tmux.resolve(record)
        if not completed or completed.running then
            return false, open_err
        end
        record = completed
    end
    if options.completed == "dismiss" and not auto_closes(record) then
        return show_capture(record, "completed", options.placement)
    elseif options.completed == "history" then
        return M.history(record)
    elseif options.completed == "error" then
        return false, "the persistent terminal has exited"
    end
    return true
end

function M.history(record)
    return show_capture(record, "history")
end

function M.snapshot_output(record, validate)
    return show_capture(record, record.running and "output" or "history", nil, validate)
end

local function restore_target(expected, placeholder, diagnostics, validate)
    local api = vim.api
    local target = layout_targets[placeholder]
    local function unchanged()
        return unchanged_placeholder(placeholder, target)
    end
    local function still_placeholder(win)
        return api.nvim_win_is_valid(win)
            and api.nvim_win_get_buf(win) == placeholder
            and unchanged()
    end
    local win = api.nvim_get_current_win()
    if api.nvim_win_get_buf(win) ~= placeholder then
        win = vim.fn.win_findbuf(placeholder)[1]
    end
    if not win or not still_placeholder(win) then
        return false, "the terminal layout placeholder is no longer available"
    end

    local record, err
    if validate then
        record, err = validate()
    else
        record, err = tmux.resolve(expected)
    end
    if not record or not record.running then
        return false, err or "the persistent terminal is no longer running"
    end
    local buf, _, probe_err = existing_view(record)
    if probe_err then
        return false, probe_err
    end
    if not buf then
        local opened, attach_err = attach(
            record,
            { buf = placeholder, win = win, placeholder = unchanged },
            nil,
            true,
            validate
        )
        if not opened then
            return false, attach_err
        end
        buf = api.nvim_win_get_buf(win)
    end

    for _, target_win in ipairs(vim.fn.win_findbuf(placeholder)) do
        if not still_placeholder(target_win) or not api.nvim_buf_is_loaded(buf) then
            return false, "the terminal layout placeholder or view changed during attachment"
        end
        api.nvim_win_set_buf(target_win, buf)
        if not api.nvim_win_is_valid(target_win) or api.nvim_win_get_buf(target_win) ~= buf then
            return false, "the terminal layout window changed during attachment"
        end
    end
    if api.nvim_buf_is_loaded(buf) then
        vim.bo[buf].buflisted = true
    end
    if unchanged() and #vim.fn.win_findbuf(placeholder) == 0 then
        local removed, err = pcall(api.nvim_buf_delete, placeholder, {})
        if not removed then
            diagnostics[#diagnostics + 1] = "failed to remove terminal layout placeholder "
                .. target.id
                .. ": "
                .. tostring(err)
        end
    end
    return true
end

local function retry_hint(owner)
    return "; retry with :Sess load " .. owner .. " (see :Sess diagnostics)"
end

function M.reconcile(owner, diagnostics, resolve_selection)
    local targets = {}
    for buf, target in pairs(layout_targets) do
        if target.owner == owner and #vim.fn.win_findbuf(buf) > 0 then
            -- Keep repurposed slots so retry won't open a new tab for them.
            -- Use false for duplicate slots; nil means no saved slot is visible.
            if targets[target.id] == nil then
                targets[target.id] = buf
            else
                targets[target.id] = false
            end
        end
    end
    local ids = vim.tbl_keys(targets)
    table.sort(ids)
    local records, err, warnings = tmux.discover(owner)
    if not records then
        local affected_ids = {}
        for _, id in ipairs(ids) do
            affected_ids[id] = true
        end
        for buf, association in pairs(views) do
            if
                association.kind == "live"
                and association.record.owner == owner
                and vim.api.nvim_buf_is_valid(buf)
            then
                affected_ids[association.record.id] = true
            end
        end
        local unavailable = vim.tbl_keys(affected_ids)
        table.sort(unavailable)
        local subject = #unavailable > 0 and table.concat(unavailable, ", ") or owner
        diagnostics[#diagnostics + 1] = "persistent terminal discovery failed; status unavailable for "
            .. subject
            .. ": "
            .. err
            .. retry_hint(owner)
        return
    end
    vim.list_extend(diagnostics, warnings)
    table.sort(records, function(a, b)
        return tonumber(a.session:sub(2)) < tonumber(b.session:sub(2))
    end)
    local original = vim.api.nvim_get_current_win()
    local known, matched = {}, {}
    for _, record in ipairs(records) do
        if record.owner == owner then
            known[record.id] = true
            if record.running then
                local id = focus_identity(record)
                local placeholder = targets[id]
                local validate
                if resolve_selection then
                    validate = function()
                        return resolve_selection(record)
                    end
                end
                local ok, open_err
                if placeholder == nil then
                    ok, open_err = M.open(record, { validate = validate })
                elseif not matched[id] then
                    matched[id] = true
                    if placeholder == false then
                        ok, open_err = false, "multiple visible terminal layout placeholders"
                    else
                        local called
                        called, ok, open_err =
                            pcall(restore_target, record, placeholder, diagnostics, validate)
                        if not called then
                            open_err, ok = ok, false
                        end
                    end
                end
                if ok == false then
                    diagnostics[#diagnostics + 1] = "could not open persistent terminal "
                        .. (placeholder ~= nil and id or record.id)
                        .. ": "
                        .. tostring(open_err)
                        .. retry_hint(owner)
                end
            end
        end
    end
    for _, id in ipairs(ids) do
        if not matched[id] then
            diagnostics[#diagnostics + 1] = "persistent terminal layout status unavailable for "
                .. id
                .. ": no matching running workload was verified"
                .. retry_hint(owner)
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
            diagnostics[#diagnostics + 1] = "persistent terminal status unavailable for "
                .. record.id
                .. ": no matching workload was verified"
                .. retry_hint(owner)
        end
    end
    if vim.api.nvim_win_is_valid(original) then
        vim.api.nvim_set_current_win(original)
    end
end

return M
