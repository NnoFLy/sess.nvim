if vim.fn.executable("tmux") ~= 1 or vim.fn.executable("bash") ~= 1 or not vim.uv.getuid then
    return
end

local opts = require("sess.api.opts")
vim.env.HOME = fixture.directory("home")
vim.env.BASH_ENV = nil
vim.env.SESS_TEST_SHELL_STARTUP = nil
vim.fn.writefile({ "export SESS_TEST_SHELL_STARTUP=loaded" }, vim.env.HOME .. "/.bashrc")

local function check_command(option, expected)
    fixture.startup(([=[
check(function()
    local root = vim.env.SESS_TEST_ROOT
    assert(require("sess").setup({
        store_path = root .. "/store",
        smart_auto_load = "none",
        auto_save = false,
        integrations = { tmux = { server_name = "shell-startup", %s } },
    }))
    local tmux = require("sess.terminal.tmux")
    local term = assert(tmux.create(
        "owner",
        root,
        vim.fn.exepath("bash"),
        [[printf '%%s\n' "${SESS_TEST_SHELL_STARTUP-unset}" > command-result; exit 7]],
        "-c"
    ))
    local finished
    assert(vim.wait(2000, function()
        finished = assert(tmux.resolve(term))
        return not finished.running
    end), "the command did not finish")
    assert(finished.status == 7, vim.inspect(finished.status))
    local actual = vim.fn.readfile(root .. "/command-result")[1]
    assert(actual == %q, "unexpected startup variable: " .. tostring(actual))
end)
]=]):format(option, expected))
end

local ok, err = xpcall(function()
    check_command("", "unset")
    check_command("interactive_commands = true", "loaded")

    local configured, setup_err =
        opts.setup({ integrations = { tmux = { interactive_commands = "yes" } } })
    assert(not configured and setup_err:find("interactive_commands must be a boolean", 1, true))
end, debug.traceback)
vim.system({ "tmux", "-L", "shell-startup", "kill-server" }):wait()
assert(ok, err)
