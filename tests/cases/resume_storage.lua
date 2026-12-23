local anchor = fixture.root
local storage = require("sess.storage")
assert(storage.init(fixture.root .. "/store"))

-- Resume history is independent of session snapshots and preserves recorded order.
local ok, err, record = storage.read_workspace(anchor)
assert(ok, err)
fixture.equal(nil, record)
local previous = {
    version = 1,
    anchor = anchor,
    active_ids = { "beta", "alpha" },
    current_id = "alpha",
    previous_id = "inactive",
    created_at = 10,
    last_used_at = 20,
}
assert(storage.write_workspace(anchor, previous))
ok, err, record = storage.read_workspace(anchor)
assert(ok, err)
fixture.equal(previous, record)
record.active_ids[1] = "not_persisted"
local _, _, reread = storage.read_workspace(anchor)
fixture.equal(previous, reread)

assert(storage.write_workspace(anchor, { version = 1, anchor = anchor, active_ids = {} }))
ok, err, record = storage.read_workspace(anchor)
assert(ok, err)
fixture.equal(
    { version = 1, anchor = anchor, active_ids = {}, created_at = 10, last_used_at = 20 },
    record
)
assert(table.concat(vim.fn.readfile(fixture.workspace_path())):find('"active_ids":[]', 1, true))

-- Untrusted documents are rejected without deleting or repairing the bytes.
local resume_path = fixture.workspace_path()
local malformed = {
    '{"version":1,"active_ids":[]}',
    '{"version":1,"anchor":"/wrong","active_ids":[]}',
    "not JSON",
    "[]",
    '{"version":2,"active_ids":[]}',
    '{"version":1,"active_ids":{}}',
    '{"version":1,"active_ids":["alpha","alpha"]}',
    '{"version":1,"active_ids":["../outside"]}',
    '{"version":1,"active_ids":[17]}',
    '{"version":1,"active_ids":[],"current_id":"alpha"}',
    '{"version":1,"active_ids":["alpha"],"current_id":null}',
    '{"version":1,"active_ids":[],"previous_id":"../outside"}',
    '{"version":1,"active_ids":[],"previous_id":null}',
    '{"version":1,"active_ids":["alpha"],"current_id":"alpha","previous_id":"alpha"}',
    '{"version":1,"active_ids":[],"snapshot":"/outside/session.vim"}',
    '{"version":1,"active_ids":[],"pinned":"true"}',
    '{"version":1,"active_ids":[],"created_at":-1}',
    '{"version":1,"active_ids":[],"last_used_at":1.5}',
}
for i, document in ipairs(malformed) do
    if i > 2 then
        document =
            document:gsub('^({"version":%d+,)', '%1"anchor":' .. vim.json.encode(anchor) .. ",")
    end
    vim.fn.writefile({ document }, resume_path)
    ok, err, record = storage.read_workspace(anchor)
    assert(not ok and type(err) == "string", document)
    fixture.equal(nil, record)
    ok, err = storage.write_workspace(anchor, previous)
    assert(not ok and type(err) == "string", document)
    fixture.equal({ document }, vim.fn.readfile(resume_path))
end
assert(vim.uv.fs_unlink(resume_path))
assert(storage.write_workspace(anchor, previous))
local original = vim.fn.readfile(resume_path)
local invalid_inputs = {
    { version = 1, anchor = anchor, active_ids = { "alpha", "alpha" } },
    { version = 1, anchor = anchor, active_ids = { [1] = "alpha", [3] = "beta" } },
    { version = 1, anchor = anchor, active_ids = { "alpha", extra = "beta" } },
    { version = 1, anchor = anchor, active_ids = { "alpha" }, current_id = "beta" },
    { version = 1, anchor = anchor, active_ids = {}, extra = true },
    { version = 1, anchor = anchor, active_ids = {}, current_id = false },
    { version = 1, anchor = anchor, active_ids = { "bad/id" } },
    { version = 1, anchor = anchor, active_ids = vim.empty_dict() },
}
for _, invalid in ipairs(invalid_inputs) do
    ok, err = storage.write_workspace(anchor, invalid)
    assert(not ok and type(err) == "string", vim.inspect(invalid))
    fixture.equal(original, vim.fn.readfile(resume_path))
end
local large_id = string.rep("a", 1024 * 1024)
local oversized = { version = 1, anchor = anchor, active_ids = { large_id } }
ok, err = storage.write_workspace(anchor, oversized)
assert(not ok and err:find("storage limit", 1, true), tostring(err))
fixture.equal(original, vim.fn.readfile(resume_path))
local large_document = vim.json.encode(oversized)
assert(vim.fn.writefile({ large_document }, resume_path) == 0)
ok, err = storage.read_workspace(anchor)
assert(not ok and err:find("too large", 1, true), tostring(err))
ok, err = storage.write_workspace(anchor, previous)
assert(not ok and err:find("too large", 1, true), tostring(err))
fixture.equal({ large_document }, vim.fn.readfile(resume_path))
assert(vim.uv.fs_unlink(resume_path))

-- A current session may be absent while other sessions remain active.
assert(storage.write_workspace(anchor, {
    version = 1,
    anchor = anchor,
    active_ids = { "alpha" },
    created_at = 10,
    last_used_at = 20,
}))

-- Filesystem fault injection proves failed publication retains the old bytes.
assert(storage.write_workspace(anchor, previous))
local original = vim.fn.readfile(resume_path)
local replacement = {
    version = 1,
    anchor = anchor,
    active_ids = { "new_selection" },
    current_id = "new_selection",
    created_at = 10,
    last_used_at = 20,
}
for _, operation in ipairs({ "fs_mkstemp", "fs_fsync", "fs_rename" }) do
    local original_operation = vim.uv[operation]
    vim.uv[operation] = function()
        return nil, "injected " .. operation .. " failure"
    end
    ok, err = storage.write_workspace(anchor, replacement)
    vim.uv[operation] = original_operation
    assert(not ok and err:match("injected " .. operation .. " failure"), tostring(err))
    fixture.equal(original, vim.fn.readfile(resume_path))
end
local write = vim.uv.fs_write
local partial_written = false
vim.uv.fs_write = function(fd, content, offset)
    if not partial_written then
        partial_written = true
        return write(fd, content:sub(1, 7), offset)
    end
    return nil, "injected partial write failure"
end
ok, err = storage.write_workspace(anchor, replacement)
vim.uv.fs_write = write
assert(not ok and err:match("injected partial write failure"), tostring(err))
fixture.equal(original, vim.fn.readfile(resume_path))

local mkstemp, close = vim.uv.fs_mkstemp, vim.uv.fs_close
local temporary_fd
vim.uv.fs_mkstemp = function(pattern)
    local fd, path = mkstemp(pattern)
    temporary_fd = fd
    return fd, path
end
vim.uv.fs_close = function(fd)
    if fd == temporary_fd then
        return nil, "injected temporary close failure"
    end
    return close(fd)
end
ok, err = storage.write_workspace(anchor, replacement)
vim.uv.fs_mkstemp, vim.uv.fs_close = mkstemp, close
assert(not ok and err:match("injected temporary close failure"), tostring(err))
fixture.equal(original, vim.fn.readfile(resume_path))
-- Retry the retained failed-close handle through normal reinitialization.
assert(storage.init(fixture.root .. "/store"))
for _, name in ipairs(vim.fn.readdir(vim.fs.dirname(resume_path))) do
    assert(not name:match("%.tmp%-"), "leaked temporary workspace record: " .. name)
end

local read = vim.uv.fs_read
vim.uv.fs_read = function()
    return nil, "injected workspace read failure"
end
ok, err, record = storage.read_workspace(anchor)
local write_ok, write_err = storage.write_workspace(anchor, replacement)
vim.uv.fs_read = read
assert(not ok and err:match("injected workspace read failure"), tostring(err))
fixture.equal(nil, record)
assert(not write_ok and write_err:match("injected workspace read failure"), tostring(write_err))
fixture.equal(original, vim.fn.readfile(resume_path))

-- Whole-document replacement does not merge another instance's selection.
assert(storage.write_workspace(anchor, replacement))
ok, err, record = storage.read_workspace(anchor)
assert(ok, err)
fixture.equal(replacement, record)

-- Both dangling and live symlink leaves are refused, never followed or repaired.
assert(vim.uv.fs_unlink(resume_path))
local outside = fixture.root .. "/outside.json"
for _, present in ipairs({ false, true }) do
    if present then
        vim.fn.writefile({ "outside content" }, outside)
    end
    assert(vim.uv.fs_symlink(outside, resume_path))
    ok, err, record = storage.read_workspace(anchor)
    assert(not ok and err:match("workspace record"), tostring(err))
    fixture.equal(nil, record)
    ok, err = storage.write_workspace(anchor, previous)
    assert(not ok and err:match("workspace record"), tostring(err))
    fixture.equal("link", vim.uv.fs_lstat(resume_path).type)
    if present then
        fixture.equal({ "outside content" }, vim.fn.readfile(outside))
    end
    assert(vim.uv.fs_unlink(resume_path))
end

-- Unsafe intermediate components and non-file leaves are not followed.
local workspaces = vim.fs.dirname(resume_path)
local outside_dir = fixture.directory("outside")
assert(vim.uv.fs_rmdir(workspaces))
assert(vim.uv.fs_symlink(outside_dir, workspaces))
assert(not storage.read_workspace(anchor))
assert(not storage.write_workspace(anchor, previous))
fixture.equal({}, vim.fn.readdir(outside_dir))
assert(vim.uv.fs_unlink(workspaces))
assert(vim.fn.mkdir(workspaces) == 1)
assert(vim.fn.mkdir(resume_path) == 1)
assert(not storage.read_workspace(anchor))
assert(not storage.write_workspace(anchor, previous))
assert(vim.uv.fs_rmdir(resume_path))
assert(not storage.read_workspace("relative"))
assert(not storage.write_workspace(anchor .. "/.", previous))
assert(not storage.read_workspace(anchor .. "\0/invalid"))

-- Swap the workspace directory immediately after the temporary file opens.
-- The source and destination of rename must still use the opened directory.
assert(storage.write_workspace(anchor, previous))
local swapped = workspaces .. "-original"
local descriptor_opened = false
vim.uv.fs_mkstemp = function(pattern)
    local fd, path = mkstemp(pattern)
    if not vim.startswith(pattern, workspaces) then
        descriptor_opened = true
        assert(vim.uv.fs_rename(workspaces, swapped))
        assert(vim.uv.fs_symlink(outside_dir, workspaces))
    end
    return fd, path
end
assert(storage.write_workspace(anchor, replacement))
vim.uv.fs_mkstemp = mkstemp
if descriptor_opened then
    fixture.equal({}, vim.fn.readdir(outside_dir))
    assert(vim.uv.fs_unlink(workspaces))
    assert(vim.uv.fs_rename(swapped, workspaces))
end
fixture.equal(replacement, select(3, storage.read_workspace(anchor)))

-- A directory-close error after rename reports a diagnostic, not a failed
-- publication. The committed record is still readable and cleanup is retried.
if descriptor_opened then
    local rename = vim.uv.fs_rename
    local committed = false
    vim.uv.fs_rename = function(from, to)
        local renamed, rename_err = rename(from, to)
        committed = renamed == true
        return renamed, rename_err
    end
    vim.uv.fs_close = function(fd)
        if committed then
            return nil, "injected directory cleanup failure"
        end
        return close(fd)
    end
    local published, publish_err, diagnostic = storage.write_workspace(anchor, previous)
    vim.uv.fs_rename, vim.uv.fs_close = rename, close
    assert(published, publish_err)
    assert(diagnostic and diagnostic:find("injected directory cleanup failure", 1, true))
    fixture.equal(previous, select(3, storage.read_workspace(anchor)))
    assert(storage.init(fixture.root .. "/store"))
end

-- Platforms without descriptor namespaces retain bounded path validation and
-- atomic replacement, matching the existing storage platform fallback.
local uname = vim.uv.os_uname
vim.uv.os_uname = function()
    return { sysname = "resume-test-fallback" }
end
ok, err = storage.init(fixture.root .. "/fallback-store")
vim.uv.os_uname = uname
assert(ok, err)
assert(storage.write_workspace(anchor, previous))
local rename = vim.uv.fs_rename
vim.uv.fs_rename = function()
    return nil, "injected fallback rename failure"
end
ok, err = storage.write_workspace(anchor, replacement)
vim.uv.fs_rename = rename
assert(not ok and err:match("injected fallback rename failure"), tostring(err))
ok, err, record = storage.read_workspace(anchor)
assert(ok, err)
fixture.equal(previous, record)
