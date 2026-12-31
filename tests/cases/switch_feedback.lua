fixture.setup()
local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
local log = require("sess.log")
require("sess.ui.command").setup()

local alpha, beta = fixture.directory("alpha"), fixture.directory("beta")
assert(api.session.create(alpha))
assert(api.session.create(beta))

local messages = {}
log.info = function(message)
    messages[#messages + 1] = message
end

vim.cmd("Sess load alpha")
fixture.equal({ "Current session: alpha" }, messages)
messages = {}

assert(sidebar.open(false))
vim.cmd("Sess load beta")
assert(
    vim.wait(1000, function()
        return sidebar.session_visible(api.state.current())
    end),
    "expected the sidebar to identify the current destination"
)
local checked_feedback = false
vim.schedule(function()
    checked_feedback = true
end)
assert(vim.wait(1000, function()
    return checked_feedback
end))
fixture.equal({}, messages)

vim.cmd("Sess save")
fixture.equal({ "Saved session snapshot: beta" }, messages)
messages = {}

local created = fixture.directory("new project")
vim.cmd("Sess load " .. vim.fn.fnameescape(created))
fixture.equal({ "Current session: new project" }, messages)
messages = {}

vim.cmd("Sess workspace " .. vim.fn.fnameescape(alpha))
fixture.equal({ "Workspace anchor: " .. alpha }, messages)
messages = {}

local long_name = "a destination too long for the sidebar"
local ok, err, long_session = api.session.create(fixture.directory(long_name))
assert(ok, err)
vim.cmd("Sess load alpha")
assert(vim.wait(1000, function()
    return sidebar.session_visible(api.state.current())
end))
vim.api.nvim_win_set_width(assert(require("sess.editor").sidebar_window()), 20)
vim.cmd("Sess load " .. long_session.id)
assert(vim.wait(1000, function()
    return #messages > 0
end))
fixture.equal({ "Current session: " .. long_name }, messages)

assert(sidebar.close())
messages = {}
vim.cmd("Sess next")
fixture.equal({ "Current session: alpha" }, messages)
