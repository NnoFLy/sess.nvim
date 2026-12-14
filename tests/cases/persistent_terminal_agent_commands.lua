if vim.fn.executable("tmux") ~= 1 then
    return
end

local bin = fixture.directory("bin")
local project = fixture.directory("project")
vim.env.PATH = bin .. ":" .. vim.env.PATH
vim.o.shell = "/bin/sh"
vim.o.shellcmdflag = "-c"
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    smart_auto_load = "none",
    auto_save = false,
    integrations = { tmux = { server_name = "agent-commands", agent_resume = true } },
}))

local api = require("sess.api")
local operations = require("sess.terminal.operations")
local function tmux(...)
    return vim.system({ "tmux", "-L", "agent-commands", ... }, { text = true }):wait(1500)
end

local function create(command)
    local ok, err, pane = operations.create(command)
    assert(ok, err)
    return pane
end

local function check_output(path, expected)
    assert(
        vim.wait(4000, function()
            return vim.fn.filereadable(path) == 1 and #vim.fn.readfile(path) >= #expected
        end),
        "agent did not write " .. path
    )
    fixture.equal(expected, vim.fn.readfile(path))
end

local ok, failure = xpcall(function()
    assert(api.session.create(project, { id = "agents" }))
    assert(api.session.load("agents"))
    local shell = create("")
    for _, invocation in ipairs({
        { "pi", "update", "--extensions" },
        { "claude", "--version" },
        { "codex", "--version" },
    }) do
        local provider = invocation[1]
        local executable = bin .. "/" .. provider
        assert(vim.fn.writefile({
            "#!/bin/sh",
            'printf \'%s\\n\' "${SESS_AGENT_REPORT-unset}" "$@"',
        }, executable) == 0)
        assert(vim.uv.fs_chmod(executable, tonumber("700", 8)))
        local command = table.concat(invocation, " ")
        local expected = vim.list_extend({ "unset" }, invocation, 2)
        local direct = fixture.root .. "/" .. provider .. "-direct"
        create(command .. " > " .. vim.fn.shellescape(direct) .. "; read input")
        check_output(direct, expected)

        local typed = fixture.root .. "/" .. provider .. "-typed"
        local line = command .. " > " .. vim.fn.shellescape(typed)
        local send = tmux("send-keys", "-t", shell.pane, "-l", line)
        assert(send.code == 0, send.stderr)
        local enter = tmux("send-keys", "-t", shell.pane, "Enter")
        assert(enter.code == 0, enter.stderr)
        check_output(typed, expected)
    end
end, debug.traceback)
tmux("kill-server")
assert(ok, failure)
