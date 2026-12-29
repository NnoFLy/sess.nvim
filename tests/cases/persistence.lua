fixture.setup("store space | percent% # ' quote")

local storage = require("sess.storage")
local api = require("sess.api")
local state = require("sess.state")

local cwd = fixture.directory("project space | percent% # ' quote")
local previous = fixture.root .. "/external-session.vim"
vim.v.this_session = previous
local ok, err, item = api.session.create(cwd, { name = "special" })
assert(ok, err)

local path = assert(storage.get_session_path(item.id))
fixture.equal("session.json", vim.fs.basename(path))
fixture.equal(previous, vim.v.this_session)

assert(api.session.save()) -- Publish a live view before injecting failures.
local original_view = assert(state.get_view(item.id))
local original = assert(storage.read_session(item.id))
local original_bytes = assert(vim.fn.readfile(path, "b"))
local function assert_unchanged()
    fixture.equal(original_bytes, vim.fn.readfile(path, "b"))
    fixture.equal(original, storage.read_session(item.id))
    fixture.equal(original_view, state.get_view(item.id))
    fixture.equal(previous, vim.v.this_session)
    for _, name in ipairs(vim.fn.readdir(vim.fs.dirname(path))) do
        assert(not name:match("%.tmp%-"), "leaked temporary file: " .. name)
    end
end

vim.cmd.split()
local mkstemp, write, fsync = vim.uv.fs_mkstemp, vim.uv.fs_write, vim.uv.fs_fsync
for _, syscall in ipairs({ "write", "fsync" }) do
    local temporary_fd, injected
    vim.uv.fs_mkstemp = function(pattern)
        local fd, temporary, code = mkstemp(pattern)
        if pattern:match("/%.session%.json%.tmp%-") then
            temporary_fd = assert(fd, temporary)
        end
        return fd, temporary, code
    end
    vim.uv.fs_write = function(fd, data, offset)
        if syscall == "write" and fd == temporary_fd then
            assert(write(fd, data:sub(1, 1), offset))
            injected = true
            return nil, "injected snapshot write failure"
        end
        return write(fd, data, offset)
    end
    vim.uv.fs_fsync = function(fd)
        if syscall == "fsync" and fd == temporary_fd then
            injected = true
            return nil, "injected snapshot fsync failure"
        end
        return fsync(fd)
    end
    local saved, save_err = api.session.save()
    vim.uv.fs_mkstemp, vim.uv.fs_write, vim.uv.fs_fsync = mkstemp, write, fsync
    assert(
        injected and not saved and save_err:match("injected snapshot " .. syscall .. " failure"),
        tostring(save_err)
    )
    assert_unchanged()
end

local rename = vim.uv.fs_rename
vim.uv.fs_rename = function(from, to)
    -- Secure storage renames through an opened directory descriptor.
    if to:match("/session%.json$") then
        return nil, "injected rename failure"
    end
    return rename(from, to)
end

local saved, save_err = api.session.save()
vim.uv.fs_rename = rename
assert(not saved and save_err:match("injected rename failure"), tostring(save_err))
assert_unchanged()

assert(api.session.save())
assert(
    not vim.deep_equal(original, storage.read_session(item.id)),
    "successful save did not persist the split"
)
assert(
    not vim.deep_equal(original_view, assert(state.get_view(item.id))),
    "successful save did not update the live view"
)
fixture.equal(previous, vim.v.this_session)
assert(api.session.unload())
fixture.equal(previous, vim.v.this_session)
state.set_view(item.id, nil) -- exercise the persisted record, not the live view
vim.fn.chdir(fixture.root)
assert(api.session.load(item))
fixture.equal(cwd, vim.fn.getcwd())
fixture.equal(2, #vim.api.nvim_tabpage_list_wins(0))
fixture.equal(previous, vim.v.this_session)

-- Session directories remain private (0700), independent of umask.
fixture.equal(448, bit.band(vim.uv.fs_stat(vim.fs.dirname(path)).mode, 511))
