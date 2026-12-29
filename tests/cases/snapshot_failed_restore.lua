fixture.setup()
local api = vim.api
local editor = require("sess.editor")
local sessions = require("sess.api").session

assert(sessions.create(fixture.directory("target"), { id = "target" }))
vim.cmd.vnew()
assert(sessions.create(fixture.directory("source"), { id = "source" }))
require("sess.state").set_view("target", nil)
local original = api.nvim_get_current_buf()

local restore = editor.restore
local pristine, changed
editor.restore = function(view, rollback, options)
    local diagnostics = restore(view, rollback, options)
    if not rollback then
        local buffers = vim.tbl_keys(view.buffers)
        fixture.equal(2, #buffers)
        pristine, changed = unpack(buffers)
        api.nvim_buf_set_lines(changed, 0, -1, false, { "created by a callback" })
        error("injected cold restore failure")
    end
    return diagnostics
end

local ok, err = sessions.load("target")
editor.restore = restore
assert(not ok and err:find("injected cold restore failure", 1, true), tostring(err))
assert(not err:find("rollback failed", 1, true), err)
fixture.equal(original, api.nvim_get_current_buf())
assert(not api.nvim_buf_is_valid(pristine), "failed restore leaked a pristine buffer")
assert(api.nvim_buf_is_valid(changed) and vim.bo[changed].modified)
fixture.equal({ "created by a callback" }, api.nvim_buf_get_lines(changed, 0, -1, false))

-- A file's read hook can delete another materialized file before its split is
-- populated. Do not commit the cold load with a parking buffer in that split.
local cwd = fixture.directory("files")
assert(sessions.create(cwd, { id = "files" }))
local first, second = cwd .. "/first.txt", cwd .. "/second.txt"
vim.fn.writefile({ "first" }, first)
vim.fn.writefile({ "second" }, second)
vim.cmd.edit(first)
vim.cmd("rightbelow vnew")
vim.cmd.edit(second)
assert(sessions.load("source"))
local state = require("sess.state")
state.set_view("files", nil)
for _, file in ipairs({ first, second }) do
    api.nvim_buf_delete(vim.fn.bufnr(file), {})
end

local deleted
api.nvim_create_autocmd("BufReadPost", {
    pattern = first,
    once = true,
    callback = function()
        local buf = vim.fn.bufnr(second)
        api.nvim_buf_delete(buf, {})
        deleted = not api.nvim_buf_is_valid(buf)
    end,
})
local before = api.nvim_get_current_buf()
ok, err = sessions.load("files")
assert(deleted, "test callback did not delete the second buffer")
assert(not ok and err:find("required snapshot buffer was deleted", 1, true), tostring(err))
assert(not err:find("rollback failed", 1, true), err)
fixture.equal(before, api.nvim_get_current_buf())
fixture.equal("source", state.get_current_session().id)
assert(sessions.load("files"))
fixture.equal(second, api.nvim_buf_get_name(0))
