fixture.setup()

local api = require("sess.api")
local storage = require("sess.storage")
local token_for = storage.session_recovery_token
local uv = vim.uv

local invalid, invalid_err = token_for("../outside", true)
assert(invalid == nil and invalid_err, invalid_err)
local absent, absent_err = token_for("absent")
assert(absent == nil and absent_err, absent_err)

local ok, err, item = api.session.create(fixture.directory("project"))
assert(ok, err)
local id = item.id
local token_path = storage.root() .. "/sessions/" .. id .. "/recovery-token"
local missing, missing_err = token_for(id)
assert(missing == nil and missing_err == nil, missing_err)
assert(not uv.fs_lstat(token_path), "reading a missing token created a file")

local random = uv.random
uv.random = function()
    return nil, "injected random failure"
end
local not_created, random_err = token_for(id, true)
uv.random = random
assert(not_created == nil and random_err, random_err)
assert(not uv.fs_lstat(token_path), "a failed random draw created a file")
if random_err:find("require a local descriptor-backed store", 1, true) then
    -- Some hosts expose only the read-only compatibility path for tokens.
    return
end
assert(random_err:match("injected random failure"), random_err)

local fsync = uv.fs_fsync
uv.fs_fsync = function(fd)
    if uv.fs_fstat(fd).type == "directory" then
        return nil, "injected directory sync failure"
    end
    return fsync(fd)
end
local not_synced, sync_err = token_for(id, true)
assert(not_synced == nil and sync_err:match("injected directory sync failure"), sync_err)
local published = assert(token_for(id))
local still_not_synced, retry_err = token_for(id, true)
uv.fs_fsync = fsync
assert(still_not_synced == nil and retry_err:match("injected directory sync failure"), retry_err)
local token = assert(storage.with_create_lock(function()
    return token_for(id, true)
end))
fixture.equal(published, token)
assert(#token == 32 and token:match("^[0-9a-f]+$"), "invalid token shape")
fixture.equal(384, assert(uv.fs_lstat(token_path)).mode % 512) -- 0600

local metadata = assert(storage.read_metadata(id))
metadata.name = "renamed project"
assert(storage.write_metadata(id, metadata))
assert(storage.init(storage.root()))
fixture.equal(token, assert(token_for(id)))

assert(storage.with_create_lock(function()
    return storage.delete(id)
end))
local deleted, deleted_err = token_for(id)
assert(deleted == nil and deleted_err, deleted_err)
local entries = assert(storage.list_trash())
fixture.equal(1, #entries)
assert(storage.with_create_lock(function()
    return storage.restore(entries[1].key)
end))
fixture.equal(token, assert(token_for(id)))

assert(storage.with_create_lock(function()
    assert(storage.delete(id, true))
    return storage.create_with_metadata(id, metadata)
end))
local recreated, recreated_err = token_for(id)
assert(recreated == nil and recreated_err == nil, recreated_err)
local replacement = assert(token_for(id, true))
assert(replacement ~= token, "a recreated session reused its predecessor's token")

assert(uv.fs_chmod(token_path, 420)) -- 0644
local exposed, exposed_err = token_for(id, true)
assert(exposed == nil and exposed_err:match("non%-private"), exposed_err)
assert(uv.fs_chmod(token_path, 384))
fixture.equal(replacement, assert(token_for(id)))

fixture.equal(0, vim.fn.writefile({ "not-a-token" }, token_path, "b"))
local corrupt, corrupt_err = token_for(id, true)
assert(corrupt == nil and corrupt_err:match("invalid"), corrupt_err)
fixture.equal({ "not-a-token" }, vim.fn.readfile(token_path, "b"))

assert(uv.fs_unlink(token_path))
local external = fixture.root .. "/external-token"
fixture.equal(0, vim.fn.writefile({ token }, external, "b"))
assert(uv.fs_chmod(external, 384))
assert(uv.fs_symlink(external, token_path))
local linked, linked_err = token_for(id, true)
assert(linked == nil and linked_err, linked_err)
fixture.equal("link", assert(uv.fs_lstat(token_path)).type)
fixture.equal({ token }, vim.fn.readfile(external, "b"))
