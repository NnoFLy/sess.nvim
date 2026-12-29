fixture.setup()

local api = require("sess.api")
local storage = require("sess.storage")
local sessions = fixture.root .. "/store/sessions/"

local cwd = fixture.directory("current")
local ok, err, current = api.session.create(cwd)
assert(ok, err)
local file = cwd .. "/open.txt"
assert(vim.fn.writefile({ "one", "two" }, file) == 0)
vim.cmd.edit(vim.fn.fnameescape(file))
vim.api.nvim_win_set_cursor(0, { 2, 1 })

-- Another writer adds legacy data before the initial snapshot. A failed
-- create must preserve it without publishing this session's metadata.
local target = "failed_snapshot"
local dir = sessions .. target
local legacy = { "let g:sess_legacy_executed = 1" }
local replace_snapshot = storage.replace_snapshot
storage.replace_snapshot = function(id, ...)
    if id == target then
        assert(not vim.uv.fs_lstat(dir .. "/metadata.json"))
        assert(vim.fn.writefile(legacy, dir .. "/session.vim") == 0)
    end
    return replace_snapshot(id, ...)
end
ok, err = api.session.create(fixture.directory("target"), { id = target })
storage.replace_snapshot = replace_snapshot
assert(not ok and err:match("unsupported legacy session snapshot"), tostring(err))
assert(err:match("failed to clean up created session"), err)
fixture.equal(legacy, vim.fn.readfile(dir .. "/session.vim"))
assert(not vim.uv.fs_lstat(dir .. "/metadata.json"))
assert(not vim.uv.fs_lstat(dir .. "/session.json"))
assert(not vim.g.sess_legacy_executed)
fixture.equal(current.id, api.state.current().id)
fixture.equal(cwd, vim.fn.getcwd())
fixture.equal(file, vim.api.nvim_buf_get_name(0))
fixture.equal({ 2, 1 }, vim.api.nvim_win_get_cursor(0))

-- A valid snapshot that appears during creation also belongs to the other
-- writer. An initial write must never treat it as an ordinary save target.
local existing = "existing_snapshot"
local owned = assert(storage.read_session(current.id))
local existing_path = sessions .. existing .. "/session.json"
storage.replace_snapshot = function(id, ...)
    if id == existing then
        assert(vim.fn.writefile({ vim.json.encode(owned) }, existing_path) == 0)
    end
    return replace_snapshot(id, ...)
end
ok, err = api.session.create(fixture.directory("existing"), { id = existing })
storage.replace_snapshot = replace_snapshot
assert(not ok and err:match("snapshot already exists"), tostring(err))
fixture.equal(owned, assert(storage.read_session(existing)))
assert(not vim.uv.fs_lstat(sessions .. existing .. "/metadata.json"))
fixture.equal(current.id, api.state.current().id)

-- Do not overwrite or clean up metadata a different writer has installed
-- while the initial snapshot was being written.
local concurrent = "concurrent_metadata"
local metadata_path = sessions .. concurrent .. "/metadata.json"
local metadata_bytes = { vim.json.encode(current.metadata) }
storage.replace_snapshot = function(id, ...)
    local written, write_err = replace_snapshot(id, ...)
    if written and id == concurrent then
        assert(vim.fn.writefile(metadata_bytes, metadata_path) == 0)
    end
    return written, write_err
end
ok, err = api.session.create(fixture.directory("concurrent"), { id = concurrent })
storage.replace_snapshot = replace_snapshot
assert(not ok and err:match("metadata already exists"), tostring(err))
fixture.equal(metadata_bytes, vim.fn.readfile(metadata_path))
assert(storage.read_session(concurrent))
fixture.equal(current.id, api.state.current().id)

-- A metadata write that never publishes may only remove an empty directory.
local unpublished = "failed_metadata"
local payload = sessions .. unpublished .. "/unexpected/keep.txt"
local write_metadata = storage.write_metadata
storage.write_metadata = function(id)
    fixture.equal(unpublished, id)
    assert(vim.fn.mkdir(vim.fs.dirname(payload)) == 1)
    assert(vim.fn.writefile({ "keep" }, payload) == 0)
    return false, "injected metadata failure"
end
ok, err = storage.create_with_metadata(unpublished, {})
storage.write_metadata = write_metadata
assert(not ok and err:match("injected metadata failure"), tostring(err))
assert(err:match("failed to clean up created session"), err)
fixture.equal({ "keep" }, vim.fn.readfile(payload))
assert(not vim.uv.fs_lstat(sessions .. unpublished .. "/metadata.json"))
