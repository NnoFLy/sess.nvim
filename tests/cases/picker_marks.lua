fixture.setup()

local api = require("sess.api")
local _, _, first = api.session.create(fixture.directory("first"), { name = "first" })
local _, _, second = api.session.create(fixture.directory("second"), { name = "second" })
assert(api.session.set_mark(first, "a"))
assert(api.session.set_mark(first, "b"))

local picker = { prompt_bufnr = 0 }
local selected =
    { value = { provider = "mark", data = { mark = "b", id = first.id, session = first } } }
package.loaded["telescope.actions"] = {}
package.loaded["telescope.finders"] = {}
package.loaded["telescope.actions.state"] = {
    get_current_picker = function()
        return picker
    end,
    get_selected_entry = function()
        return selected
    end,
}
local actions = require("telescope._extensions.sess.actions")
local function clear()
    local result = actions.clear_selected_mark(0, selected.value)
    assert(not picker._sess_action_pending)
    return result
end

vim.fn.confirm = function(question)
    assert(question:find("@b", 1, true))
    return 2
end
assert(clear() == nil)
assert(api.session.get_by_mark("b"))

vim.fn.confirm = function()
    assert(api.session.set_mark(second, "b", { replace = true }))
    return 1
end
assert(clear() == false)
local found, _, owner = api.session.get_by_mark("b")
assert(found and owner.id == second.id)

selected.value.data = { mark = "b", id = second.id, session = second }
vim.fn.confirm = function()
    actions.cancel_action(picker)
    return 1
end
assert(clear() == nil)
assert(api.session.get_by_mark("b"))

vim.fn.confirm = function()
    return 1
end
assert(clear())
assert(not api.session.get_by_mark("b"))
assert(api.session.get_by_mark("a"), "clearing a selected mark cleared a different one")

-- A replacement confirmation applies only to the owner shown in the prompt.
local _, _, third = api.session.create(fixture.directory("third"), { name = "third" })
selected.value = second
vim.ui.input = function(_, callback)
    callback("a")
end
vim.fn.confirm = function(question)
    assert(question:find("@a on first", 1, true))
    assert(api.session.set_mark(third, "a", { replace = true }))
    return 1
end
actions.mark_session(0, selected.value)
assert(not picker._sess_action_pending)
local still_marked, _, current_owner = api.session.get_by_mark("a")
assert(
    still_marked and current_owner.id == third.id,
    "replaced a mark that moved during confirmation"
)

-- The displayed owner may also be replaced by a new session with the same ID.
assert(api.session.set_mark(second, "b"))
selected.value = { provider = "mark", data = { mark = "b", id = second.id, session = second } }
local replacement
vim.fn.confirm = function()
    assert(api.session.delete(second))
    local made, err
    made, err, replacement =
        api.session.create(fixture.directory("replacement"), { id = second.id })
    assert(made, err)
    assert(api.session.set_mark(replacement, "b", { replace = true }))
    return 1
end
assert(clear() == false)
local kept, _, replacement_owner = api.session.get_by_mark("b")
assert(kept and replacement_owner.metadata.cwd == replacement.metadata.cwd)
