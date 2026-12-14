local api = require("sess.api")
local storage = require("sess.storage")

for _, days in ipairs({ true, "7", 0, -2, 1.5, math.huge }) do
    local ok, err = api.opts.setup({ trash_retention_days = days })
    assert(not ok and err:find("trash_retention_days", 1, true), err)
end
fixture.setup()
local trash = storage.root() .. "/trash/"
local now = os.time()
local day = 86400

local function put_in_trash(id, timestamp)
    local ok, err, item = api.session.create(fixture.directory(id), { id = id, name = id })
    assert(ok, err)
    assert(api.session.delete(item))
    local listed, list_err, entries = api.session.list_deleted()
    assert(listed, list_err)
    local entry = assert(vim.iter(entries):find(function(record)
        return record.id == id
    end))
    local path = trash .. id .. "-" .. timestamp .. "-1"
    assert(vim.uv.fs_rename(trash .. entry.key, path))
    return path
end

local expired = put_in_trash("old-session", now - 7 * day)
local recent = put_in_trash("recent", now - 7 * day + 1)
local corrupt = put_in_trash("corrupt", now - 10 * day)
vim.fn.writefile({ "not json" }, corrupt .. "/metadata.json")
local outside = fixture.directory("outside")
vim.fn.writefile({ "keep" }, outside .. "/keep")
assert(vim.uv.fs_symlink(outside, expired .. "/link", { dir = true }))
local link = trash .. "untrusted-" .. (now - 10 * day) .. "-1"
assert(vim.uv.fs_symlink(outside, link, { dir = true }))

local ok, err, removed = api.session.cleanup_deleted()
assert(ok, err)
fixture.equal(0, removed)
assert(vim.uv.fs_lstat(expired), "default retention must preserve old trash")

fixture.startup(([[
check(function()
    local now, expired, recent, corrupt, outside, link = %d, %q, %q, %q, %q, %q
    os.time = function() return now end
    assert(require("sess").setup({
        store_path = vim.env.SESS_TEST_ROOT .. "/store",
        auto_resume = false, auto_save = false, trash_retention_days = 7,
    }))
    assert(not vim.uv.fs_lstat(expired), "setup must purge at the retention boundary")
    assert(vim.uv.fs_lstat(recent) and vim.uv.fs_lstat(corrupt) and vim.uv.fs_lstat(link))
    assert(vim.fn.readfile(outside .. "/keep")[1] == "keep")

    now = now + 1
    local api = require("sess.api")
    local delete = vim.fn.delete
    vim.fn.delete = function(path, flags)
        if vim.fs.basename(path) == vim.fs.basename(recent) then
            return -1
        end
        return delete(path, flags)
    end
    local ok, err, count, issues = api.session.cleanup_deleted()
    vim.fn.delete = delete
    assert(not ok and err:find("failed to permanently delete", 1, true), err)
    assert(count == 0 and #issues == 2 and vim.uv.fs_lstat(recent))

    require("sess.ui.command").setup()
    vim.cmd("Sess cleanup")
    assert(not vim.uv.fs_lstat(recent), "manual cleanup must use the current time")
    assert(vim.uv.fs_lstat(corrupt) and vim.uv.fs_lstat(link))
end)
]]):format(now, expired, recent, corrupt, outside, link))
