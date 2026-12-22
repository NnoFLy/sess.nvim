vim.cmd.runtime("plugin/sess.lua")
fixture.setup()
assert(not package.loaded["sess.api"], "setup should not load the public API facade")
assert(not package.loaded["sess.api.session"], "setup should not load session operations")

local function loaded_handlers()
    local handlers = vim.tbl_filter(function(name)
        return vim.startswith(name, "sess.ui.commands.")
    end, vim.tbl_keys(package.loaded))
    table.sort(handlers)
    return handlers
end

local telescope_attempts = 0
package.preload["telescope"] = function()
    telescope_attempts = telescope_attempts + 1
    error("Telescope unavailable")
end
local log = require("sess.log")
local messages, errors = {}, {}
log.info = function(message)
    messages[#messages + 1] = message
end
log.error = function(message)
    errors[#errors + 1] = message
end

fixture.equal({}, loaded_handlers())
vim.cmd("Sess cleanup")
fixture.equal({ "Trash cleanup is disabled; set trash_retention_days to enable it" }, messages)
fixture.equal({ "sess.ui.commands.cleanup" }, loaded_handlers())
assert(telescope_attempts == 0)
assert(not package.loaded["sess.ui.telescope"])

vim.cmd("Sess delete-all unexpected")
fixture.equal({ "Too many arguments for delete-all: expected at most 0 arguments" }, errors)
fixture.equal({ "sess.ui.commands.cleanup" }, loaded_handlers())

local routes = vim.fn.getcompletion("Sess ", "cmdline")
assert(vim.list_contains(routes, "sidebar"))
fixture.equal({ "sess.ui.commands.cleanup" }, loaded_handlers())
assert(telescope_attempts == 0)

vim.cmd("Sess")
assert(telescope_attempts == 1)
assert(#errors == 2 and errors[2]:find("requires telescope.nvim", 1, true))
fixture.equal({ "sess.ui.commands.cleanup" }, loaded_handlers())

local ok, err = require("sess").setup({ sidebar = { enabled = false } })
assert(ok == false and err == "sess.nvim is already loaded")
assert(vim.list_contains(vim.fn.getcompletion("Sess ", "cmdline"), "sidebar"))
fixture.equal({ "sess.ui.commands.cleanup" }, loaded_handlers())
assert(telescope_attempts == 1)
