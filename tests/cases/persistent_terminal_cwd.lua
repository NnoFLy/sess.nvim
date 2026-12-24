if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

local project = fixture.directory("project")
local first = fixture.directory("first directory")
local second = fixture.directory("second % # | directory")
fixture.equal(false, require("sess.api.opts").terminal_follow_cwd_enabled())
vim.o.shell = "/bin/sh"
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    terminal_follow_cwd = true,
    auto_resume = false,
    auto_save = false,
    integrations = { tmux = { server_name = "cwd-follow" } },
}))

local function tmux(...)
    local result = vim.system({ "tmux", "-L", "cwd-follow", ... }):wait(1500)
    assert(result.code == 0, result.stderr)
    return result.stdout
end

local function cwd(win)
    local tabnr, winnr = unpack(vim.fn.win_id2tabwin(win))
    return vim.fn.getcwd(winnr, tabnr)
end

local function wait_for(predicate, message)
    assert(vim.wait(4000, predicate), message)
end

local ok, failure = xpcall(function()
    local api = require("sess.api")
    require("sess.ui.command").setup()
    assert(api.session.create(project, { id = "owner" }))
    local origin = vim.api.nvim_get_current_win()
    vim.cmd.tcd({ args = { project } })
    local global = vim.fn.getcwd(-1, -1)
    vim.cmd("vert Sess term")
    local terminal = vim.api.nvim_get_current_win()
    local pane = assert(require("sess.terminal.tmux").discover("owner"))[1].pane

    local function shell_cd(dir)
        tmux("send-keys", "-t", pane, "-l", "cd " .. vim.fn.shellescape(dir))
        tmux("send-keys", "-t", pane, "Enter")
    end

    shell_cd(first)
    wait_for(function()
        return cwd(terminal) == first
    end, "the terminal window did not follow the current pane directory")

    -- Also update background views without moving focus or changing other scopes.
    vim.cmd.split()
    local second_view = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(origin)
    shell_cd(second)
    if
        not vim.wait(4000, function()
            return cwd(terminal) == second and cwd(second_view) == second
        end)
    then
        error(vim.inspect({
            terminal = cwd(terminal),
            second_view = cwd(second_view),
            buffers = { vim.api.nvim_win_get_buf(terminal), vim.api.nvim_win_get_buf(second_view) },
            pane_cwd = tmux("display-message", "-p", "-t", pane, "#{pane_current_path}"),
        }))
    end
    fixture.equal(origin, vim.api.nvim_get_current_win())
    fixture.equal(project, cwd(origin))
    fixture.equal(project, vim.fn.getcwd(-1, 0))
    fixture.equal(global, vim.fn.getcwd(-1, -1))
    fixture.equal(project, require("sess.state").get_current_session().metadata.cwd)
    vim.api.nvim_set_current_win(terminal)
    fixture.equal(1, vim.fn.haslocaldir())
    vim.fn.writefile({}, second .. "/cwd-follow-match.txt")
    fixture.equal({ "cwd-follow-match.txt" }, vim.fn.getcompletion("edit cwd-follow-", "cmdline"))
end, debug.traceback)

vim.system({ "tmux", "-L", "cwd-follow", "kill-server" }):wait(1000)
assert(ok, failure)
