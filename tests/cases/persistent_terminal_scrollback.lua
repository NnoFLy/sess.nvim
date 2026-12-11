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
local capture_async, attach = tmux.capture_scrollback_async, tmux.attach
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

    local invoke
    for _, mapping in ipairs(api.nvim_buf_get_keymap(live, "n")) do
        if mapping.lhs == "<Plug>(SessTerminalScrollback)" then
            invoke = mapping.callback
        end
    end
    assert(invoke)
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

    invoke()
    callback(content)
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
    assert(views.resume_history(second_win, pager))
    fixture.equal(replacement, api.nvim_win_get_buf(second_win))
    assert(not api.nvim_buf_is_valid(pager))
end, debug.traceback)
tmux.capture_scrollback_async, tmux.attach = capture_async, attach
vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
