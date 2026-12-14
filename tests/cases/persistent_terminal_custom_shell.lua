local opts = require("sess.api.opts")
local configured, setup_err = opts.setup({ integrations = { tmux = { aliases = {} } } })
assert(
    not configured and setup_err:find("unknown tmux integration option: aliases", 1, true),
    setup_err
)

if vim.fn.executable("tmux") ~= 1 or vim.fn.executable("bash") ~= 1 or not vim.uv.getuid then
    return
end

for _, invalid in ipairs({
    true,
    { shell = "" },
    { script_file = false },
    { script = "a\0b" },
    { other = "x" },
}) do
    local configured, err = opts.setup({ integrations = { tmux = { custom_shell = invalid } } })
    assert(not configured and err:find("custom_shell", 1, true), err)
end

vim.env.HOME = fixture.directory("home")
vim.env.XDG_CONFIG_HOME = fixture.directory("config")
vim.env.ZDOTDIR = vim.env.HOME
local bashrc = vim.env.HOME .. "/.bashrc"
local rc = "startup 'rc"
local bash_startup = { "export SESS_CUSTOM_FROM_FILE=loaded" }
vim.fn.writefile(bash_startup, bashrc)
vim.fn.writefile(bash_startup, fixture.root .. "/" .. rc)
vim.fn.writefile(bash_startup, vim.env.HOME .. "/.zshrc")
vim.fn.mkdir(vim.env.XDG_CONFIG_HOME .. "/fish", "p")
vim.fn.writefile(
    { "set -gx SESS_CUSTOM_FROM_FILE loaded" },
    vim.env.XDG_CONFIG_HOME .. "/fish/config.fish"
)

local function check(case)
    fixture.startup(([=[
check(function()
    local case = %s
    local root = vim.env.SESS_TEST_ROOT
    assert(require("sess").setup({
        store_path = root .. "/store",
        smart_auto_load = "none",
        auto_save = false,
        integrations = { tmux = {
            server_name = "custom-shell",
            interactive_commands = case.interactive,
            custom_shell = case.custom,
        } },
    }))
    vim.fn.delete(root .. "/result")
    local tmux = require("sess.terminal.tmux")
    local term, err = tmux.create("owner", root, "bash", case.command, "-c")
    if case.error then
        assert(not term and err:find(case.error, 1, true), err)
        return
    end
    assert(term, err)
    local view_buf, client
    if case.command == "" then
        assert(require("sess.terminal.views").open(term))
        view_buf = vim.api.nvim_get_current_buf()
        client = vim.b.terminal_job_id
        vim.fn.chansend(client, "sess_test\r")
    else
        local finished, resolve_err
        local exited = vim.wait(2000, function()
            finished, resolve_err = tmux.resolve(term)
            return finished and not finished.running
        end)
        assert(exited, resolve_err or "the command did not finish")
        assert(finished.status == (case.status or 0), vim.inspect(finished.status))
    end
    local actual
    local matched = vim.wait(2000, function()
        if vim.fn.filereadable(root .. "/result") == 1 then
            actual = vim.fn.readfile(root .. "/result")
            return vim.deep_equal(actual, { case.expected })
        end
    end)
    assert(matched, "unexpected shell output: " .. vim.inspect(actual))
    if view_buf then
        -- Keep the server running so a missing pane can't be confused with
        -- another pane that tmux happens to pick as its default target.
        local sibling = assert(tmux.create("owner", root, "bash", "exit 0", "-c"))
        local check_completion = tmux.check_completion
        local interrupted = false
        tmux.check_completion = function(expected, callback, client_exited)
            if client_exited and not interrupted then
                interrupted = true
                callback(false, nil, false)
                return
            end
            check_completion(expected, callback, client_exited)
        end
        vim.fn.chansend(client, "exit\r")
        assert(vim.wait(3000, function()
            return not vim.api.nvim_buf_is_valid(view_buf)
        end), "custom shell exit left its terminal view open")
        assert(interrupted, "the first post-exit check should have been interrupted")
        assert(tmux.resolve(sibling), "closing the view removed another pane")
    end
end)
]=]):format(vim.inspect(case)))
end

local bash_function =
    [[sess_test() { printf '%s\n' "${SESS_CUSTOM_FROM_FILE-unset}:inline" > result; }]]

local ok, err = xpcall(function()
    check({
        custom = { shell = "bash", script = bash_function },
        command = "",
        expected = "unset:inline",
    })
    check({
        custom = { shell = "bash", script_file = bashrc, script = bash_function },
        command = "",
        expected = "loaded:inline",
    })
    check({
        custom = { shell = "bash", script_file = rc, script = bash_function },
        interactive = true,
        command = "sess_test; exit 7",
        status = 7,
        expected = "loaded:inline",
    })
    local legacy_command = [[printf '%s\n' "${SESS_CUSTOM_FROM_FILE-unset}" > result]]
    check({
        custom = { shell = "missing-shell", script_file = "missing" },
        command = legacy_command,
        expected = "unset",
    })
    check({
        custom = { script_file = "missing", script = "exit 42" },
        interactive = true,
        command = legacy_command,
        expected = "loaded",
    })
    check({
        custom = { shell = "bash", script_file = "missing" },
        command = "",
        error = "cannot read custom_shell.script_file",
    })
    if vim.fn.executable("zsh") == 1 then
        check({
            custom = { shell = "zsh", script = bash_function },
            command = "",
            expected = "unset:inline",
        })
        check({
            custom = { shell = "zsh", script_file = rc, script = bash_function },
            interactive = true,
            command = "sess_test; exit 7",
            status = 7,
            expected = "loaded:inline",
        })
    end
    if vim.fn.executable("fish") == 1 then
        local fish_function = [[
function sess_test
    if not set -q SESS_CUSTOM_FROM_FILE
        printf '%s\n' unset:inline > result
    else
        printf '%s\n' "$SESS_CUSTOM_FROM_FILE":inline > result
    end
end
]]
        check({
            custom = { shell = "fish", script = fish_function },
            command = "",
            expected = "unset:inline",
        })
        check({
            custom = {
                shell = "fish",
                script_file = vim.env.XDG_CONFIG_HOME .. "/fish/config.fish",
                script = fish_function,
            },
            interactive = true,
            command = "sess_test; exit 7",
            status = 7,
            expected = "loaded:inline",
        })
    end
end, debug.traceback)
vim.system({ "tmux", "-L", "custom-shell", "kill-server" }):wait()
assert(ok, err)
