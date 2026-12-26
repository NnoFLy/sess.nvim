vim.cmd.runtime("plugin/sess.lua")
fixture.setup()

local api = require("sess.api")
local log = require("sess.log")
local errors = {}
log.error = function(message)
    errors[#errors + 1] = message
end

fixture.equal({ "agent-info" }, vim.fn.getcompletion("Sess agent-i", "cmdline"))
fixture.equal({}, vim.fn.getcompletion("Sess agent-info ", "cmdline"))
assert(not package.loaded["sess.ui.commands.agent_info"])
vim.cmd("Sess agent-info unexpected")
vim.cmd("Sess agent-info")

local ok, err, session = api.session.create(fixture.directory("project"))
assert(ok, err)
assert(api.session.load(session.id))
vim.cmd("Sess agent-info")
fixture.equal({
    "Too many arguments for agent-info: expected at most 0 arguments",
    "no current session",
    "No focused agent in the current session",
}, errors)

local edit_window = vim.api.nvim_get_current_win()
vim.cmd("new")
local agent_buffer = vim.api.nvim_get_current_buf()
assert(api.agent.register(nil, { id = "registered", name = "Test agent", bufnr = agent_buffer }))
assert(api.agent.focus(nil, "registered"))
assert(api.agent.report(nil, "registered", {
    source = "test",
    seq = 1,
    status = "done",
    info = "PRIVATE REPORT TEXT",
}))
vim.api.nvim_set_current_win(edit_window)

local output = vim.api.nvim_exec2("Sess agent-info", { output = true }).output
assert(output:find("Agent: Test agent", 1, true), output)
assert(output:find("Session: " .. session.metadata.name, 1, true), output)
assert(output:find("Status: finished", 1, true), output)
assert(output:find("Evidence: verified", 1, true), output)
assert(not output:find("PRIVATE REPORT TEXT", 1, true), output)
assert(vim.api.nvim_get_current_win() == edit_window)
local still_ok, still_err, focused = api.agent.focused()
assert(still_ok, still_err)
assert(focused and focused.status == "done")
assert(#errors == 3)
assert(not package.loaded["sess.ui.telescope"])
