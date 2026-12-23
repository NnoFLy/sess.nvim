fixture.setup()
local storage = require("sess.storage")
local uv = vim.uv
local anchor = fixture.directory("workspace")
local other = fixture.directory("other-workspace")
local record = {
    version = 1,
    anchor = anchor,
    active_ids = {},
    pinned = false,
    created_at = 1,
    last_used_at = 2,
}
local path = fixture.workspace_path(anchor)
local lock_path = path .. ".lock"

local function assert_skipped()
    local ok, err, diagnostic, committed = storage.write_workspace(anchor, record, true)
    assert(ok and not err and committed == false, tostring(err))
    fixture.equal("saved workspace was removed; publication skipped", diagnostic)
    assert(not uv.fs_lstat(path))
end

assert_skipped()
assert(not uv.fs_lstat(vim.fs.dirname(path)))

local ok, err, diagnostic, committed = storage.write_workspace(anchor, record)
assert(ok and not err and not diagnostic and committed == true, tostring(err))
local read, read_err, before, identity = storage.read_workspace(anchor)
assert(read, read_err)
local rename = uv.fs_rename
local raced = false
uv.fs_rename = function(from, to)
    if vim.fs.basename(to) == vim.fs.basename(path) then
        -- Pause after the first writer inspected the record and checked its identity,
        -- but before its rename. A separate process uses the same store's path fallback.
        fixture.startup(([[
check(function()
    local storage = require("sess.storage")
    local uv = vim.uv
    local uname = uv.os_uname
    uv.os_uname = function()
        return { sysname = "workspace-test-fallback" }
    end
    assert(storage.init(%s))
    uv.os_uname = uname
    local anchor, other = %s, %s
    local ok, err, record, identity = storage.read_workspace(anchor)
    assert(ok, err)
    assert(record.pinned == false)
    local mkstemp, unlink = uv.fs_mkstemp, uv.fs_unlink
    uv.fs_mkstemp = function() error("contending writer opened a temporary file") end
    uv.fs_unlink = function() error("contending writer attempted to unlink a record") end
    for _, action in ipairs({
        function() return storage.write_workspace(anchor, record) end,
        function() return storage.write_workspace(anchor, record, true) end,
        function() return storage.toggle_workspace_pin(anchor, identity) end,
        function() return storage.touch_workspace(anchor, identity) end,
        function() return storage.delete_workspace(anchor, identity) end,
    }) do
        local changed, change_err, diagnostic = action()
        assert(not changed and not diagnostic, tostring(change_err))
        assert(change_err:find("workspace mutation is already in progress", 1, true), change_err)
    end
    uv.fs_mkstemp, uv.fs_unlink = mkstemp, unlink
    local read, read_err, unchanged, same_identity = storage.read_workspace(anchor)
    assert(read, read_err)
    assert(vim.deep_equal(record, unchanged) and vim.deep_equal(identity, same_identity))
    assert(storage.write_workspace(other, { version = 1, anchor = other, active_ids = {} }))
end)
]]):format(vim.inspect(storage.root()), vim.inspect(anchor), vim.inspect(other)))
        raced = true
    end
    return rename(from, to)
end
ok, err = storage.toggle_workspace_pin(anchor, identity)
uv.fs_rename = rename
assert(ok and raced, tostring(err))
assert(not uv.fs_lstat(lock_path))
assert(select(3, storage.read_workspace(other)))
for _, action in ipairs({ storage.touch_workspace, storage.delete_workspace }) do
    ok, err = action(anchor, identity)
    assert(not ok and err:find("saved workspace changed", 1, true), tostring(err))
    assert(not uv.fs_lstat(lock_path))
end
ok, err, diagnostic, committed = storage.write_workspace(anchor, before, true)
assert(ok and not err and not diagnostic and committed == true, tostring(err))
assert(select(3, storage.read_workspace(anchor)).pinned)
assert(storage.delete_workspace(anchor))
assert_skipped()
assert(not uv.fs_lstat(lock_path))

-- A leftover lock is not reclaimed, even when the record is missing and the lock is old.
assert(uv.fs_mkdir(lock_path, 448))
assert(uv.fs_utime(lock_path, 1, 1))
ok, err, diagnostic, committed = storage.write_workspace(anchor, record, true)
assert(not ok and not diagnostic and committed == nil)
assert(err:find("workspace mutation is already in progress", 1, true), err)
assert(uv.fs_lstat(lock_path).type == "directory" and not uv.fs_lstat(path))
assert(uv.fs_rmdir(lock_path))

-- Cleanup after commit is a diagnostic, not a failed write.
local rmdir = uv.fs_rmdir
local function fail_lock_release(location)
    if vim.fs.basename(location) == vim.fs.basename(lock_path) then
        return nil, "injected lock release failure"
    end
    return rmdir(location)
end
uv.fs_rmdir = fail_lock_release
ok, err, diagnostic, committed = storage.write_workspace(anchor, record)
uv.fs_rmdir = rmdir
assert(ok and not err and committed == true, tostring(err))
assert(diagnostic:find("injected lock release failure", 1, true), diagnostic)
fixture.equal(record, select(3, storage.read_workspace(anchor)))
assert(uv.fs_rmdir(lock_path))

-- If the mutation itself failed, both errors are returned in the error slot.
uv.fs_rmdir = fail_lock_release
uv.fs_rename = function()
    return nil, "injected record rename failure"
end
ok, err, diagnostic = storage.toggle_workspace_pin(anchor)
uv.fs_rename, uv.fs_rmdir = rename, rmdir
assert(not ok and not diagnostic)
assert(err:find("injected record rename failure", 1, true), err)
assert(err:find("injected lock release failure", 1, true), err)
fixture.equal(record, select(3, storage.read_workspace(anchor)))
assert(uv.fs_rmdir(lock_path))
