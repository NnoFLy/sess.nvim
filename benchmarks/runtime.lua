local M = {}
local api, uv = vim.api, vim.uv
local width, height, heartbeat_ms = 120, 40, 5
local action_timeout = 10000

local function id(index)
    return ("runtime-%02d"):format(index)
end

local function fixture_size(config)
    return config.fixture == "busy" and 10 or 5
end

local function directory(config, index)
    return config.projects .. "/" .. config.fixture .. "-" .. id(index)
end

local function file(cwd, index)
    return cwd .. ("/file-%02d.txt"):format(index)
end

local function git(cwd, ...)
    local argv = { "git", "-C", cwd, ... }
    local result = vim.system(argv, { text = true }):wait()
    assert(result.code == 0, table.concat(argv, " ") .. ": " .. result.stderr)
end

local function layout(cwd)
    for index = 1, 10 do
        vim.cmd.badd(vim.fn.fnameescape(file(cwd, index)))
    end
    vim.cmd.edit(vim.fn.fnameescape(file(cwd, 1)))
    vim.cmd("rightbelow vsplit " .. vim.fn.fnameescape(file(cwd, 2)))
    vim.cmd.tabedit(vim.fn.fnameescape(file(cwd, 3)))
    vim.cmd("rightbelow vsplit " .. vim.fn.fnameescape(file(cwd, 4)))
    for number, tab in ipairs(api.nvim_list_tabpages()) do
        api.nvim_set_current_tabpage(tab)
        vim.cmd.tcd(vim.fn.fnameescape(cwd .. "/tab"))
        for index, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
            api.nvim_win_set_cursor(win, { 11 + number * 2 + index, 2 })
        end
        api.nvim_win_call(api.nvim_tabpage_list_wins(tab)[2], function()
            vim.cmd.lcd(vim.fn.fnameescape(cwd .. "/window"))
        end)
        api.nvim_set_current_win(api.nvim_tabpage_list_wins(tab)[1])
    end
    vim.cmd.tabfirst()
end

function M.seed(config, h)
    h.setup({ auto_save = false, notifications = { enabled = false } })
    local sessions = require("sess.api").session
    local busy = config.fixture == "busy"
    local lines = {}
    for line = 1, 200 do
        lines[line] = ("line %03d: the quick brown fox jumps over the lazy dog"):format(line)
    end
    for index = 1, fixture_size(config) + 1 do
        local cwd = directory(config, index)
        if busy and index > 6 and index <= 10 then
            git(directory(config, index - 6), "worktree", "add", "-b", "bench-" .. index, cwd)
        else
            assert(vim.fn.mkdir(cwd, "p") == 1)
            if busy and index <= 6 then
                git(cwd, "init", "-q")
                git(
                    cwd,
                    "-c",
                    "user.name=Bench",
                    "-c",
                    "user.email=bench@example.invalid",
                    "commit",
                    "-qm",
                    "fixture",
                    "--allow-empty"
                )
            end
        end
        assert(vim.fn.mkdir(cwd .. "/tab", "p") == 1)
        assert(vim.fn.mkdir(cwd .. "/window", "p") == 1)
        for i = 1, 10 do
            assert(vim.fn.writefile(lines, file(cwd, i)) == 0)
        end
        h.checked(sessions.create(cwd, { id = id(index), name = id(index) }))
        layout(cwd)
        h.checked(sessions.save())
    end
end

-- A headless driver drains a real embedded UI's MessagePack stream. Lua job
-- callbacks split bytes at LF and encode in-line NUL as LF; undo that framing
-- before feeding the incremental decoder.
function M.parent(config)
    local child = vim.tbl_extend("force", config, {
        case = "runtime_child",
        result = config.result .. ".child",
    })
    local channel, exited, failure
    local sequence, request_id = 0, 0
    local replies, acknowledgments, stderr, stages = {}, {}, {}, {}
    local current
    local unpack_message = vim.mpack.Unpacker()
    local function receive(message)
        if message[1] == 1 then
            replies[message[2]] = { message[3], message[4] }
        elseif message[1] == 2 and message[2] == "sess_bench_ack" then
            local number, phase, row = unpack(message[3])
            assert(current and number == sequence, "unexpected input acknowledgment")
            assert(not acknowledgments[phase], "duplicate input acknowledgment")
            acknowledgments[phase] = { timestamp = uv.hrtime(), row = row }
        elseif message[1] == 2 and message[2] == "redraw" and current then
            current.redraw_notifications = current.redraw_notifications + 1
            for _, event in ipairs(message[3]) do
                if event[1] == "flush" then
                    current.flushes = current.flushes + 1
                    current.first_flush = current.first_flush or uv.hrtime()
                end
            end
        end
    end
    local function await(predicate, label)
        local ok = vim.wait(action_timeout, function()
            return failure or exited or predicate()
        end, 1)
        assert(not failure, failure)
        assert(ok and predicate(), label .. ": " .. table.concat(stderr, "\n"))
    end
    local function send(method, args)
        request_id = request_id + 1
        assert(vim.fn.chansend(channel, vim.mpack.encode({ 0, request_id, method, args })) > 0)
        return request_id
    end
    local function response(request)
        await(function()
            return replies[request] ~= nil
        end, "RPC response " .. request)
        local value = replies[request]
        replies[request] = nil
        assert(value[1] == vim.NIL, vim.inspect(value[1]))
        return value[2]
    end
    local function call(method, ...)
        return response(send(method, { ... }))
    end
    local function child_call(method, ...)
        return call("nvim_exec_lua", "return SessBench." .. method .. "(...)", { ... })
    end
    local function key(keys)
        local request = send("nvim_input", { keys })
        return function()
            assert(response(request) == #keys, "nvim_input accepted only part of " .. keys)
        end
    end
    local function run()
        channel = vim.fn.jobstart({
            vim.v.progpath,
            "--embed",
            "-u",
            "NONE",
            "-i",
            "NONE",
            "--noplugin",
            "-n",
        }, {
            env = { SESS_BENCH_INPUT = vim.json.encode(child) },
            on_stdout = function(_, lines)
                local ok, err = xpcall(function()
                    for i, line in ipairs(lines) do
                        lines[i] = line:gsub("\n", "\0")
                    end
                    local bytes, position = table.concat(lines, "\n"), 1
                    while position <= #bytes do
                        local message
                        message, position = unpack_message(bytes, position)
                        if message then
                            receive(message)
                        end
                    end
                end, debug.traceback)
                if not ok then
                    failure = err
                end
            end,
            on_stderr = function(_, lines)
                vim.list_extend(stderr, lines)
            end,
            on_exit = function(_, code)
                exited = code
            end,
        })
        assert(channel > 0, "could not start embedded Neovim")
        call("nvim_ui_attach", width, height, { rgb = true, ext_linegrid = true })
        -- The child registers its driver and returns to the real event loop.
        call("nvim_exec_lua", "dofile(vim.env.SESS_BENCH_SCRIPT)", {})
        local plan = child_call("plan")
        for _, spec in ipairs(plan) do
            sequence = sequence + 1
            acknowledgments = {}
            child_call("prepare", sequence, spec)
            current = { redraw_notifications = 0, flushes = 0 }
            local started = uv.hrtime()
            local accepted = key(spec.keys .. "<F12>")
            await(function()
                return acknowledgments.action ~= nil
            end, "action input " .. spec.stage)
            -- Send the next ordinary editing key as soon as the queued marker
            -- executes, before validation or waiting for the background sample.
            local next_sent = uv.hrtime()
            local next_accepted = key(acknowledgments.action.row .. "<F12>")
            await(function()
                return acknowledgments.next ~= nil
            end, "next input " .. spec.stage)
            accepted()
            next_accepted()
            await(function()
                return acknowledgments.settled ~= nil
            end, "settle " .. spec.stage)
            local row = acknowledgments.settled.row
            row.action_completion_ms = (acknowledgments.action.timestamp - started) / 1e6
            row.first_usable_ms = (acknowledgments.next.timestamp - started) / 1e6
            row.next_key_ms = (acknowledgments.next.timestamp - next_sent) / 1e6
            row.redraw_notifications = current.redraw_notifications
            row.flushes = current.flushes
            if current.first_flush then
                row.first_flush_ms = (current.first_flush - started) / 1e6
            end
            current = nil
            local validation = child_call("validate")
            if validation ~= vim.NIL then
                row.scoped_cwd_mismatches = validation
            end
            stages[spec.stage] = stages[spec.stage] or {}
            table.insert(stages[spec.stage], row)
        end
        child_call("stop")
        -- qa! can close the transport before replying.
        send("nvim_command", { "qa!" })
        await(function()
            return exited == 0
        end, "embedded Neovim did not exit cleanly")
        return stages
    end
    local ok, result = xpcall(run, debug.traceback)
    if channel and channel > 0 and not exited then
        vim.fn.jobstop(channel)
        vim.fn.jobwait({ channel }, 1000)
    end
    assert(ok, tostring(result) .. "\n" .. table.concat(stderr, "\n"))
    return result
end

local function instrument_work(h, enabled)
    local counters, restores = {}, {}
    local function wrap(target, names)
        h.count_calls(target, names, counters, restores)
    end
    wrap(vim.api, {
        nvim_buf_set_lines = "lua_buf_set_lines_calls",
        nvim_buf_set_text = "lua_buf_set_text_calls",
        nvim_buf_set_extmark = "lua_buf_set_extmark_calls",
        nvim_buf_clear_namespace = "lua_buf_clear_namespace_calls",
    })
    wrap(vim, { system = "vim_system_calls" })
    wrap(uv, { spawn = "uv_spawn_calls" })
    wrap(vim.fn, { jobstart = "lua_jobstart_calls", system = "fn_system_calls" })
    if enabled then
        wrap(require("sess.api.active"), { snapshot_async = "active_snapshot_requests" })
        wrap(require("sess.api.agent"), { snapshot_active = "agent_snapshot_queries" })
        wrap(require("sess.lifecycle.load"), { validate = "target_validate_calls" })
        wrap(
            require("sess.lifecycle.save"),
            { snapshot = "snapshot_save_calls", outgoing = "outgoing_save_calls" }
        )
        wrap(require("sess.terminal.views"), { reconcile = "terminal_reconcile_calls" })
        local tabline = require("sess.ui.tabline")
        local rendering = false
        counters.tabline_provider_calls, counters.tabline_provider_ms = 0, 0
        h.instrument(tabline, "provider", function(original)
            return function(...)
                local started = uv.hrtime()
                rendering = true
                local rendered = original(...)
                rendering = false
                counters.tabline_provider_calls = counters.tabline_provider_calls + 1
                counters.tabline_provider_ms = counters.tabline_provider_ms
                    + (uv.hrtime() - started) / 1e6
                return rendered
            end
        end, restores)
        for _, entry in ipairs({
            { require("sess.editor"), "editing_window", "editing_window" },
            { require("sess.agent.terminal_probe"), "job_exited", "job_checks" },
            { require("sess.agent.terminal_probe"), "workload", "workload_checks" },
            { require("sess.terminal.views"), "agent_workload", "cached_workload_reads" },
            { require("sess.agent.terminal_probe"), "snapshot", "terminal_probes" },
            { require("sess.editor"), "capture", "layout_captures" },
            { require("sess.editor"), "restore", "layout_restores" },
        }) do
            local target, method, label = unpack(entry)
            local during = "tabline_" .. label
            counters[label], counters[during] = 0, 0
            h.instrument(target, method, function(original)
                return function(...)
                    counters[label] = counters[label] + 1
                    if rendering then
                        counters[during] = counters[during] + 1
                    end
                    return original(...)
                end
            end, restores)
        end
    end
    return counters, restores
end

local function editor_position()
    local win = api.nvim_get_current_win()
    local buf = api.nvim_win_get_buf(win)
    local cursor = api.nvim_win_get_cursor(win)
    return {
        win = win,
        buf = buf,
        line = cursor[1],
        column = cursor[2],
        top = vim.fn.line("w0"),
        text = api.nvim_get_current_line(),
        tab = api.nvim_get_current_tabpage(),
    }
end

local function native_editing_actions(plan, cwd)
    for _, action in ipairs({
        { "type", "iBENCH<Esc>" },
        { "scroll", "3<C-E>" },
        { "buffer", ":buffer " .. vim.fn.fnameescape(file(cwd, 5)) .. "<CR>" },
        { "tab", "gt" },
    }) do
        plan[#plan + 1] = { stage = action[1], keys = action[2] }
    end
end

function M.child(config, h)
    local ui = api.nvim_list_uis()[1]
    assert(
        ui and ui.width == width and ui.height == height and ui.ext_linegrid,
        "RPC UI is not attached"
    )
    local enabled = config.mode ~= "none"
    local busy = config.fixture == "busy"
    local count = fixture_size(config)
    local first = directory(config, 1)
    local sess, sidebar
    local term_windows, jobs, accepted_loads = {}, {}, {}
    vim.opt.splitright = true
    vim.opt.scrolloff = 0
    vim.opt.hidden = true
    vim.cmd.cd(vim.fn.fnameescape(first))

    local function install_terminals(index)
        term_windows[index] = {}
        local slots = index <= 5 and 2 or 1
        local tabs = api.nvim_list_tabpages()
        for slot = 1, slots do
            local win = api.nvim_tabpage_list_wins(tabs[slot])[2]
            local buf = api.nvim_create_buf(true, false)
            api.nvim_win_set_buf(win, buf)
            local job = api.nvim_win_call(win, function()
                return vim.fn.jobstart(
                    { "sh", "-c", "printf 'benchmark terminal ready\\n'; read -r line" },
                    { term = true }
                )
            end)
            assert(job > 0, "could not start fixture terminal")
            jobs[#jobs + 1] = { job = job, buf = buf }
            term_windows[index][slot] = buf
            if index <= 8 and slot == 1 then
                h.checked(sess.agent.register(id(index), {
                    id = "bench-agent",
                    name = "Bench agent " .. index,
                    bufnr = buf,
                    status = "working",
                }))
            end
        end
        if index == 1 then
            -- Keep 15 jobs, but display the same terminal in both tabs. The
            -- displaced terminal remains alive and hidden.
            local win = api.nvim_tabpage_list_wins(tabs[2])[2]
            api.nvim_win_set_buf(win, term_windows[index][1])
            term_windows[index][2] = term_windows[index][1]
        end
    end

    if enabled then
        h.source_plugin()
        h.setup({ auto_save = config.auto_save })
        sess, sidebar = require("sess.api"), require("sess.ui.sidebar")
        for index = 1, count do
            h.checked(sess.session.load(id(index)))
            if busy then
                install_terminals(index)
            end
        end
        h.checked(sess.session.load(id(1)))
        assert(#sess.state.active() == count, "active fixture cardinality mismatch")
        if config.mode == "all" then
            local editing_win = api.nvim_get_current_win()
            assert(sidebar.open())
            api.nvim_set_current_win(editing_win)
            assert(sidebar.is_open(), "sidebar did not open")
        else
            assert(not sidebar.is_open(), "default mode must not open sidebar")
        end
    else
        layout(first)
        assert(not package.loaded.sess, "disabled mode loaded Sess")
    end
    if busy then
        assert(#jobs == 15, "busy fixture did not start 15 jobs")
        for index = 1, 8 do
            assert(#h.checked(sess.agent.list(id(index))) == 1, "missing registered agent")
        end
    end

    -- Observe actual committed load events, independently of the mapping/API
    -- return path and also in the rapid multi-action packet.
    if enabled then
        api.nvim_create_autocmd("User", {
            pattern = "SessLoaded",
            callback = function(event)
                local current = sess.state.current()
                assert(event.data.session.id == current.id, "observer saw uncommitted state")
                accepted_loads[#accepted_loads + 1] = current.id
            end,
        })
    end

    local plan = {}
    if config.workload == "editing" then
        for _ = 1, config.samples do
            native_editing_actions(plan, first)
            if busy then
                plan[#plan + 1] = { stage = "terminal-tabs", keys = "gt" }
            end
        end
    elseif config.workload == "inactive" then
        plan[1] = { stage = "first-inactive", keys = "<F5>", target = count + 1 }
    else
        for _ = 1, config.samples do
            plan[#plan + 1] = { stage = "current-selection", keys = "<F5>", target = 1 }
            plan[#plan + 1] = { stage = "same-session-tab", keys = "gt", target = 1 }
            plan[#plan + 1] = { stage = "alternate-next", keys = "<F5>", target = 2 }
            plan[#plan + 1] = { stage = "previous-session", keys = "<F6>", target = 1 }
            plan[#plan + 1] = { stage = "cycle-prev", keys = "<F8>" }
            for _ = 1, count + 1 do
                plan[#plan + 1] = { stage = "cycle-next", keys = "<F7>" }
            end
            if busy then
                plan[#plan + 1] = { stage = "rapid-next-next-next-prev", keys = "<F7><F7><F7><F8>" }
                plan[#plan + 1] = { stage = "return-anchor", keys = "<F5>", target = 1 }
            end
        end
    end

    local counters, restores = instrument_work(h, enabled)
    local observation, phase, sample
    local seq, spec, before, after, next_position, expected
    local function elapsed(started)
        return (uv.hrtime() - started) / 1e6
    end
    local timer = assert(uv.new_timer())
    timer:start(
        heartbeat_ms,
        heartbeat_ms,
        vim.schedule_wrap(function()
            if observation then
                local gap = elapsed(observation.last)
                observation.last = uv.hrtime()
                observation.stall = math.max(observation.stall, gap - heartbeat_ms)
                observation.ticks = observation.ticks + 1
            end
        end)
    )
    local function mark()
        if not phase then
            after = editor_position()
            phase = "next"
            -- Keep repeated replays bounded even when the editor saves each
            -- follow-up cursor position on the next switch.
            vim.rpcnotify(ui.chan, "sess_bench_ack", seq, "action", after.column > 0 and "0" or "l")
        elseif phase == "next" then
            next_position = editor_position()
            phase = "settled"
            vim.rpcnotify(ui.chan, "sess_bench_ack", seq, "next")
            vim.defer_fn(function()
                sample = vim.deepcopy(counters)
                sample.heartbeat_ticks = observation.ticks
                sample.max_heartbeat_lateness_ms =
                    math.max(observation.stall, elapsed(observation.last) - heartbeat_ms)
                observation = nil
                vim.rpcnotify(ui.chan, "sess_bench_ack", seq, "settled", sample)
            end, 25)
        end
    end
    vim.keymap.set("n", "<F12>", mark)
    if enabled then
        vim.keymap.set("n", "<F5>", function()
            h.checked(sess.session.load(id(spec.target)))
        end)
        vim.keymap.set("n", "<F6>", function()
            h.checked(sess.session.last())
        end)
        vim.keymap.set("n", "<F7>", function()
            assert(sidebar.next_session())
        end)
        vim.keymap.set("n", "<F8>", function()
            assert(sidebar.prev_session())
        end)
    end

    local function verify_switch(target, previous)
        assert(sess.state.current().id == target, "switch did not commit target " .. target)
        if previous then
            assert(sess.state.prev().id == previous, "incorrect previous session")
        end
        local number = tonumber(target:match("%d+$"))
        local cwd = directory(config, number)
        assert(vim.fn.getcwd(-1, -1) == cwd, "incorrect global cwd")
        for index = 1, 10 do
            local buf = vim.fn.bufnr(file(cwd, index))
            assert(buf > 0 and vim.bo[buf].buflisted, "missing listed project buffer " .. index)
        end
        sample.scoped_cwd_mismatches = 0
        local tabs = api.nvim_list_tabpages()
        assert(#tabs == 2, "session did not restore two tabs")
        for t, tab in ipairs(tabs) do
            local windows = {}
            for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
                if not vim.b[api.nvim_win_get_buf(win)].sess_transient_ui then
                    windows[#windows + 1] = win
                end
            end
            assert(
                #windows == 2,
                "session did not restore two editing windows: " .. vim.inspect(windows)
            )
            for w, win in ipairs(windows) do
                local buf = api.nvim_win_get_buf(win)
                local term = term_windows[number] and term_windows[number][t]
                if w == 2 and term then
                    assert(buf == term, "session did not restore live terminal buffer")
                else
                    assert(
                        api.nvim_buf_get_name(buf) == file(cwd, (t - 1) * 2 + w),
                        "session did not restore file buffer"
                    )
                    assert(
                        api.nvim_win_get_cursor(win)[1] == 11 + t * 2 + w,
                        "session did not restore cursor row"
                    )
                end
                if not term or w == 1 then
                    local winnr = vim.fn.win_id2tabwin(win)[2]
                    local scoped = vim.fn.getcwd(winnr, t)
                    -- Report scoped directory loss in results without making
                    -- the original baseline impossible to measure.
                    if scoped ~= cwd .. (w == 1 and "/tab" or "/window") then
                        sample.scoped_cwd_mismatches = sample.scoped_cwd_mismatches + 1
                    end
                end
            end
        end
    end

    SessBench = {
        plan = function()
            return plan
        end,
        prepare = function(number, action)
            seq, spec, phase, sample = number, action, nil, nil
            accepted_loads = {}
            if action.stage == "type" then
                -- Every replay starts from an unmodified file layout. Undo is
                -- not part of the measured input trace.
                vim.cmd.tabfirst()
                local buf = vim.fn.bufnr(file(first, 1))
                assert(buf > 0)
                for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
                    if not vim.b[api.nvim_win_get_buf(win)].sess_transient_ui then
                        api.nvim_set_current_win(win)
                        api.nvim_win_set_buf(win, buf)
                        break
                    end
                end
                if vim.bo[buf].modified then
                    vim.cmd.undo()
                end
                api.nvim_win_set_cursor(0, { 20, 2 })
                vim.cmd.normal({ "zt", bang = true })
            elseif action.stage == "terminal-tabs" then
                for _, tab in ipairs(api.nvim_list_tabpages()) do
                    local matched = false
                    for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
                        if api.nvim_win_get_buf(win) == term_windows[1][1] then
                            api.nvim_set_current_win(win)
                            api.nvim_win_set_cursor(win, { 1, 0 })
                            matched = true
                        end
                    end
                    assert(matched, "expected the same terminal in both tabs")
                end
            end
            before = editor_position()
            if config.workload ~= "editing" then
                expected = {}
                local active = sess.state.active()
                local current = sess.state.current().id
                local index
                for i, item in ipairs(active) do
                    if item.id == current then
                        index = i
                        break
                    end
                end
                if action.keys == "<F5>" then
                    local target = id(action.target)
                    if target ~= current then
                        expected[1] = target
                    end
                    if action.stage == "first-inactive" then
                        for _, item in ipairs(active) do
                            assert(item.id ~= target, "inactive target already active")
                        end
                    end
                elseif action.keys == "<F6>" then
                    expected[1] = sess.state.prev().id
                elseif action.keys ~= "gt" then
                    for keycode in action.keys:gmatch("<F[78]>") do
                        index = (index - 1 + (keycode == "<F7>" and 1 or -1)) % #active + 1
                        expected[#expected + 1] = active[index].id
                    end
                end
                expected.target = expected[#expected] or current
                expected.previous = #expected >= 2 and expected[#expected - 1]
                    or (#expected == 1 and current or nil)
            end
            for name in pairs(counters) do
                counters[name] = 0
            end
            observation = { last = uv.hrtime(), stall = 0, ticks = 0 }
        end,
        validate = function()
            assert(sample.heartbeat_ticks > 0, "no main-thread heartbeat samples")
            assert(
                next_position.win == after.win
                    and next_position.buf == after.buf
                    and next_position.line == after.line,
                "follow-up key ran in a different window/buffer"
            )
            assert(
                next_position.column == (after.column > 0 and 0 or 1),
                "follow-up key did not move cursor: " .. spec.stage
            )
            if spec.stage == "type" then
                assert(
                    after.text
                        == before.text:sub(1, before.column)
                            .. "BENCH"
                            .. before.text:sub(before.column + 1),
                    "typing replay did not insert the expected text"
                )
            elseif spec.stage == "scroll" then
                assert(after.top == before.top + 3, "scroll replay did not scroll three lines")
            elseif spec.stage == "buffer" then
                assert(
                    before.buf ~= after.buf and api.nvim_buf_get_name(after.buf) == file(first, 5),
                    "buffer replay did not advance to another project file"
                )
            elseif spec.stage == "terminal-tabs" then
                assert(
                    after.buf == before.buf
                        and after.tab ~= before.tab
                        and vim.bo[after.buf].buftype == "terminal",
                    "did not move between repeated views of one terminal"
                )
            elseif spec.stage == "tab" then
                assert(after.tab ~= before.tab, "tab replay did not switch tabs")
            elseif config.workload ~= "editing" then
                local expected_events = {}
                for _, target in ipairs(expected) do
                    expected_events[#expected_events + 1] = target
                end
                assert(
                    vim.deep_equal(accepted_loads, expected_events),
                    "unexpected load order: "
                        .. vim.inspect(accepted_loads)
                        .. " expected "
                        .. vim.inspect(expected_events)
                )
                verify_switch(expected.target, expected.previous)
                if spec.stage == "same-session-tab" then
                    assert(after.tab ~= before.tab, "same-session tab selection did not change tab")
                end
            end
            assert(vim.v.errmsg == "", vim.v.errmsg)
            return sample.scoped_cwd_mismatches
        end,
        stop = function()
            timer:stop()
            timer:close()
            for _, restore in ipairs(restores) do
                restore()
            end
            if busy then
                local ids = vim.tbl_map(function(entry)
                    return entry.job
                end, jobs)
                for _, status in ipairs(vim.fn.jobwait(ids, 0)) do
                    assert(status == -1, "busy terminal died during the replay")
                end
                for _, job in ipairs(ids) do
                    assert(vim.fn.jobstop(job) == 1)
                end
            end
        end,
    }
end

return M
