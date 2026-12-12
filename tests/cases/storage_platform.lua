-- Exercise the compatibility path used when the host has no known
-- no-follow directory-descriptor flags. This test only mocks capability
-- discovery; all filesystem operations remain real.
local original_uname = vim.uv.os_uname
vim.uv.os_uname = function()
    return { sysname = "Windows_NT" }
end

fixture.setup()
vim.uv.os_uname = original_uname
assert(require("sess.api.opts").is_setup(), "storage fallback setup failed")

local storage = require("sess.storage")
local api = require("sess.api")

-- The pathname fallback validates configured-root ancestors, not only the
-- final store directory. A symlinked ancestor must fail closed.
local outside_parent = fixture.directory("outside-parent")
local linked_parent = fixture.root .. "/linked-parent"
assert(vim.uv.fs_symlink(outside_parent, linked_parent))
local rejected, rejected_err = storage.init(linked_parent .. "/store")
assert(not rejected and tostring(rejected_err):match("untrusted"), tostring(rejected_err))
vim.uv.os_uname = function()
    return { sysname = "Windows_NT" }
end
assert(storage.init(fixture.root .. "/store"))
vim.uv.os_uname = original_uname

local ok, err, item = api.session.create(fixture.directory("project"))
assert(ok, tostring(err))

local mkstemp = vim.uv.fs_mkstemp
local temporary_pattern
vim.uv.fs_mkstemp = function(pattern)
    temporary_pattern = pattern
    return mkstemp(pattern)
end

local updated = vim.deepcopy(item.metadata)
updated.name = "fallback-write"
ok, err = storage.write_metadata(item.id, updated)
vim.uv.fs_mkstemp = mkstemp
assert(ok, tostring(err))
assert(
    temporary_pattern and not temporary_pattern:match("/fd/%d+/"),
    "unexpected descriptor temporary path"
)
fixture.equal(updated, storage.read_metadata(item.id))

ok, err = storage.write_session(item.id, "let SessionLoad = 1\nunlet SessionLoad\n")
assert(ok, tostring(err))
local snapshot, snapshot_err = storage.read_session(item.id)
assert(snapshot, tostring(snapshot_err))
assert(snapshot:match("SessionLoad"), "snapshot contents missing")

-- Every fallback persistence path must reject an untrusted or inaccessible
-- ancestor before reading, publishing, or invoking a snapshot generator.
local lstat = vim.uv.fs_lstat
for _, failure in ipairs({ "symlink", "EACCES" }) do
    vim.uv.fs_lstat = function(path)
        if path == fixture.root then
            if failure == "symlink" then
                return { type = "link" }
            end
            return nil, "EACCES: injected ancestor access failure", "EACCES"
        end
        return lstat(path)
    end

    local metadata, read_err = storage.read_metadata(item.id)
    fixture.equal(nil, metadata)
    ok, err = storage.write_metadata(item.id, updated)
    assert(not ok, "published metadata through an untrusted ancestor")
    local generated = false
    local replaced, replace_err = storage.replace_snapshot(item.id, function()
        generated = true
    end)
    assert(not replaced and not generated, "generated snapshot through an untrusted ancestor")
    for _, diagnostic in ipairs({ tostring(read_err), tostring(err), tostring(replace_err) }) do
        assert(diagnostic:match(failure == "symlink" and "untrusted" or "EACCES"), diagnostic)
    end
    vim.uv.fs_lstat = lstat
end
fixture.equal(updated, storage.read_metadata(item.id))
fixture.equal(snapshot, storage.read_session(item.id))
