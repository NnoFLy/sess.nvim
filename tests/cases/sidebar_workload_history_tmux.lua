if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

vim.o.columns = 120
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    sidebar = { width = 62, refresh_interval = 60, cursor_follow = "none" },
    tabline = { enabled = false },
}))
local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")
local discover, resolve, capture, capture_history, attach =
    tmux.discover, tmux.resolve, tmux.capture, tmux.capture_history, tmux.attach

local ok, failure = xpcall(function()
    local alpha, beta = fixture.directory("alpha"), fixture.directory("beta")
    assert(api.session.create(alpha, { id = "alpha", name = "alpha owner" }))
    assert(api.session.create(beta, { id = "beta", name = "beta owner" }))
    local first =
        assert(tmux.create("alpha", alpha, "/bin/sh", "printf 'alpha history marker\\n'; exit 7"))
    local second =
        assert(tmux.create("beta", beta, "/bin/sh", "printf 'beta history marker\\n'; exit 0"))
    local live = assert(
        tmux.create("alpha", alpha, "/bin/sh", "printf 'live output marker\\n'; exec sleep 60")
    )
    local idle = assert(tmux.create("alpha", alpha, "/bin/sh", ""))
    assert(vim.wait(2000, function()
        local shell = tmux.resolve(idle)
        return shell
            and require("sess.ui.workload_status").label({
                    kind = "persistent",
                    terminal = shell,
                })
                == "idle"
    end))
    assert(vim.wait(2000, function()
        local a, b = tmux.resolve(first), tmux.resolve(second)
        return a and b and not a.running and not b.running
    end))

    local captures, scans, probes, attaches = 0, 0, 0, 0
    tmux.discover = function(...)
        scans = scans + 1
        return discover(...)
    end
    tmux.resolve = function(...)
        probes = probes + 1
        return resolve(...)
    end
    tmux.capture = function(...)
        captures = captures + 1
        return capture(...)
    end
    tmux.capture_history = function(...)
        captures = captures + 1
        return capture_history(...)
    end
    tmux.attach = function(...)
        attaches = attaches + 1
        return attach(...)
    end
    assert(sidebar.open())
    local buf = vim.api.nvim_get_current_buf()
    local function row(text)
        for index, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
            if line:find(text, 1, true) then
                return index
            end
        end
    end
    assert(vim.wait(1000, function()
        return row(" sh  ○")
    end))

    local function press(key, text)
        assert(
            vim.wait(1000, function()
                local line = row(text)
                if not line then
                    return false
                end
                local win = vim.fn.bufwinid(buf)
                if win == -1 then
                    return false -- the sidebar follows new terminal tabs asynchronously
                end
                vim.api.nvim_set_current_win(win)
                vim.api.nvim_win_set_cursor(win, { line, 0 })
                return assert(vim.fn.maparg(key, "n", false, true).callback, key)()
            end),
            key .. " on " .. text
        )
    end
    assert(vim.wait(1000, function()
        return row(" sleep  ●") ~= nil
    end))
    assert(not row("Completed") and not row("exit 7"))
    fixture.equal(1, scans)
    press("<C-g>", "alpha owner")
    local first_row = assert(row(first.id:sub(1, 8)))
    assert(row("alpha owner") < first_row and first_row < row("beta owner"))
    assert(row(first.id:sub(1, 8) .. "  !") == first_row and not row(second.id:sub(1, 8)))
    fixture.equal({ 2, 0, 0, 0 }, { scans, probes, captures, attaches })
    press("i", first.id:sub(1, 8))
    local details = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    assert(details:find("Workload: exit 7", 1, true))
    assert(not details:find("alpha history marker", 1, true))
    assert(vim.fn.maparg("q", "n", false, true).callback())
    local after_inspect = probes
    vim.api.nvim_exec_autocmds("WinResized", {})
    vim.api.nvim_exec_autocmds("User", { pattern = "SessTerminalViewChanged" })
    vim.wait(160, function()
        return false
    end)
    fixture.equal({ 2, after_inspect, 0, 0 }, { scans, probes, captures, attaches })
    press("<CR>", first.id:sub(1, 8))
    local history = vim.api.nvim_get_current_buf()
    assert(
        views.is_managed(history) and vim.bo[history].readonly and not vim.bo[history].modifiable
    )
    assert(
        table
            .concat(vim.api.nvim_buf_get_lines(history, 0, -1, false), "\n")
            :find("alpha history marker", 1, true)
    )
    fixture.equal({ 1, 0 }, { captures, attaches })
    fixture.equal("beta", api.state.current().id)

    press("gb", " sleep  ●")
    local output = vim.api.nvim_get_current_buf()
    assert(views.is_managed(output) and vim.bo[output].readonly and not vim.bo[output].modifiable)
    assert(
        table
            .concat(vim.api.nvim_buf_get_lines(output, 0, -1, false), "\n")
            :find("live output marker", 1, true)
    )
    assert(tmux.resolve(live).running)
    fixture.equal({ 2, 0 }, { captures, attaches })
    fixture.equal("beta", api.state.current().id)
    press("<C-g>", "alpha owner")
    assert(
        not row("Completed") and not row("exit 7"),
        table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    )
    press("<C-g>", "beta owner")
    assert(row("beta owner") < row(second.id:sub(1, 8)))
    assert(not row("exit 7")) -- the open output tab can still have this workload's name
    assert(sidebar.close())
end, debug.traceback)
tmux.discover, tmux.resolve, tmux.capture, tmux.capture_history, tmux.attach =
    discover, resolve, capture, capture_history, attach
vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, failure)
