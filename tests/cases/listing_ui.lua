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

local actions = require("telescope._extensions.sess.actions")
local action_state = package.loaded["telescope.actions.state"]
local selected
local picker = { prompt_bufnr = 42 }
action_state.get_selected_entry = function()
    return { value = selected }
end
action_state.get_current_picker = function()
    return picker
end

local function check_delete_prompt(item, membership, effect)
    selected = item
    local prompts = 0
    vim.fn.confirm = function(message, _, default)
        prompts = prompts + 1
        fixture.equal(2, default)
        assert(message:find('Delete session "' .. item.metadata.name .. '"?', 1, true))
        assert(message:find("Path: " .. item.metadata.cwd, 1, true))
        assert(message:find("State: " .. membership, 1, true))
        assert(message:find("moves the stored session to trash", 1, true))
        if effect then
            assert(message:find(effect, 1, true))
        else
            assert(not message:find("This also", 1, true))
        end
        return default
    end
    actions.delete_session(42)
    fixture.equal(1, prompts)
    fixture.equal("Cancelled", picker._sess_action_status)
    assert(api.session.get(item))
end
check_delete_prompt(other, "current", "closes the current session's editing layout")
check_delete_prompt(healthy, "active", "removes the session from the active list")
assert(api.session.unload(pinned.id))
check_delete_prompt(pinned, "saved-only")
local active = api.state.active
api.state.active = function()
    error("active membership unavailable")
end
check_delete_prompt(pinned, "unknown")
api.state.active = active

-- A result code is not an exception, but neither failure is a successful copy.
local original_setreg = vim.fn.setreg
local function copy_status(write)
    vim.fn.setreg = function(register, value)
        fixture.equal("+", register)
        fixture.equal(selected.metadata.cwd, value)
        return write()
    end
    actions.copy_path(42)
    assert(not picker._sess_action_pending)
    return picker._sess_action_status
end

local failure_status = copy_status(function()
    return 1
end)
fixture.equal("Failed: failed to copy session path", failure_status)

local exception_status = copy_status(function()
    error("clipboard unavailable")
end)
assert(exception_status:find("clipboard unavailable", 1, true))

local success_status = copy_status(function()
    return 0
end)
fixture.equal("Copied path", success_status)
vim.fn.setreg = original_setreg

-- Replacing the same name and ID while the prompt is open must not delete
-- the new snapshot, even if it is still active and not current.
selected = healthy
local replacement
vim.fn.confirm = function()
    assert(api.session.delete(healthy))
    local ok, err
    ok, err, replacement = api.session.create(fixture.directory("replacement"), {
        id = healthy.id,
        name = healthy.metadata.name,
    })
    assert(ok, err)
    assert(api.session.load(other.id))
    return 1
end
actions.delete_session(42)
local found, _, retained = api.session.get(replacement)
assert(found)
fixture.equal(replacement.metadata.cwd, retained.metadata.cwd)
assert(picker._sess_action_status:find("selected session changed before deletion", 1, true))

-- The old rendered entry also fails before a new confirmation starts.
vim.fn.confirm = function()
    error("stale selection prompted for deletion")
end
actions.delete_session(42)
assert(picker._sess_action_status:find("refresh and reselect", 1, true))

-- Replacing the picker during the terminal prompt cancels the old request
-- without releasing the lock belonging to an action on the new picker.
selected = replacement
vim.fn.confirm = function()
    return 1
end
local original_delete = api.session._delete_selected
local terminal = require("sess.ui.terminal")
local original_terminal_confirm = terminal.confirm_session
local old_picker, rename_done = picker
vim.ui.input = function(_, done)
    rename_done = done
end
terminal.confirm_session = function()
    actions.on_picker_close(old_picker)
    picker = { prompt_bufnr = 42 }
    actions.rename_session(42)
    assert(rename_done and picker._sess_action_pending)
    return "stop"
end
api.session._delete_selected = function(item, _, options)
    fixture.equal(replacement.id, item.id)
    fixture.equal("cancel", options.confirm({}))
    return false, "delete cancelled"
end
actions.delete_session(42)
api.session._delete_selected = original_delete
terminal.confirm_session = original_terminal_confirm
fixture.equal("Cancelled", old_picker._sess_action_status)
assert(picker._sess_action_pending)
rename_done(nil)
assert(not picker._sess_action_pending)
assert(api.session.get(replacement))

selected = pinned
actions.delete_session(42)
assert(not api.session.get(pinned))
fixture.equal('[sess.nvim] Moved session "pinned" to trash.', warnings[#warnings])
