fixture.setup()

local api = require("sess.api")
local saved, save_err, healthy =
    api.session.create(fixture.directory("healthy"), { name = "healthy" })
assert(saved, save_err)
assert(require("sess.storage").create("broken"))

local warnings = {}
vim.notify = function(message)
    table.insert(warnings, message)
end

require("sess.ui.command").setup()

local names = vim.fn.getcompletion("Sess load ", "cmdline")
assert(vim.list_contains(names, "healthy"))
fixture.equal({}, warnings, "completion must not interrupt typing")
vim.cmd("Sess diagnostics")
local diagnostic_buf = vim.api.nvim_get_current_buf()
local diagnostic_text = table.concat(vim.api.nvim_buf_get_lines(diagnostic_buf, 0, -1, false), "\n")
assert(diagnostic_text:find("broken", 1, true))
assert(not vim.bo[diagnostic_buf].modifiable)
vim.cmd.close()

-- Test the adapter contract without installing Telescope or its dependencies.
package.loaded["telescope"] = {
    register_extension = function(extension)
        return extension
    end,
}
package.loaded["telescope.actions"] = {}
package.loaded["telescope.actions.state"] = {}
package.loaded["telescope.config"] =
    { values = {
        generic_sorter = function()
            return {}
        end,
    } }
package.loaded["telescope.pickers"] = {}
package.loaded["telescope.finders"] = {
    new_table = function(options)
        return options
    end,
}

local finders = require("telescope._extensions.sess.finders")
local finder = finders.generate_new_finder()
fixture.equal(1, #finder.results)
fixture.equal(1, #warnings)
assert(warnings[1]:find("broken", 1, true))
finders.generate_new_finder()
finders.directory_context()
fixture.equal(1, #warnings, "both pickers share catalog warning state")

-- A clean scan lets the picker warn again when the issue returns.
local original_list = api.session.list
api.session.list = function()
    return true, nil, { healthy }, {}
end
finders.directory_context()
api.session.list = original_list
finders.generate_new_finder()
fixture.equal(2, #warnings)

local pinned_created, pinned_err, pinned =
    api.session.create(fixture.directory("pinned"), { name = "pinned" })
assert(pinned_created, pinned_err)
local other_created, other_err, other =
    api.session.create(fixture.directory("other"), { name = "other" })
assert(other_created, other_err)
assert(api.session.load(other.id))
assert(api.session.toggle_pin(pinned.id))

local function visible_session_ids()
    local session_finder = finders.generate_new_finder()
    local ids = {}
    for _, result in ipairs(session_finder.results) do
        local entry = session_finder.entry_maker(result)
        if entry then
            ids[#ids + 1] = entry.value.id
        end
    end
    return ids
end

-- The current session is hidden until pinned, then shown first by default.
assert(not vim.tbl_contains(visible_session_ids(), other.id))
assert(api.session.toggle_pin(other.id))
fixture.equal(other.id, visible_session_ids()[1])
assert(api.session.toggle_pin(other.id))
assert(not vim.tbl_contains(visible_session_ids(), other.id))

-- An inactive pinned session comes before an unpinned active session.
assert(api.session.load(healthy.id))
assert(api.session.load(other.id))
fixture.equal({ pinned.id, healthy.id }, visible_session_ids())

local extension = require("telescope._extensions.sess")
assert(vim.tbl_isempty(extension.exports or {}))
assert(type(extension.setup) == "function")
