if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

fixture.setup()
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")
local start = vim.fn.jobstart

local ok, err = xpcall(function()
    require("sess.ui.command").setup()
    assert(require("sess.api").session.create(fixture.directory("cwd"), { id = "owner" }))
    local origin = vim.api.nvim_get_current_win()
    local original_tab = vim.api.nvim_get_current_tabpage()
    local original_buf = vim.api.nvim_get_current_buf()
    local original_tabs = vim.api.nvim_list_tabpages()
    vim.api.nvim_buf_set_lines(original_buf, 0, -1, false, { "unsaved work" })
    vim.o.splitright = true
    vim.o.splitbelow = true

    local function workload(cwd)
        local records = assert(tmux.discover("owner"))
        local record = vim.iter(records):find(function(item)
            return item.start_cwd == cwd
        end)
        assert(record and record.running, vim.inspect(records))
    end

    local function start_terminal(command, directory)
        local cwd = fixture.directory(directory)
        vim.cmd.lcd({ args = { cwd } })
        vim.cmd(command .. " term exec sleep 60")
        workload(cwd)
        local win = vim.api.nvim_get_current_win()
        assert(win ~= origin)
        local buf = vim.api.nvim_win_get_buf(win)
        fixture.equal("terminal", vim.bo[buf].buftype)
        assert(views.is_managed(buf))
        return win
    end

    local vertical = start_terminal("aboveleft vert Sess", "vertical cwd")
    fixture.equal(original_tabs, vim.api.nvim_list_tabpages())
    fixture.equal({ "row", { { "leaf", vertical }, { "leaf", origin } } }, vim.fn.winlayout())
    vim.api.nvim_win_close(vertical, true)

    local horizontal = start_terminal("hor Sess", "horizontal cwd")
    fixture.equal(original_tabs, vim.api.nvim_list_tabpages())
    fixture.equal({ "col", { { "leaf", origin }, { "leaf", horizontal } } }, vim.fn.winlayout())
    vim.api.nvim_win_close(horizontal, true)

    local tab_win = start_terminal("tab Sess", "tab cwd")
    local terminal_tab = vim.api.nvim_get_current_tabpage()
    fixture.equal({ original_tab, terminal_tab }, vim.api.nvim_list_tabpages())
    vim.api.nvim_win_close(tab_win, true)

    local first_tab_win = start_terminal("0tab Sess", "first tab cwd")
    terminal_tab = vim.api.nvim_get_current_tabpage()
    fixture.equal({ terminal_tab, original_tab }, vim.api.nvim_list_tabpages())
    vim.api.nvim_win_close(first_tab_win, true)

    vim.fn.jobstart = function(args, ...)
        return args[1] == "tmux" and -1 or start(args, ...)
    end
    local cwd = fixture.directory("failed split cwd")
    vim.cmd.lcd({ args = { cwd } })
    local attached, attach_err = pcall(vim.cmd, "vert Sess term exec sleep 60")
    assert(not attached and attach_err:find("reopen it with :Sess terms", 1, true), attach_err)
    workload(cwd)
    fixture.equal(original_tabs, vim.api.nvim_list_tabpages())
    fixture.equal({ origin }, vim.api.nvim_tabpage_list_wins(original_tab))
    fixture.equal(origin, vim.api.nvim_get_current_win())
    fixture.equal(original_buf, vim.api.nvim_get_current_buf())
    fixture.equal({ "unsaved work" }, vim.api.nvim_buf_get_lines(original_buf, 0, -1, false))
    assert(vim.bo[original_buf].modified)
end, debug.traceback)

vim.fn.jobstart = start
vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, err)
