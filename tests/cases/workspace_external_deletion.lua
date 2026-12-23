assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = true,
    auto_save = false,
}))
local api = require("sess.api")
local state = require("sess.state")
local storage = require("sess.storage")
local source = fixture.directory("source")
local restored = fixture.directory("restored")
local destination = fixture.directory("destination")

assert(api.workspace.switch(source))
local session = api.state.current()
local ok, err, record = api.resume.exit()
assert(ok, err)
assert(record and record.anchor == source)

-- Mutate only storage, as another editor would, without unbinding this editor.
assert(storage.delete_workspace(source))
local diagnostics
ok, err, record, diagnostics = api.resume.exit()
assert(ok, err)
assert(not record and not vim.uv.fs_stat(fixture.workspace_path(source)))
assert(diagnostics[1]:find("publication skipped", 1, true))
assert(api.state.current().id == session.id)
assert(not state.get_writable_workspace_anchor())

assert(storage.write_workspace(restored, {
    version = 1,
    anchor = restored,
    active_ids = { session.id },
    current_id = session.id,
}))
assert(api.resume.switch(restored))
assert(storage.delete_workspace(restored))
ok, err, record, diagnostics = api.workspace.switch(destination)
assert(ok, err)
assert(diagnostics[1]:find("publication skipped", 1, true))
assert(state.get_workspace_anchor() == destination)
assert(not vim.uv.fs_stat(fixture.workspace_path(restored)))
assert(api.session.get(session.id))
