fixture.setup()

local api = require("sess.api")
local state = require("sess.state")
local storage = require("sess.storage")

local ids = { "older", "recent", "current" }
for _, id in ipairs(ids) do
    assert(api.session.create(fixture.directory(id), { id = id }))
end
for rank, id in ipairs(ids) do
    local metadata = assert(storage.read_metadata(id))
    metadata.last_used_at = rank
    assert(storage.write_metadata(id, metadata))
end

local recent_path = assert(storage.get_session_path("recent"))
local malformed = { "invalid snapshot" }
fixture.equal(0, vim.fn.writefile(malformed, recent_path))
local record, malformed_reason = storage.read_session("recent")
assert(not record and malformed_reason)
local recent_diagnostic = "cannot load recent: " .. malformed_reason

local found, get_err, recent = api.session.get("recent")
assert(found, get_err)
state.set_prev_session(recent)
local ok, err = api.session.last()
fixture.equal(false, ok)
fixture.equal(malformed_reason, err)
fixture.equal("current", api.state.current().id)

state.set_prev_session(nil)
ok, err = api.session.last({
    hooks = {
        before_transition = function()
            error("abort fallback load")
        end,
    },
})
assert(not ok and err:find("abort fallback load", 1, true), err)
assert(err:find(recent_diagnostic, 1, true), err)

local loaded, diagnostics
ok, err, loaded, diagnostics = api.session.last()
assert(ok, err)
fixture.equal("older", loaded.id)
assert(vim.tbl_contains(diagnostics, recent_diagnostic), vim.inspect(diagnostics))

assert(api.session.load("current"))
state.set_prev_session(nil)
local older_path = assert(storage.get_session_path("older"))
fixture.equal(0, vim.fn.delete(older_path))
local missing, missing_reason = storage.read_session("older")
assert(not missing and missing_reason)
ok, err = api.session.last()
assert(not ok and err:find("no previous session", 1, true), err)
assert(err:find(recent_diagnostic, 1, true), err)
assert(err:find("cannot load older: " .. missing_reason, 1, true), err)
fixture.equal("current", api.state.current().id)
fixture.equal(malformed, vim.fn.readfile(recent_path))
