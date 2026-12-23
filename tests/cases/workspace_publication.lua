local move_cursor_on_create
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = true,
    auto_save = false,
    hooks = {
        before_transition = function(event)
            if move_cursor_on_create and event.operation == "create" then
                vim.api.nvim_win_set_cursor(0, { 2, 0 })
            end
        end,
    },
}))
local api = require("sess.api")
local storage = require("sess.storage")

local empty = fixture.directory("empty")
local source = fixture.directory("source")
local member = fixture.directory("member")
local destination = fixture.directory("destination")
assert(storage.write_workspace(empty, { version = 1, anchor = empty, active_ids = {} }))
assert(api.workspace.switch(empty))

-- Another editor may update the record; this editor hasn't managed a session.
local external =
    { version = 1, anchor = empty, active_ids = { "external" }, current_id = "external" }
assert(storage.write_workspace(empty, external))
local exited, exit_err, published = api.resume.exit()
assert(exited, exit_err)
fixture.equal(nil, published)
local read, _, saved = storage.read_workspace(empty)
assert(read)
assert(saved.created_at and saved.last_used_at)
saved.created_at, saved.last_used_at = nil, nil
fixture.equal(external, saved)

assert(api.workspace.switch(source))
local a = api.state.current().id
assert(storage.write_workspace(source, { version = 1, anchor = source, active_ids = { a } }))
local _, _, _, identity = storage.read_workspace(source)
assert(api.session.create(member))
local b = api.state.current().id
local selected, select_err, live = api.workspace.switch_saved(source, identity)
assert(selected, select_err)
fixture.equal({ a, b }, live.active_ids)
fixture.equal(b, live.current_id)
fixture.equal(b, api.state.current().id)

assert(storage.write_workspace(destination, { version = 1, anchor = destination, active_ids = {} }))
local original = storage.replace_snapshot
local writes, events = 0, 0
storage.replace_snapshot = function(...)
    writes = writes + 1
    if writes > 1 then
        return false, "duplicate snapshot save"
    end
    return original(...)
end
vim.api.nvim_create_autocmd("User", {
    pattern = "SessSaved",
    callback = function()
        events = events + 1
    end,
})
local switched, switch_err = api.workspace.switch(destination)
storage.replace_snapshot = original
assert(switched, switch_err)
fixture.equal(1, writes)
fixture.equal(1, events)
read, _, saved = storage.read_workspace(source)
assert(read)
fixture.equal({ a, b }, saved.active_ids)
fixture.equal(b, saved.current_id)
fixture.equal({}, api.state.active())
fixture.equal(nil, api.state.current())

-- Save only after the destination's hook so the parked view reflects its edits.
assert(api.workspace.switch(source))
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "first", "second" })
vim.api.nvim_win_set_cursor(0, { 1, 0 })
move_cursor_on_create = true
assert(api.workspace.switch(fixture.directory("new")))
move_cursor_on_create = false
assert(api.session.load(member))
fixture.equal({ 2, 0 }, vim.api.nvim_win_get_cursor(0))
