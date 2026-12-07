local probe = {}
_G.terminal_probe = probe

local buf, win, job
local log = vim.env.SESS_PROBE_LOG
local event_names = {
    "BufWinLeave",
    "BufHidden",
    "BufLeave",
    "BufUnload",
    "BufDelete",
    "BufWipeout",
    "WinClosed",
    "QuitPre",
    "ExitPre",
    "VimLeavePre",
    "VimLeave",
    "TermClose",
}

vim.opt.laststatus = 0
vim.opt.showtabline = 0
vim.opt.scrollback = 100
vim.o.hidden = true
vim.opt.runtimepath:prepend(vim.env.SESS_PROBE_REPO)

function probe.attach(isolate)
    if job then
        vim.api.nvim_create_augroup("TerminalFeasibilityProbe", { clear = true })
        if vim.fn.jobwait({ job }, 0)[1] == -1 then
            vim.fn.jobstop(job)
        end
        vim.cmd.enew()
    end
    buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
    local argv = isolate and { "env", "-u", "TMUX", "-u", "TMUX_PANE" } or {}
    vim.list_extend(argv, { "tmux", "-S", vim.env.SESS_PROBE_SOCKET, "attach", "-t", "=work" })
    job = vim.fn.jobstart(argv, { term = true })
    assert(job > 0)
    vim.bo[buf].bufhidden = "hide"
    return probe.state()
end

function probe.state()
    local valid = vim.api.nvim_buf_is_valid(buf)
    local loaded = vim.api.nvim_buf_is_loaded(buf)
    local displayed = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf
    return {
        valid = valid,
        loaded = loaded,
        listed = valid and vim.bo[buf].buflisted,
        displayed = displayed,
        current = vim.api.nvim_get_current_win() == win and displayed,
        view = displayed and vim.api.nvim_win_call(win, vim.fn.winsaveview) or false,
        client = vim.fn.jobwait({ job }, 0)[1],
        nested = vim.env.TMUX ~= nil,
    }
end

function probe.lines()
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

function probe.attributes()
    vim.cmd.redraw()
    for lnum, line in ipairs(probe.lines()) do
        local column = line:find("^H150 UNDER PLAIN")
        if column then
            local function attr(col)
                local pos = vim.fn.screenpos(win, lnum, col)
                assert(pos.row > 0 and pos.col > 0)
                return vim.fn.screenattr(pos.row, pos.col)
            end
            return { attr(1), attr(6), attr(12) }
        end
    end
    return false
end

function probe.yank(pattern)
    vim.api.nvim_win_set_cursor(win, { 1, 0 })
    local line = vim.fn.search(pattern, "Wc")
    if line == 0 then
        return false
    end
    vim.cmd("normal! yy")
    return vim.fn.getreg('"')
end

local history_buf, history_win

function probe.open_history()
    local capture = vim.system({
        "tmux",
        "-S",
        vim.env.SESS_PROBE_SOCKET,
        "capture-pane",
        "-p",
        "-e",
        "-S",
        "-",
        "-t",
        "work:0.0",
    }):wait()
    assert(capture.code == 0, capture.stderr)
    vim.cmd.tabnew()
    history_buf, history_win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
    local channel = vim.api.nvim_open_term(history_buf, {})
    vim.bo[history_buf].scrollback = 200
    vim.api.nvim_chan_send(channel, capture.stdout)
    return history_buf
end

function probe.history_lines(target)
    return vim.api.nvim_buf_get_lines(target or history_buf, 0, -1, false)
end

function probe.inspect_history(marker)
    vim.api.nvim_win_set_cursor(history_win, { 1, 0 })
    local line = vim.fn.search(marker, "Wc")
    assert(line > 0)
    vim.cmd("normal! yyzt")
    vim.cmd.redraw()
    local attrs = {}
    for _, column in ipairs({ 1, 6, 12 }) do
        local position = vim.fn.screenpos(history_win, line, column)
        assert(position.row > 0 and position.col > 0)
        table.insert(attrs, vim.fn.screenattr(position.row, position.col))
    end
    return { text = vim.fn.getreg('"'), attrs = attrs }
end

function probe.queue_confirmation(action)
    vim.schedule(function()
        local selected =
            vim.fn.confirm(action .. " persistent terminal?", "&" .. action .. "\n&Cancel", 2)
        vim.fn.writefile({ tostring(selected) }, log .. ".result")
    end)
    return true
end

function probe.send(text)
    vim.api.nvim_chan_send(job, text .. "\r")
    return true
end

function probe.watch(cancel)
    local group = vim.api.nvim_create_augroup("TerminalFeasibilityProbe", { clear = true })
    vim.fn.writefile({}, log)
    vim.api.nvim_create_autocmd(event_names, {
        group = group,
        callback = function(event)
            if
                event.buf ~= buf
                and event.event ~= "WinClosed"
                and event.event ~= "QuitPre"
                and event.event ~= "ExitPre"
                and not event.event:match("^VimLeave")
            then
                return
            end
            local valid = vim.api.nvim_buf_is_valid(buf)
            local loaded = vim.api.nvim_buf_is_loaded(buf)
            local displayed = vim.api.nvim_win_is_valid(win)
                and vim.api.nvim_win_get_buf(win) == buf
            local entry = {
                event = event.event,
                valid = valid,
                loaded = loaded,
                displayed = displayed,
                channel = vim.api.nvim_get_chan_info(job).id ~= nil,
            }
            vim.fn.writefile({ vim.json.encode(entry) }, log, "a")
            if event.event == cancel then
                vim.cmd("throw 'PROBE_CANCEL'")
            end
        end,
    })
    return true
end

function probe.act(action, cancel)
    if action == "api-hidden-force" then
        vim.cmd.enew()
    elseif action == "wipe-on-hide" then
        vim.bo[buf].bufhidden = "wipe"
    end
    local before = probe.state()
    probe.watch(cancel)
    local ok, err = pcall(function()
        if action == "api" or action == "api-force" or action == "api-hidden-force" then
            vim.api.nvim_buf_delete(buf, { force = action ~= "api" })
        elseif action == "api-unload-force" then
            vim.api.nvim_buf_delete(buf, { force = true, unload = true })
        elseif action == "wipe-on-hide" then
            vim.cmd.enew()
        elseif action == "switch" then
            local editor = require("sess.editor")
            assert(editor.protected(function()
                editor.empty(vim.fn.getcwd())
            end))
        elseif action == "unload" then
            local api = require("sess.api")
            assert(api.session.unload(nil, {
                confirm = function()
                    if cancel == "Sess prompt" then
                        return "cancel"
                    end
                    return "stop"
                end,
            }))
        else
            vim.cmd(action)
        end
    end)
    local entries = vim.tbl_map(vim.json.decode, vim.fn.readfile(log))
    return { before = before, after = probe.state(), events = entries, ok = ok, error = err }
end

function probe.queue_action(action, cancel)
    vim.schedule(function()
        local ok, result = pcall(probe.act, action, cancel)
        vim.fn.writefile({ vim.json.encode({ ok = ok, result = result }) }, log .. ".result")
    end)
    return true
end

function probe.setup_session()
    local api = require("sess.api")
    if not api.state.current() then
        require("sess").setup()
        assert(api.session.create(vim.env.SESS_PROBE_CWD))
    end
    return true
end

function probe.setup_plugin(create)
    local api = require("sess.api")
    require("sess").setup({
        store_path = vim.env.SESS_PROBE_CWD .. "/store",
        smart_auto_load = "none",
        auto_save = true,
        sidebar = { enabled = false },
        tabline = { enabled = false },
    })
    require("sess.ui.command").setup()
    vim.o.shell = "/bin/sh"
    if create then
        assert(api.session.create(vim.env.SESS_PROBE_CWD, { id = "pty" }))
        vim.cmd("Sess term")
    else
        local ok, err, _, diagnostics = api.session.load("pty")
        assert(ok, err)
        assert(#diagnostics == 0, vim.inspect(diagnostics))
    end
    local matches = {}
    for _, window in ipairs(vim.api.nvim_list_wins()) do
        local candidate = vim.api.nvim_win_get_buf(window)
        if vim.bo[candidate].buftype == "terminal" then
            matches[#matches + 1] = window
        end
    end
    assert(#matches == 1, vim.inspect(matches))
    win = matches[1]
    buf = vim.api.nvim_win_get_buf(win)
    job = vim.b[buf].terminal_job_id
    vim.api.nvim_set_current_win(win)
    return probe.state()
end

function probe.queue_terminal_action(index)
    vim.schedule(function()
        local choices = { 1, index }
        local select = vim.ui.select
        vim.ui.select = function(items, _, callback)
            callback(items[table.remove(choices, 1)])
        end
        local ok, err = pcall(vim.cmd, "Sess terms")
        vim.ui.select = select
        vim.fn.writefile({ vim.json.encode({ ok = ok, error = err }) }, log .. ".result")
    end)
    return true
end
