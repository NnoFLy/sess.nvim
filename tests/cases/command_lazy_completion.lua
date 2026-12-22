vim.cmd.runtime("plugin/sess.lua")

local function loaded_sess_modules()
    return vim.tbl_filter(function(name)
        return name == "sess" or vim.startswith(name, "sess.")
    end, vim.tbl_keys(package.loaded))
end

fixture.equal({ "sess.ui.command" }, loaded_sess_modules())
local telescope_attempts = 0
package.preload["telescope"] = function()
    telescope_attempts = telescope_attempts + 1
    error("Telescope unavailable")
end

local routes = vim.fn.getcompletion("Sess ", "cmdline")
assert(vim.list_contains(routes, "save"))
assert(vim.list_contains(routes, "term:"))
assert(not vim.list_contains(routes, "sidebar"))
fixture.equal({ "down", "up" }, vim.fn.getcompletion("Sess move ", "cmdline"))
fixture.equal({}, vim.fn.getcompletion("Sess rename ", "cmdline"))
local loaded = loaded_sess_modules()
table.sort(loaded)
fixture.equal({
    "sess.agent.program_status_token",
    "sess.api.opts",
    "sess.ui.command",
    "sess.ui.picker_query",
    "sess.ui.window",
}, loaded)
assert(telescope_attempts == 0)

local origin
local git = require("sess.worktree.git")
local discover = git.discover
git.discover = function(directory)
    origin = directory
    return {
        worktrees = { { current = true, branch = "local-branch", path = "/work tree" } },
        branches = { { kind = "remote", remote = "origin", branch = "remote-branch" } },
    }
end
local targets = vim.fn.getcompletion("Sess worktree ", "cmdline")
git.discover = discover
fixture.equal(vim.fn.getcwd(), origin)
fixture.equal(
    { "/work\\ tree", "local-branch", "origin/remote-branch", "remote-branch", "remove" },
    targets
)
assert(not package.loaded["sess.api"])
assert(not package.loaded["sess.api.agent"])
assert(not package.loaded["sess.terminal.tmux"])
assert(not package.loaded["sess.ui.commands.worktree"])

local messages = {}
require("sess.log").error = function(message)
    messages[#messages + 1] = message
end
vim.cmd("Sess cleanup")
fixture.equal({ 'sess.nvim is not configured; call require("sess").setup() first' }, messages)
assert(not package.loaded["sess.ui.commands.cleanup"])
assert(telescope_attempts == 0)
