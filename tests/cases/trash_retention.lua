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
local invalid_snapshot = put_in_trash("invalid-snapshot", now - 10 * day)
assert(vim.fn.writefile({ "not json" }, invalid_snapshot .. "/session.json") == 0)
local legacy_snapshot = put_in_trash("legacy-snapshot", now - 10 * day)
local script = "let g:sess_trash_legacy_executed = 1"
assert(vim.uv.fs_unlink(legacy_snapshot .. "/session.json"))
assert(vim.fn.writefile({ script }, legacy_snapshot .. "/session.vim") == 0)
local mixed_snapshot = put_in_trash("mixed-snapshot", now - 10 * day)
assert(vim.fn.writefile({ script }, mixed_snapshot .. "/session.vim") == 0)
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
    local now, expired, recent, outside = %d, %q, %q, %q
    local preserved = %s
    local function assert_preserved()
        for path, content in pairs(preserved) do
            assert(vim.uv.fs_lstat(path), "cleanup removed " .. path)
            if content then
                assert(vim.fn.readfile(path)[1] == content, "cleanup changed " .. path)
            end
        end
        assert(vim.g.sess_trash_legacy_executed == nil)
    end
    os.time = function() return now end
    assert(require("sess").setup({
        store_path = vim.env.SESS_TEST_ROOT .. "/store",
        auto_resume = false, auto_save = false, trash_retention_days = 7,
    }))
    assert(not vim.uv.fs_lstat(expired), "setup must purge at the retention boundary")
    assert(vim.uv.fs_lstat(recent))
    assert_preserved()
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
    assert(count == 0 and #issues == 5 and vim.uv.fs_lstat(recent))
    local function assert_issue(diagnostic)
        assert(vim.iter(issues):any(function(issue)
            return issue:find(diagnostic, 1, true)
        end), vim.inspect(issues))
    end
    assert_issue("invalid session snapshot")
    assert_issue("unsupported legacy session snapshot")
    assert_issue("both session.json and session.vim exist")

    local storage = require("sess.storage")
    local list_trash = storage.list_trash
    local snapshot_path = recent .. "/session.json"
    local snapshot = vim.fn.readfile(snapshot_path)
    storage.list_trash = function()
        local entries, err, issues = list_trash()
        assert(vim.fn.writefile({ "changed after scan" }, snapshot_path) == 0)
        return entries, err, issues
    end
    ok, err, count, issues = api.session.cleanup_deleted()
    storage.list_trash = list_trash
    assert(ok, err)
    assert(count == 0 and vim.fn.readfile(snapshot_path)[1] == "changed after scan")
    assert_issue("skipping trash entry " .. vim.fs.basename(recent) .. ": invalid session snapshot")
    assert(vim.fn.writefile(snapshot, snapshot_path) == 0)

    require("sess.ui.command").setup()
    vim.cmd("Sess cleanup")
    assert(not vim.uv.fs_lstat(recent), "manual cleanup must use the current time")
    assert_preserved()
end)
]]):format(
    now,
    expired,
    recent,
    outside,
    vim.inspect({
        [corrupt .. "/metadata.json"] = "not json",
        [link] = false,
        [invalid_snapshot .. "/session.json"] = "not json",
        [legacy_snapshot .. "/session.vim"] = script,
        [mixed_snapshot .. "/session.vim"] = script,
        [mixed_snapshot .. "/session.json"] = false,
    })
))
