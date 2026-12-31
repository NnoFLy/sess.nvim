fixture.setup()
local api = require("sess.api")
local ok, _, old = api.session.create(fixture.directory("old"), { id = "old-id" })
assert(ok)
local created, _, other = api.session.create(fixture.directory("other"), { name = old.id })
assert(created)
assert(api.session.delete(old))

package.loaded["telescope.actions"] = { close = function() end }
package.loaded["telescope.finders"] = {
    new_table = function(spec)
        return spec
    end,
}
package.loaded["telescope.actions.state"] = {
    get_selected_entry = function()
        return { value = old }
    end,
}
local actions = require("telescope._extensions.sess.actions")
local confirmations = 0
vim.fn.confirm = function()
    confirmations = confirmations + 1
    return 1
end
vim.notify = function() end

-- A vanished ID must not resolve to a different session with that name.
actions.delete_session(0)
fixture.equal(0, confirmations)
assert(api.session.get(other))
fixture.equal(other.id, api.state.current().id)

-- A confirmation can outlive the on-disk session it was shown for.
local replacement
local selection = package.loaded["telescope.actions.state"]
selection.get_selected_entry = function()
    return { value = other }
end
vim.fn.confirm = function()
    assert(api.session.delete(other))
    local made
    made, _, replacement = api.session.create(fixture.directory("replacement"), { id = other.id })
    assert(made)
    return 1
end
actions.delete_session(0)
assert(replacement and api.session.get(replacement))
fixture.equal(replacement.metadata.cwd, api.state.current().metadata.cwd)

-- Context changes release the lock, and an older input callback cannot use
-- or clear the token belonging to a newer prompt.
selection.get_selected_entry = function()
    return { value = replacement }
end
local picker = { prompt_bufnr = 0 }
selection.get_current_picker = function()
    return picker
end
local input
vim.ui.input = function(_, callback)
    input = callback
end
actions.rename_session(0)
local rename = assert(input)
actions.cancel_action(picker)
assert(not picker._sess_action_pending)
actions.mark_session(0, replacement)
assert(input ~= rename and picker._sess_action_pending)
rename("wrong name")
local found, _, item = api.session.get(replacement)
assert(found)
fixture.equal(replacement.metadata.name, item.metadata.name)
assert(picker._sess_action_pending)
input(nil)
assert(not picker._sess_action_pending)

-- A reused catalog ID or replaced workspace record is not a match for the
-- closed search. Strict restoration leaves Telescope's new default alone.
local picker_selection = require("telescope._extensions.sess.selection")
local restored = {}
local resumed_picker = {
    set_selection = function(_, row)
        restored[#restored + 1] = row
    end,
}
local old_key = picker_selection.resume_key(other)
assert(not picker_selection.restore(resumed_picker, { results = { replacement } }, old_key))
fixture.equal({}, restored)
assert(picker_selection.restore(resumed_picker, { results = { replacement, other } }, old_key))
fixture.equal({ 2 }, restored)

local old_workspace = { provider = "ws", id = "/same", data = { identity = { ino = 1 } } }
local new_workspace = { provider = "ws", id = "/same", data = { identity = { ino = 2 } } }
assert(
    not picker_selection.restore(
        resumed_picker,
        { results = { new_workspace } },
        picker_selection.resume_key(old_workspace)
    )
)
fixture.equal({ 2 }, restored)
