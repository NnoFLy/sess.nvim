fixture.setup()

local api = require("sess.api")
local editor = require("sess.editor")
local storage = require("sess.storage")

local _, _, a = api.session.create(fixture.directory("a"))
local a_buffer = vim.api.nvim_get_current_buf()
local _, _, b = api.session.create(fixture.directory("b"))
local b_buffer = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(b_buffer, 0, -1, false, { "only in b" })
assert(api.session.load(a))
fixture.equal(a_buffer, vim.api.nvim_get_current_buf())
fixture.equal({ "" }, vim.api.nvim_buf_get_lines(a_buffer, 0, -1, false))
fixture.equal({ "only in b" }, vim.api.nvim_buf_get_lines(b_buffer, 0, -1, false))

local path = assert(storage.get_session_path(b.id))
local original = assert(storage.read_session(b.id))
vim.uv.fs_unlink(path)

local before = assert(storage.read_session(a.id))
local ok, err = api.session.load(b)
assert(not ok and err:match("missing session snapshot"))
fixture.equal(before, storage.read_session(a.id))
assert(storage.replace_snapshot(b.id, original))

local function reentrant()
    local nested, nested_err = api.session.load(b)
    assert(not nested and nested_err:match("in progress"))
end

assert(
    api.session.load(b, { hooks = { before_transition = reentrant, after_operation = reentrant } })
)
assert(api.session.load(a))
ok, err = api.session.load(b, {
    hooks = {
        before_transition = function()
            vim.uv.fs_unlink(path)
        end,
    },
})

assert(not ok and err:match("missing session snapshot"))
fixture.equal(a.id, api.state.current().id)
assert(storage.replace_snapshot(b.id, original))

-- Build mixed cwd scopes, then fail after a destructive view change.
local global = fixture.directory("global")
local tabcwd = fixture.directory("tab")
local windowcwd = fixture.directory("window")
vim.cmd.cd(global)
vim.cmd.tcd(tabcwd)
vim.cmd("split")
vim.cmd.lcd(windowcwd)
vim.cmd("tabnew")
vim.cmd.lcd(a.metadata.cwd)
vim.cmd("tabprevious")

local view = editor.capture()
local restore = editor.restore
local delete_buffer = vim.api.nvim_buf_delete
local cleanup_failures = 0
editor.restore = function(target, rollback)
    if not rollback then
        restore(target, rollback)
        error("injected transition failure")
    end
    vim.api.nvim_buf_delete = function(buf, opts)
        assert(next(opts) == nil)
        assert(vim.api.nvim_buf_get_name(buf) == "" and #vim.fn.win_findbuf(buf) == 0)
        cleanup_failures = cleanup_failures + 1
        error("injected temporary buffer cleanup failure")
    end
    local called, diagnostics = pcall(restore, target, rollback)
    vim.api.nvim_buf_delete = delete_buffer
    if not called then
        error(diagnostics)
    end
    return diagnostics
end

local before_commit = api.state.prev()
local loads = 0
local watch = vim.api.nvim_create_autocmd("User", {
    pattern = "SessLoaded",
    callback = function()
        loads = loads + 1
    end,
})
ok, err = api.session.load(b)
vim.api.nvim_del_autocmd(watch)
editor.restore = restore
fixture.equal(1, cleanup_failures)
local initiating = err and err:find("injected transition failure", 1, true)
local cleanup = err and err:find("failed to remove temporary restore buffer", 1, true)
assert(not ok and initiating and cleanup and initiating < cleanup, tostring(err))
assert(err:find("injected temporary buffer cleanup failure", 1, true), err)
assert(not err:find("rollback failed", 1, true), err)
fixture.equal(0, loads)
fixture.equal(before_commit, api.state.prev())
fixture.equal(a.id, api.state.current().id)

local restored = editor.capture()
fixture.equal(view.cwd, restored.cwd)
fixture.equal(#view.tabs, #restored.tabs)

for i, tab in ipairs(view.tabs) do
    fixture.equal(tab.cwd, restored.tabs[i].cwd)

    local function window_dirs(t)
        local dirs = {}

        for _, w in pairs(t.windows) do
            table.insert(dirs, w.cwd or "global-or-tab")
        end

        table.sort(dirs)

        return dirs
    end

    fixture.equal(window_dirs(tab), window_dirs(restored.tabs[i]))
end

for buf, listed in pairs(view.listing) do
    fixture.equal(listed, vim.bo[buf].buflisted)
end

-- Unexpected exceptions release the guard; same-session loads don't run hooks.
local replace_snapshot = storage.replace_snapshot
storage.replace_snapshot = function()
    error("unexpected")
end

ok, err = api.session.save()
storage.replace_snapshot = replace_snapshot
assert(not ok and err:match("unexpected"))
assert(api.session.save())

local sessions_before = select(3, api.session.list())

-- Let the outgoing save succeed, then fail the new session's snapshot.
storage.replace_snapshot = function(id, record)
    if id == a.id then
        return replace_snapshot(id, record)
    end

    return false, "create snapshot failed"
end

ok, err = api.session.create(fixture.directory("failed-create"))
storage.replace_snapshot = replace_snapshot
assert(not ok and err:match("create snapshot failed"))
fixture.equal(a.id, api.state.current().id)
fixture.equal(#sessions_before, #select(3, api.session.list()))

local touch = require("sess.session").touch
require("sess.session").touch = function()
    error("metadata write failed")
end

local diagnostics
ok, err, _, diagnostics = api.session.save()
assert(ok, err)
assert(diagnostics[1]:match("metadata write failed"))
require("sess.session").touch = touch
assert(api.session.load(a, {
    hooks = {
        before_transition = function()
            error("must not run")
        end,
    },
}))

-- Cold loads use the same editor restore without a native session event.
require("sess.state").set_view(b.id, nil)
local native_loads = 0
vim.api.nvim_create_autocmd("SessionLoadPost", {
    callback = function()
        native_loads = native_loads + 1
    end,
})
assert(api.session.load(b))
fixture.equal(b.metadata.cwd, vim.fn.getcwd())
fixture.equal(b.id, api.state.current().id)
fixture.equal("", vim.v.this_session)
fixture.equal(0, native_loads)
