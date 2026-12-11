if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

fixture.setup()
vim.o.shell = "/bin/sh"
local api = require("sess.api")
local tmux = require("sess.terminal.tmux")
local operations = require("sess.terminal.operations")
local views = require("sess.terminal.views")

local ok, err = xpcall(function()
    local cwd = fixture.directory("cwd")
    assert(api.session.create(cwd, { id = "owner" }))
    local original = vim.api.nvim_get_current_win()
    local file = vim.api.nvim_get_current_buf()
    local created, create_err, record = operations.create("")
    assert(created, create_err)
    local live_win = vim.api.nvim_get_current_win()
    local live = vim.api.nvim_get_current_buf()
    local client = vim.b[live].terminal_job_id
    local function in_copy_mode()
        local result = vim.system({
            "tmux",
            "-L",
            "default",
            "display-message",
            "-p",
            "-t",
            record.pane,
            "#{pane_in_mode}",
        }, { text = true }):wait(1000)
        assert(result.code == 0, result.stderr)
        return vim.trim(result.stdout) == "1"
    end
    vim.api.nvim_chan_send(client, "seq 100; printf 'SCROLL READY\\n'\r")
    assert(vim.wait(1000, function()
        return assert(tmux.capture(record)):find("SCROLL READY", 1, true)
    end))
    assert(assert(tmux.capture_scrollback(record, true)):find("SCROLL READY", 1, true))
    -- Replay the SGR mouse-wheel event that Neovim forwards in Terminal mode.
    vim.api.nvim_chan_send(client, "\027[<64;6;4M")
    assert(vim.wait(1000, in_copy_mode), "mouse wheel did not enter tmux copy mode")
    local capture, capture_err = tmux.capture_scrollback(record, true)
    assert(not capture and not capture_err, capture_err)
    vim.api.nvim_chan_send(client, "q")
    assert(
        vim.wait(1000, function()
            return not in_copy_mode()
        end),
        "q did not return to live tmux input"
    )
    local split = vim.api.nvim_open_win(live, false, { split = "right", win = original })
    vim.api.nvim_buf_set_lines(file, 0, -1, false, { "unsaved work" })
    vim.api.nvim_chan_send(client, "printf 'FINAL OUTPUT\\n'; exit 0\r")
    assert(
        vim.wait(3000, function()
            return not vim.api.nvim_buf_is_valid(live)
        end),
        "the finished shell did not close its view automatically"
    )
    assert(not vim.api.nvim_win_is_valid(live_win) and not vim.api.nvim_win_is_valid(split))
    fixture.equal(file, vim.api.nvim_win_get_buf(original))
    fixture.equal({ "unsaved work" }, vim.api.nvim_buf_get_lines(file, 0, -1, false))
    assert(vim.bo[file].modified)
    fixture.equal(1, #vim.api.nvim_list_tabpages())

    local completed = assert(operations.list())[1]
    fixture.equal(record.id, completed.id)
    fixture.equal(0, completed.status)
    local scrollback, scrollback_err = tmux.capture_scrollback(record)
    assert(not scrollback and scrollback_err:find("has completed", 1, true))
    assert(assert(tmux.capture(completed)):find("FINAL OUTPUT", 1, true))
    vim.bo[file].modified = false
    assert(api.session.load("owner"))
    fixture.equal(1, #vim.api.nvim_list_tabpages())
    assert(operations.act("history", completed))
    local history = vim.api.nvim_get_current_buf()
    assert(vim.wait(500, function()
        local lines = vim.api.nvim_buf_get_lines(history, 0, -1, false)
        return table.concat(lines, "\n"):find("FINAL OUTPUT", 1, true)
    end))

    local running, run_err = operations.create("read done; printf 'COMMAND OUTPUT\\n'; exit 8")
    assert(running, run_err)
    local command_buf = vim.api.nvim_get_current_buf()
    local command_client = vim.b[command_buf].terminal_job_id
    vim.api.nvim_chan_send(command_client, "done\r")
    assert(
        vim.wait(3000, function()
            local output = table.concat(vim.api.nvim_buf_get_lines(command_buf, 0, -1, false), "\n")
            return views.agent_workload(command_buf, command_client) == false
                and output:find("COMMAND OUTPUT", 1, true)
                and output:find("Press Enter", 1, true)
        end),
        "the finished command did not leave its output and dismissal prompt visible"
    )
    vim.api.nvim_buf_delete(command_buf, { force = true })

    local started, start_err, immediate = operations.create("printf 'IMMEDIATE OUTPUT\\n'; exit 7")
    assert(started, start_err)
    local sole_win = vim.api.nvim_get_current_win()
    local sole_buf = vim.api.nvim_get_current_buf()
    local sole_client = vim.b[sole_buf].terminal_job_id
    vim.cmd.tabonly()
    local visible = vim.wait(3000, function()
        if views.agent_workload(sole_buf, sole_client) ~= false then
            return false
        end
        local output = table.concat(vim.api.nvim_buf_get_lines(sole_buf, 0, -1, false), "\n")
        return output:find("IMMEDIATE OUTPUT", 1, true) and output:find("Press Enter", 1, true)
    end)
    if not visible then
        local output = vim.api.nvim_buf_get_lines(sole_buf, 0, -1, false)
        local retained = tmux.capture(immediate)
        error(
            "the short-lived command did not leave its output visible: "
                .. vim.inspect({ output, retained })
        )
    end
    vim.api.nvim_buf_delete(sole_buf, { force = true })
    assert(vim.api.nvim_win_is_valid(sole_win))
    assert(vim.iter(assert(operations.list())):any(function(terminal)
        return terminal.status == 7
    end))
end, debug.traceback)

vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
