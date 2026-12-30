fixture.setup()
local api = require("sess.api")
local storage = require("sess.storage")
local editor = require("sess.editor")

for _, id in ipairs({ "alpha", "bravo" }) do
    assert(api.session.create(fixture.directory(id), { id = id, name = id }))
end

local read_session = storage.read_session
local checks = {}
storage.read_session = function(id, ...)
    checks[#checks + 1] = id
    return read_session(id, ...)
end
assert(require("sess").next_session())
fixture.equal({ "alpha", "alpha" }, checks)

local path = assert(storage.get_session_path("bravo"))
local snapshot = assert(read_session("bravo"))
local view = editor.capture()
local restore = editor.restore
local restores = 0
editor.restore = function(...)
    restores = restores + 1
    return restore(...)
end
local function assert_unchanged()
    fixture.equal("alpha", api.state.current().id)
    fixture.equal(0, restores)
    fixture.equal(view, editor.capture())
end
local function remove_snapshot()
    fixture.equal(0, vim.fn.delete(path))
end
local saves = 0
vim.api.nvim_create_autocmd("User", {
    pattern = "SessSaved",
    callback = function()
        saves = saves + 1
    end,
})

checks = {}
local ok, err = api.session.load("bravo", {
    hooks = {
        before_transition = function()
            local invalid = vim.deepcopy(snapshot)
            invalid.tabs[1].windows[1].buffer = #invalid.buffers + 1
            fixture.equal(0, vim.fn.writefile({ vim.json.encode(invalid) }, path))
        end,
    },
})
assert(not ok and err:find("invalid session snapshot", 1, true), err)
fixture.equal(0, saves)
fixture.equal({ "bravo", "bravo" }, checks)
assert_unchanged()
remove_snapshot()
assert(storage.replace_snapshot("bravo", snapshot))

vim.api.nvim_create_autocmd("User", {
    pattern = "SessSaved",
    once = true,
    callback = remove_snapshot,
})
checks = {}
ok, err = api.session.load("bravo")
assert(not ok and err:find("missing session snapshot", 1, true), err)
fixture.equal(1, saves)
fixture.equal({ "bravo", "bravo" }, checks)
assert_unchanged()

require("sess.state").set_view("bravo", nil)
local function rejects_cold(record, message)
    fixture.equal(0, vim.fn.writefile({ vim.json.encode(record) }, path))
    local loaded, load_err = api.session.load("bravo")
    assert(not loaded and load_err:find(message, 1, true), load_err)
    fixture.equal(1, saves)
    assert_unchanged()
end

local unavailable = vim.deepcopy(snapshot)
unavailable.tabs[1].windows[1].cwd = fixture.root .. "/missing local cwd"
rejects_cold(unavailable, "session snapshot directory does not exist")

local ambiguous = vim.deepcopy(snapshot)
local filename, alias = fixture.root .. "/file", fixture.root .. "/alias"
fixture.equal(0, vim.fn.writefile({ "original" }, filename))
assert(vim.uv.fs_link(filename, alias))
ambiguous.buffers = {
    { kind = "file", path = filename, listed = true },
    { kind = "file", path = alias, listed = true },
}
rejects_cold(ambiguous, "duplicate file identity")
ambiguous.buffers[2].path = fixture.root .. "/./file"
rejects_cold(ambiguous, "duplicate file path")

-- An unchanged record still needs a fresh cold availability check after observers.
local scoped = vim.deepcopy(snapshot)
local scoped_cwd = fixture.directory("window cwd")
scoped.tabs[1].windows[1].cwd = scoped_cwd
fixture.equal(0, vim.fn.writefile({ vim.json.encode(scoped) }, path))
vim.api.nvim_create_autocmd("User", {
    pattern = "SessSaved",
    once = true,
    callback = function()
        fixture.equal(0, vim.fn.delete(scoped_cwd, "d"))
    end,
})
checks = {}
ok, err = api.session.load("bravo")
assert(
    not ok and err:find("session snapshot directory does not exist: " .. scoped_cwd, 1, true),
    err
)
fixture.equal(2, saves)
fixture.equal({ "bravo", "bravo" }, checks)
assert_unchanged()

-- Read at every barrier, but parse unchanged target bytes only once per switch.
-- An aborted transition must not seed reuse for the next transition.
remove_snapshot()
assert(storage.replace_snapshot("bravo", snapshot))
local file = assert(io.open(path, "rb"))
local target_bytes = assert(file:read("*a"))
assert(file:close())
local trace = {}
local read, decode = vim.uv.fs_read, vim.json.decode
vim.uv.fs_read = function(...)
    local content, read_err, code = read(...)
    if content == target_bytes then
        trace[#trace + 1] = "read"
    end
    return content, read_err, code
end
vim.json.decode = function(content, ...)
    if content == target_bytes then
        trace[#trace + 1] = "decode"
    end
    return decode(content, ...)
end
vim.api.nvim_create_autocmd("User", {
    pattern = "SessSaved",
    callback = function()
        trace[#trace + 1] = "save"
    end,
})
ok, err = api.session.load("bravo", {
    hooks = {
        before_transition = function()
            error("reject switch")
        end,
    },
})
assert(not ok and err:find("reject switch", 1, true), err)
fixture.equal({ "read", "decode" }, trace)
assert_unchanged()

trace, checks = {}, {}
assert(api.session.load("bravo", {
    hooks = {
        before_transition = function()
            trace[#trace + 1] = "hook"
        end,
    },
}))
fixture.equal({ "bravo", "bravo", "bravo" }, checks)
fixture.equal({ "read", "decode", "hook", "read", "save", "read" }, trace)
fixture.equal(1, restores)
fixture.equal("bravo", api.state.current().id)

trace, checks = {}, {}
assert(api.session.load("bravo"))
fixture.equal({}, checks)
fixture.equal({}, trace)
vim.uv.fs_read, vim.json.decode = read, decode

-- A save observer can change the final cold layout without changing file size
-- or inode. Use the replacement instead of the earlier validated record.
assert(api.session.load("alpha"))
require("sess.state").set_view("bravo", nil)
local named = vim.deepcopy(snapshot)
named.tabs[1].name = "before"
local before = vim.json.encode(named)
local after, matches = before:gsub('"name":"before"', '"name":"after!"')
fixture.equal(1, matches)
fixture.equal(#before, #after)
fixture.equal(0, vim.fn.writefile({ before }, path, "b"))
vim.api.nvim_create_autocmd("User", {
    pattern = "SessSaved",
    once = true,
    callback = function()
        fixture.equal(0, vim.fn.writefile({ after }, path, "b"))
    end,
})
checks = {}
assert(api.session.load("bravo"))
fixture.equal({ "bravo", "bravo" }, checks)
fixture.equal("after!", editor.capture().tabs[1].name)
