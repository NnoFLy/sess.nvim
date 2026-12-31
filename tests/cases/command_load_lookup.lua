fixture.setup()
require("sess.ui.command").setup()
local api = require("sess.api")
local root = fixture.root
local spaced = fixture.directory("path with space")
local status_dir = fixture.directory("status")
local saved_dir = fixture.directory("saved")
vim.fn.writefile({}, root .. "/file")

local errors = {}
require("sess.log").error = function(message)
    errors[#errors + 1] = message
end

local function expect_error(command, message)
    local before = #errors
    vim.cmd(command)
    fixture.equal(before + 1, #errors)
    fixture.equal(message, errors[#errors])
end

local candidate = "./path with space"
local escaped = vim.fn.fnameescape(candidate)
assert(not vim.list_contains(vim.fn.getcompletion("Sess load path", "cmdline"), escaped))
assert(vim.list_contains(vim.fn.getcompletion("Sess load ./path", "cmdline"), escaped .. "/"))
expect_error(
    "Sess load path\\ with\\ space",
    "session not found: path with space; to use the directory, run :Sess load " .. escaped
)
expect_error("Sess load absent", "session not found: absent")
expect_error("Sess load file", "session not found: file")
local listed, err, sessions = api.session.list()
assert(listed, err)
fixture.equal({}, sessions)
assert(api.state.current() == nil)

vim.cmd("Sess load " .. escaped)
fixture.equal(spaced, api.state.current().metadata.cwd)
local created, create_err, named = api.session.create(saved_dir, { name = "status" })
assert(created, create_err)
local count = #errors
vim.cmd("Sess load status")
fixture.equal(named.id, api.state.current().id)
fixture.equal(saved_dir, api.state.current().metadata.cwd)
vim.cmd.lcd(root)
vim.cmd("Sess load ./status")
fixture.equal(status_dir, api.state.current().metadata.cwd)
fixture.equal(count, #errors)

-- An unreadable saved record is not a clean miss, even when a directory exists.
assert(require("sess.storage").create("broken"))
fixture.directory("unmatched")
vim.cmd.lcd(root)
vim.cmd("Sess load unmatched")
fixture.equal(count + 1, #errors)
assert(errors[#errors]:find("damaged store", 1, true))
assert(not errors[#errors]:find(":Sess load ./unmatched", 1, true))
fixture.equal(status_dir, api.state.current().metadata.cwd)
