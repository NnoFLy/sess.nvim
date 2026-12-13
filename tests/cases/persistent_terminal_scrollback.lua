if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    smart_auto_load = "none",
    auto_save = false,
    integrations = { tmux = { history_limit = 2200 } },
}))
vim.o.shell = "/bin/sh"
local api = vim.api
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")
local operations = require("sess.terminal.operations")
local log = require("sess.log")
local capture_async, attach = tmux.capture_scrollback_async, tmux.attach
local open_term, send, warn = api.nvim_open_term, api.nvim_chan_send, log.warn
local function server(...)
    local result = vim.system({ "tmux", "-L", "default", ... }, { text = true }):wait(1000)
    assert(result.code == 0, result.stderr)
    return result.stdout
end

local ok, err = xpcall(function()
    local cwd = fixture.directory("cwd")
    assert(require("sess.api").session.create(cwd, { id = "owner" }))
    local origin = api.nvim_get_current_win()
    api.nvim_create_autocmd("TermOpen", { command = "setlocal bufhidden=wipe" })
    local created, create_err, record = operations.create("")
    assert(created, create_err)
    fixture.equal("2200\n", server("display-message", "-p", "-t", record.pane, "#{history_limit}"))
    local live_win, live = api.nvim_get_current_win(), api.nvim_get_current_buf()
    local job = vim.b[live].terminal_job_id
    api.nvim_chan_send(
        job,
        "stty -echo; printf 'OLDEST_ROW\\n'; seq 2150; printf 'SCROLL_READY\\n'\r"
    )
    assert(vim.wait(3000, function()
        return server("capture-pane", "-p", "-t", record.pane):find("SCROLL_READY", 1, true)
    end))
    assert(server("capture-pane", "-p", "-S", "-", "-t", record.pane):find("OLDEST_ROW", 1, true))
    fixture.startup([[
check(function()
    assert(require("sess").setup({
        store_path = vim.env.SESS_TEST_ROOT .. "/store",
        smart_auto_load = "none",
        auto_save = false,
        integrations = { tmux = { history_limit = 25 } },
    }))
    local tmux = require("sess.terminal.tmux")
    local record = assert(tmux.discover("owner"))[1]
    local bounded = assert(tmux.capture_history(record))
    assert(not bounded:find("OLDEST_ROW", 1, true))
    assert(bounded:find("SCROLL_READY", 1, true))
end)
]])
    local content = assert(tmux.capture_history(record))
    assert(content:find("OLDEST_ROW", 1, true))
    local snapshot, snapshot_err, captured = tmux.capture_scrollback(record, false)
    assert(snapshot, snapshot_err)
    assert(snapshot:find("OLDEST_ROW", 1, true))
    assert(vim.list_contains(captured.rows, "SCROLL_READY"))
    fixture.equal(
        tonumber(server("display-message", "-p", "-t", record.pane, "#{cursor_x}")),
        captured.x
    )

    local invoke
    for _, mapping in ipairs(api.nvim_buf_get_keymap(live, "n")) do
        if mapping.lhs == "<Plug>(SessTerminalScrollback)" then
            invoke = mapping.callback
        end
    end
    assert(invoke)
    -- Exercise the saved-view fallback independently of terminal timing. The
    -- renderer can trim whitespace or produce an unmappable nonblank stream.
    local function helper(root, target, seen)
        seen = seen or {}
        if seen[root] then
            return
        end
        seen[root] = true
        for index = 1, math.huge do
            local name, value = debug.getupvalue(root, index)
            if not name then
                return
            end
            if name == target then
                return value
            end
            if type(value) == "function" then
                local found = helper(value, target, seen)
                if found then
                    return found
                end
            end
        end
    end
    local capture_position = assert(helper(invoke, "capture_position"))
    local anchor =
        { rows = { "abcdefgh", "界x", "", "" }, width = 8, row = 2, x = 1, y = 0, character = "" }
    fixture.equal({ 1, 0 }, { capture_position({ "界x", "", "" }, anchor, 8) })
    fixture.equal({ 1, 8 }, { capture_position({ "abcdefgh界x", "", "" }, anchor, 12) })
    fixture.equal({}, { capture_position({ "abcdefgX界x", "", "" }, anchor, 12) })
    anchor = { rows = { "abc defg", "a\tb" }, width = 10, row = 2, x = 5, character = "" }
    fixture.equal({ 2, 5 }, { capture_position({ "abcdefg", "a       b" }, anchor, 12) })
    fixture.equal({}, { capture_position({ "abcdefg", "a      b" }, anchor, 12) })
    anchor = { rows = { "12345678\tZ" }, width = 10, row = 1, x = 9, y = 0, character = "Z" }
    fixture.equal({ 1, 9 }, { capture_position({ "12345678 Z" }, anchor, 10) })
    anchor = { rows = { "1️⃣X" }, width = 10, row = 1, x = 1, y = 0, character = "" }
    fixture.equal({ 1, 0 }, { capture_position(anchor.rows, anchor, 10) })
    local ambiwidth = vim.o.ambiwidth
    vim.o.ambiwidth = "double"
    anchor = { rows = { "·B" }, width = 10, row = 1, x = 1, y = 0, character = "B" }
    fixture.equal({ 1, 2 }, { capture_position(anchor.rows, anchor, 10) })
    anchor.rows, anchor.x = { "·BB" }, 2
    fixture.equal({}, { capture_position(anchor.rows, anchor, 10) })
    vim.o.ambiwidth = ambiwidth
    anchor =
        { rows = { "abcdefgh", "界x", "", "" }, width = 8, row = 3, x = 2, y = 1, character = " " }
    fixture.equal({ 3, 0 }, { capture_position(anchor.rows, anchor, 8) })
    fixture.equal({}, { capture_position({ "abcdefgh界x", "", "" }, anchor, 12) })

    local restore_entry = assert(helper(invoke, "restore_entry"))
    local scratch_entry = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(scratch_entry, 0, -1, false, { "abcdef", "123456" })
    api.nvim_buf_call(scratch_entry, function()
        local width = api.nvim_win_get_width(0)
            - vim.fn.getwininfo(api.nvim_get_current_win())[1].textoff
        vim.fn.winrestview({ curswant = 0 })
        restore_entry(
            api.nvim_get_current_win(),
            scratch_entry,
            { rows = { "abcdef", "123456" }, width = width, row = 1, x = 5, y = 0, character = "f" }
        )
        fixture.equal({ 1, 5 }, api.nvim_win_get_cursor(0))
        vim.cmd.normal({ args = { "j" }, bang = true })
        fixture.equal({ 2, 5 }, api.nvim_win_get_cursor(0))
    end)
    api.nvim_buf_delete(scratch_entry, { force = true })
    local anchor_for = assert(helper(invoke, "browsing_anchor"))
    local restore = assert(helper(invoke, "restore_browsing"))
    local scratch = api.nvim_create_buf(false, true)
    local origin_buf = api.nvim_win_get_buf(origin)
    api.nvim_win_call(origin, function()
        api.nvim_win_set_buf(origin, scratch)
        local function fallback(before, after, col)
            before[#before + 1] = "TAIL"
            after[#after + 1] = "TAIL"
            api.nvim_buf_set_lines(scratch, 0, -1, false, before)
            api.nvim_win_set_cursor(origin, { 1, col })
            local saved = vim.fn.winsaveview()
            local anchor = anchor_for(before, saved)
            api.nvim_buf_set_lines(scratch, 0, -1, false, after)
            vim.fn.winrestview(saved)
            local expected = vim.fn.winsaveview()
            api.nvim_win_set_cursor(origin, { #after, 0 })
            restore(scratch, saved, anchor)
            fixture.equal(expected, vim.fn.winsaveview(), "unmappable anchor must use saved view")
        end
        fallback({ "abc    defg" }, { "abc  ", "  defg" }, 3)
        fallback({ "abc    defg" }, { "abc", "defg" }, 3)
        fallback({ "abc    defg" }, { "abc", "defg" }, 5)
        fallback({ "abc defg" }, { "abc", "CHANGED defg" }, 4)
        api.nvim_win_set_buf(origin, origin_buf)
    end)
    api.nvim_buf_delete(scratch, { force = true })
    local callback, requests = nil, 0
    tmux.capture_scrollback_async = function(_, done)
        requests = requests + 1
        callback = done
    end
    invoke()
    api.nvim_set_current_win(origin)
    api.nvim_set_current_win(live_win)
    invoke()
    fixture.equal(1, requests)
    callback(content)
    fixture.equal(live, api.nvim_get_current_buf())

    local original_columns = vim.o.columns
    local defaults = {
        numberwidth = 7,
        signcolumn = "yes:2",
        foldcolumn = "2",
        statuscolumn = "%l",
        wrap = true,
        linebreak = false,
        breakindent = false,
        breakindentopt = "shift:2",
        showbreak = "+",
        smoothscroll = false,
        list = true,
        listchars = "tab:>-,trail:+",
        fillchars = "fold:-",
        conceallevel = 0,
        concealcursor = "",
        winbar = "NORMAL STYLE",
        winhighlight = "Normal:NormalFloat",
        cursorline = false,
        cursorlineopt = "number",
        cursorcolumn = false,
        colorcolumn = "20",
    }
    local layouts = {
        { number = false, relativenumber = false, signcolumn = "no", foldcolumn = "0" },
        { number = false, relativenumber = true, signcolumn = "yes:1", foldcolumn = "1" },
        { number = true, relativenumber = false, signcolumn = "auto", foldcolumn = "0" },
    }
    local function expect_options(phase, expected, get)
        for name, value in pairs(expected) do
            local actual = get(name)
            assert(
                value == actual,
                ("%s: %s expected %s, got %s"):format(
                    phase,
                    name,
                    vim.inspect(value),
                    vim.inspect(actual)
                )
            )
        end
    end
    for index, layout in ipairs(layouts) do
        layout = vim.tbl_extend("force", layout, {
            numberwidth = 5,
            statuscolumn = "",
            wrap = false,
            linebreak = true,
            breakindent = true,
            breakindentopt = "shift:4",
            showbreak = ">>",
            smoothscroll = true,
            list = false,
            listchars = "tab:>-,trail:.",
            fillchars = index == 1 and "" or "fold:.",
            conceallevel = 2,
            concealcursor = "nv",
            winbar = "LIVE STYLE",
            winhighlight = "Normal:NormalFloat,CursorLine:Visual",
            cursorline = true,
            cursorlineopt = "both",
            cursorcolumn = true,
            colorcolumn = "25",
        })
        defaults.number = not layout.number
        defaults.relativenumber = not layout.relativenumber
        local other, effective = {}, {}
        for name, value in pairs(defaults) do
            api.nvim_set_option_value(name, value, { scope = "global" })
            vim.wo[live_win][0][name] = layout[name]
            other[name] = vim.wo[origin][name]
            effective[name] = layout[name]
        end
        if index == 1 then
            -- An unset local global-local option must inherit the effective value.
            effective.fillchars = defaults.fillchars
        end
        local function check_isolation()
            expect_options("new-buffer defaults", defaults, function(name)
                return api.nvim_get_option_value(name, { scope = "global" })
            end)
            expect_options("other window", other, function(name)
                return vim.wo[origin][name]
            end)
        end
        vim.cmd.redraw()
        local usable = api.nvim_win_get_width(live_win) - vim.fn.getwininfo(live_win)[1].textoff
        local logical = string.rep("abcd", 65) .. "ANCHOR界λ" .. string.rep("xyz", 35)
        invoke()
        callback(
            string.rep("CONTEXT\r\n", 40)
                .. "FIRST\r\n\27[31m"
                .. logical
                .. "\27[0m\r\nLAST\r\n"
                .. string.rep("FOLLOWING\r\n", 40)
        )
        local history = api.nvim_get_current_buf()
        assert(
            vim.wait(1000, function()
                return api.nvim_win_get_cursor(live_win)[1] == api.nvim_buf_line_count(history)
                    and table
                        .concat(api.nvim_buf_get_lines(history, 0, -1, false), "")
                        :find("LAST", 1, true)
            end),
            "anchorless capture did not finish entering at the bottom"
        )
        expect_options("history", effective, function(name)
            return vim.wo[live_win][name]
        end)
        check_isolation()
        fixture.equal(
            usable,
            api.nvim_win_get_width(live_win) - vim.fn.getwininfo(live_win)[1].textoff
        )
        fixture.equal(
            usable,
            vim.fn.strdisplaywidth(api.nvim_buf_get_lines(history, 41, 42, false)[1])
        )
        local function find_anchor()
            for row, line in ipairs(api.nvim_buf_get_lines(history, 0, -1, false)) do
                local col = line:find("ANCHOR", 1, true)
                if col then
                    return row, col - 1
                end
            end
        end
        local row, col = find_anchor()
        -- The marker can straddle a wrap; widen first if needed.
        if not row then
            vim.o.columns = original_columns + 17
            api.nvim_exec_autocmds("WinResized", {})
            assert(vim.wait(1000, function()
                return find_anchor() ~= nil
            end))
            row, col = find_anchor()
        end
        api.nvim_win_set_cursor(live_win, { row, col })
        vim.fn.winrestview({ lnum = row, col = col, topline = row - 4 })
        local screen_row = vim.fn.winline()
        local before = api.nvim_win_get_cursor(live_win)
        for _, columns in ipairs({ original_columns + 29, original_columns - 11, original_columns }) do
            vim.o.columns = columns
            api.nvim_exec_autocmds("WinResized", {})
            local expected = columns - vim.fn.getwininfo(live_win)[1].textoff
            assert(
                vim.wait(1000, function()
                    return vim.fn.strdisplaywidth(api.nvim_buf_get_lines(history, 41, 42, false)[1])
                        == expected
                end),
                "history did not reflow to usable width"
            )
            -- Let the scheduled view restoration run after terminal output.
            vim.wait(30, function()
                return false
            end)
            local cursor = api.nvim_win_get_cursor(live_win)
            local line = api.nvim_buf_get_lines(history, cursor[1] - 1, cursor[1], false)[1]
            fixture.equal(screen_row, vim.fn.winline(), "resize lost browsing screen row")
            fixture.equal(
                "A",
                line:sub(cursor[2] + 1, cursor[2] + 1),
                "resize lost browsing character"
            )
        end
        assert(before[1] > 1)
        for lnum, line in ipairs(api.nvim_buf_get_lines(history, 0, -1, false)) do
            local wide = line:find("界", 1, true)
            if wide then
                api.nvim_win_set_cursor(live_win, { lnum, wide - 1 })
                break
            end
        end
        vim.o.columns = original_columns + 13
        api.nvim_exec_autocmds("WinResized", {})
        vim.wait(30, function()
            return false
        end)
        local wide_cursor = api.nvim_win_get_cursor(live_win)
        local wide_line =
            api.nvim_buf_get_lines(history, wide_cursor[1] - 1, wide_cursor[1], false)[1]
        fixture.equal("界", wide_line:sub(wide_cursor[2] + 1, wide_cursor[2] + #"界"))
        -- A content-dependent gutter may change width without resizing the split.
        vim.wo[live_win][0].signcolumn = "auto"
        vim.cmd.redraw()
        vim.wait(250, function()
            return false
        end)
        local unguttered = vim.fn.getwininfo(live_win)[1].textoff
        api.nvim_buf_set_extmark(
            history,
            api.nvim_create_namespace("scrollback-layout"),
            wide_cursor[1] - 1,
            0,
            {
                sign_text = ">",
            }
        )
        vim.cmd.redraw()
        assert(vim.fn.getwininfo(live_win)[1].textoff > unguttered)
        assert(
            vim.wait(1000, function()
                return api.nvim_win_get_width(live_win) - vim.fn.getwininfo(live_win)[1].textoff
                    == vim.fn.strdisplaywidth(api.nvim_buf_get_lines(history, 41, 42, false)[1])
            end),
            "natural sign addition did not reflow history"
        )
        api.nvim_buf_clear_namespace(history, api.nvim_create_namespace("scrollback-layout"), 0, -1)
        vim.cmd.redraw()
        assert(
            vim.wait(1000, function()
                return vim.fn.getwininfo(live_win)[1].textoff == unguttered
                    and api.nvim_win_get_width(live_win) - unguttered
                        == vim.fn.strdisplaywidth(api.nvim_buf_get_lines(history, 41, 42, false)[1])
            end),
            "natural sign removal did not reflow history"
        )
        if index == 1 then
            local attempts, warnings, renderer = 0, 0, nil
            api.nvim_open_term = function(buf, ...)
                local channel = open_term(buf, ...)
                if buf == history then
                    renderer = channel
                end
                return channel
            end
            api.nvim_chan_send = function(channel, ...)
                if channel == renderer then
                    attempts = attempts + 1
                    error("injected reflow failure after open")
                end
                return send(channel, ...)
            end
            log.warn = function(message)
                if message:find("injected reflow failure after open", 1, true) then
                    warnings = warnings + 1
                else
                    warn(message)
                end
            end
            local old_lines = api.nvim_buf_get_lines(history, 0, -1, false)
            local anchor_row, anchor_col = assert(find_anchor())
            vim.o.columns = original_columns + 17
            vim.fn.winrestview({ lnum = anchor_row, col = anchor_col, topline = anchor_row - 4 })
            local saved = vim.fn.winsaveview()
            local saved_screen_row = vim.fn.winline()
            api.nvim_exec_autocmds("WinResized", {})
            assert(
                vim.wait(1000, function()
                    return attempts >= 3
                end),
                "the layout observer did not retry after reflow failure"
            )
            -- The closed terminal can still refresh asynchronously.
            vim.wait(40, function()
                return false
            end)
            fixture.equal(1, warnings)
            fixture.equal(old_lines, api.nvim_buf_get_lines(history, 0, -1, false))
            fixture.equal(saved, vim.fn.winsaveview(), "failed reflow lost the browsing view")
            api.nvim_open_term, api.nvim_chan_send, log.warn = open_term, send, warn
            local expected = vim.o.columns - vim.fn.getwininfo(live_win)[1].textoff
            assert(
                vim.wait(1000, function()
                    return vim.fn.strdisplaywidth(api.nvim_buf_get_lines(history, 41, 42, false)[1])
                        == expected
                end),
                "history did not reflow after recovery"
            )
            vim.wait(30, function()
                return false
            end)
            local recovered = api.nvim_win_get_cursor(live_win)
            local line = api.nvim_buf_get_lines(history, recovered[1] - 1, recovered[1], false)[1]
            fixture.equal("A", line:sub(recovered[2] + 1, recovered[2] + 1))
            fixture.equal(saved_screen_row, vim.fn.winline(), "recovery lost browsing screen row")
        end
        local last = api.nvim_buf_line_count(history)
        api.nvim_win_set_cursor(live_win, { last, 0 })
        fixture.equal({ "" }, api.nvim_buf_get_lines(history, last - 1, last, false))
        vim.o.columns = math.floor(original_columns / 2)
        api.nvim_exec_autocmds("WinResized", {})
        assert(
            vim.wait(1000, function()
                return api.nvim_buf_line_count(history) > last
            end),
            "narrower history did not gain rows"
        )
        vim.wait(30, function()
            return false
        end)
        fixture.equal({ api.nvim_buf_line_count(history), 0 }, api.nvim_win_get_cursor(live_win))
        fixture.equal(api.nvim_buf_line_count(history), vim.fn.line("w$"))
        check_isolation()
        local normal = api.nvim_create_buf(true, false)
        if index ~= 1 then
            assert(views.resume_history(live_win, history))
            vim.bo[live].bufhidden = "hide"
        end
        -- Exercise both replacing visible history with a normal buffer and
        -- entering a normal buffer after returning to live input.
        api.nvim_win_set_buf(live_win, normal)
        expect_options("normal buffer in same split", defaults, function(name)
            return vim.wo[live_win][name]
        end)
        assert(not api.nvim_buf_is_valid(history))
        api.nvim_win_set_buf(live_win, live)
        vim.bo[live].bufhidden = "wipe"
        api.nvim_buf_delete(normal, {})
        expect_options("live buffer", effective, function(name)
            return vim.wo[live_win][name]
        end)
        expect_options("live local overrides", layout, function(name)
            return vim.wo[live_win][0][name]
        end)
        check_isolation()
        fixture.equal(-1, vim.fn.jobwait({ job }, 0)[1])
    end
    vim.o.columns = original_columns
    local resize_count = #api.nvim_get_autocmds({ event = "WinResized" })
    invoke()
    callback(content)
    fixture.equal(resize_count + 1, #api.nvim_get_autocmds({ event = "WinResized" }))
    local pager = api.nvim_get_current_buf()
    assert(pager ~= live and api.nvim_buf_is_loaded(live))
    fixture.equal("wipe", vim.bo[live].bufhidden)
    assert(tmux.attached(record, vim.fn.jobpid(job)))
    local second_win = api.nvim_open_win(pager, false, { split = "right", win = live_win })

    server("detach-client", "-s", record.name)
    assert(vim.wait(2000, function()
        return vim.fn.jobwait({ job }, 0)[1] ~= -1
    end))
    tmux.attach = function()
        return nil, "injected reconnect failure"
    end
    local resumed, resume_err = views.resume_history(live_win, pager)
    assert(not resumed and resume_err == "injected reconnect failure")
    fixture.equal(pager, api.nvim_get_current_buf())
    tmux.attach = attach
    assert(views.resume_history(live_win, pager))
    local replacement = api.nvim_get_current_buf()
    assert(replacement ~= live and replacement ~= pager)
    fixture.equal(live_win, api.nvim_get_current_win())
    assert(tmux.attached(record, vim.fn.jobpid(vim.b[replacement].terminal_job_id)))
    fixture.equal(pager, api.nvim_win_get_buf(second_win))
    vim.bo[replacement].bufhidden = "hide"
    api.nvim_win_close(live_win, false)
    vim.bo[replacement].bufhidden = "wipe"
    fixture.equal(pager, api.nvim_win_get_buf(second_win))
    fixture.equal(resize_count, #api.nvim_get_autocmds({ event = "WinResized" }))
    assert(views.resume_history(second_win, pager))
    fixture.equal(replacement, api.nvim_win_get_buf(second_win))
    assert(not api.nvim_buf_is_valid(pager))
end, debug.traceback)
tmux.capture_scrollback_async, tmux.attach = capture_async, attach
api.nvim_open_term, api.nvim_chan_send, log.warn = open_term, send, warn
vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
