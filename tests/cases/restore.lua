fixture.setup()

local api = require("sess.api")
local storage = require("sess.storage")

local project = fixture.directory("project")
local ok, err, item = api.session.create(project, { name = "recoverable" })
assert(ok, err)

local deleted, delete_err = api.session.delete(item)
assert(deleted, delete_err)
assert(api.state.current() == nil)

local listed, list_err, entries = api.session.list_deleted()
assert(listed, list_err)
fixture.equal(1, #entries)
local key = entries[1].key

local restored, restore_err, restored_item = api.session.restore(key)
assert(restored, restore_err)
fixture.equal(item.id, restored_item.id)
fixture.equal(item.metadata, restored_item.metadata)
assert(api.state.current() == nil)
assert(api.state.prev() == nil)
fixture.equal(0, #api.state.active())

listed, list_err, entries = api.session.list_deleted()
assert(listed, list_err)
fixture.equal(0, #entries)
local found, get_err, live = api.session.get_by_id(item.id)
assert(found, get_err)
fixture.equal(item.id, live.id)

-- Trash scans must not turn an unreadable store into a successful empty list.
local readdir = vim.fn.readdir
vim.fn.readdir = function(path)
    if path == storage.root() .. "/trash" then
        error("injected trash read failure")
    end
    return readdir(path)
end

local scanned, scan_err = api.session.list_deleted()
vim.fn.readdir = readdir
assert(not scanned)
assert(scan_err:match("injected trash read failure"), scan_err)

-- Restore rejects metadata that live-session validation would reject, rather
-- than moving an unusable record back into sessions/.
local deleted_again, delete_again_err = api.session.delete(item)
assert(deleted_again, delete_again_err)
listed, list_err, entries = api.session.list_deleted()
assert(listed, list_err)
local metadata_path = storage.root() .. "/trash/" .. entries[1].key .. "/metadata.json"
local metadata = vim.json.decode(table.concat(vim.fn.readfile(metadata_path), "\n"))
metadata.created_at = -1
vim.fn.writefile({ vim.json.encode(metadata) }, metadata_path)

local bad_key = entries[1].key
local diagnostics
listed, list_err, entries, diagnostics = api.session.list_deleted()
assert(listed, list_err)
fixture.equal(0, #entries)
assert(#diagnostics > 0)
local restored_bad, bad_err = api.session.restore(bad_key)
assert(not restored_bad)
assert(bad_err:match("invalid session metadata"), bad_err)

-- A deleted record must pass the same snapshot inspection as a live record.
local created, create_err, snapshot_item = api.session.create(fixture.directory("snapshot"))
assert(created, create_err)
assert(api.session.delete(snapshot_item))
listed, list_err, entries = api.session.list_deleted()
assert(listed, list_err)
fixture.equal(1, #entries)
local snapshot_entry = entries[1]
local trash_dir = storage.root() .. "/trash/" .. snapshot_entry.key
local json_path = trash_dir .. "/session.json"
local legacy_path = trash_dir .. "/session.vim"
local original = vim.fn.readfile(json_path)
local script = "let g:sess_trash_legacy_executed = 1"

local function rejects_snapshot(diagnostic)
    local ok, err, records, issues = api.session.list_deleted()
    assert(ok, err)
    fixture.equal(0, #records)
    assert(
        vim.iter(issues):any(function(issue)
            return issue:find(snapshot_entry.key, 1, true) and issue:find(diagnostic, 1, true)
        end),
        vim.inspect(issues)
    )
    ok, err = api.session.restore(snapshot_entry.key)
    assert(not ok and err:find(diagnostic, 1, true), err)
    ok, err = storage.restore(snapshot_entry.key)
    assert(not ok and err:find(diagnostic, 1, true), err)
    assert(not api.session.snapshot_available(snapshot_entry))
    assert(vim.uv.fs_lstat(trash_dir) and not storage.exists(snapshot_item.id))
end

assert(vim.uv.fs_unlink(json_path))
rejects_snapshot("missing session snapshot")
assert(vim.fn.writefile({ script }, legacy_path) == 0)
rejects_snapshot("unsupported legacy session snapshot")
assert(vim.fn.writefile(original, json_path) == 0)
rejects_snapshot("both session.json and session.vim exist")
assert(vim.fn.writefile({ '{"version":1,' }, json_path) == 0)
rejects_snapshot("both session.json and session.vim exist")
fixture.equal({ script }, vim.fn.readfile(legacy_path))
assert(vim.g.sess_trash_legacy_executed == nil)
assert(vim.uv.fs_unlink(legacy_path))
rejects_snapshot("invalid session snapshot")
assert(vim.fn.writefile({ '{"version":2}' }, json_path) == 0)
rejects_snapshot("unsupported session snapshot version")

-- An in-place, valid rewrite does not change the trash directory identity,
-- but it makes an exact selection stale.
assert(vim.fn.writefile(original, json_path) == 0)
listed, list_err, entries = api.session.list_deleted()
assert(listed, list_err)
snapshot_entry = entries[1]
vim.list_extend(original, { " " })
assert(vim.fn.writefile(original, json_path) == 0)
assert(not api.session.snapshot_available(snapshot_entry))
assert(not api.session.restore_snapshot(snapshot_entry))
assert(vim.uv.fs_lstat(trash_dir) and not storage.exists(snapshot_item.id))
assert(api.session.restore(snapshot_entry.key))
assert(storage.validate_snapshot(snapshot_item.id))
