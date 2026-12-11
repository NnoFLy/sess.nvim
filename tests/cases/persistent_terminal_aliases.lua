if vim.fn.executable("tmux") ~= 1 or vim.fn.executable("bash") ~= 1 or not vim.uv.getuid then
    return
end

local opts = require("sess.api.opts")
for _, invalid in ipairs({
    true,
    { [1] = "true" },
    { ["a;b"] = "true" },
    { hi = {} },
    { hi = "a\0b" },
    { sess_editor = "true" },
}) do
    local configured, err = opts.setup({ integrations = { tmux = { aliases = invalid } } })
    assert(not configured and err:find("integrations.tmux.aliases", 1, true), err)
end

vim.env.HOME = fixture.directory("home")
vim.fn.writefile(
    { "export SESS_FROM_RC=yes", "alias sess_test_alias=false" },
    vim.env.HOME .. "/.bashrc"
)
vim.o.shell = vim.fn.exepath("bash")
local store = fixture.root .. "/store"
local function tmux_command(...)
    return vim.system({ "tmux", "-L", "aliases", ... }, { text = true }):wait()
end

local ok, err = xpcall(function()
    assert(require("sess").setup({
        store_path = store,
        smart_auto_load = "none",
        auto_save = false,
        integrations = {
            tmux = {
                server = "aliases",
                aliases = {
                    sess_test_alias = [[
                printf '%s\n' "$SESS_FROM_RC" "${NVIM-unset}" "$(sess_editor)" "$@" > alias-result
            ]],
                },
            },
        },
    }))
    require("sess.ui.command").setup()
    assert(require("sess.api").session.create(fixture.root, { id = "owner" }))
    vim.fn.serverstop(vim.v.servername)
    local first = vim.fn.serverstart(fixture.root .. "/first editor.sock")
    vim.cmd("Sess term")
    local job = vim.b.terminal_job_id
    local result = fixture.root .. "/alias-result"
    vim.fn.chansend(job, "sess_test_alias 'two words' '; #{pane_id}' ''\r")
    local expected = { "yes", "unset", first, "two words", "; #{pane_id}", "" }
    assert(
        vim.wait(2000, function()
            return vim.fn.filereadable(result) == 1
                and vim.deep_equal(vim.fn.readfile(result), expected)
        end),
        "the configured function did not receive the expected editor and arguments"
    )

    fixture.startup([=[
check(function()
    local root = vim.env.SESS_TEST_ROOT
    assert(require("sess").setup({
        store_path = root .. "/store",
        smart_auto_load = "none",
        auto_save = false,
        integrations = { tmux = { server = "aliases" } },
    }))
    vim.fn.serverstop(vim.v.servername)
    local second = vim.fn.serverstart(root .. "/second editor.sock")
    local tmux = require("sess.terminal.tmux")
    local term = assert(tmux.discover("owner"))[1]
    assert(require("sess.terminal.views").open(term))
    vim.fn.chansend(vim.b.terminal_job_id, "sess_test_alias reattached\r")
    assert(vim.wait(2000, function()
        return vim.deep_equal(vim.fn.readfile(root .. "/alias-result"), { "yes", "unset", second, "reattached" })
    end), "the shell did not pick up the new editor")
end)
]=])

    local tmux = require("sess.terminal.tmux")
    local command = assert(tmux.create(
        "owner",
        fixture.root,
        vim.o.shell,
        [[
        declare -F sess_test_alias > command-result
    ]]
    ))
    assert(vim.wait(2000, function()
        return not assert(tmux.resolve(command)).running
    end))
    fixture.equal({}, vim.fn.readfile(fixture.root .. "/command-result"))
end, debug.traceback)
tmux_command("kill-server")
assert(ok, err)
