fixture.setup()

local api = require("sess.api")
local command = require("sess.ui.command")
command.setup()
local function create(id)
    local ok, err, item = api.session.create(fixture.directory(id), { id = id, name = id })
    assert(ok, err)
    return item
end

local first = create("first")
local second = create("second")
local current = create("current")
assert(api.session.toggle_pin(first))
local buffer = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "unsaved text" })

local ids = {}
vim.api.nvim_create_autocmd("User", {
    pattern = "SessDeleted",
    callback = function(event)
        ids[#ids + 1] = event.data.session.id
        local nested, nested_err = api.session.delete_all()
        assert(not nested and nested_err:find("transition already in progress", 1, true))
        assert(not api.session.get(event.data.session.id))
    end,
})

local confirm = vim.fn.confirm
vim.fn.confirm = function(message, _, default)
    assert(message:find("3 stored sessions", 1, true))
    fixture.equal(2, default)
    return 2
end
vim.cmd("Sess delete-all")
vim.fn.confirm = confirm
fixture.equal({}, ids)
fixture.equal(current.id, api.state.current().id)
assert(api.session.get(first) and api.session.get(second))

-- A failed move leaves that session and the current one alone, but reports
-- previously committed deletions without rolling them back.
local rename = vim.uv.fs_rename
vim.uv.fs_rename = function(source, destination)
    if source:match("/sessions/second$") and destination:find("/trash/", 1, true) then
        return nil, "injected rename failure"
    end
    return rename(source, destination)
end
local ok, err, count = api.session.delete_all()
vim.uv.fs_rename = rename
assert(not ok and err:find("injected rename failure", 1, true), err)
fixture.equal(1, count)
fixture.equal({ first.id }, ids)
fixture.equal(current.id, api.state.current().id)
fixture.equal(buffer, vim.api.nvim_get_current_buf())

vim.fn.confirm = function(message)
    assert(message:find("2 stored sessions", 1, true))
    return 1
end
vim.cmd("Sess delete-all")
vim.fn.confirm = confirm
fixture.equal({ first.id, second.id, current.id }, ids)
assert(api.state.current() == nil)
assert(api.state.prev() == nil)
fixture.equal({}, api.state.active())
assert(vim.api.nvim_buf_is_loaded(buffer) and vim.bo[buffer].modified)
fixture.equal({ "unsaved text" }, vim.api.nvim_buf_get_lines(buffer, 0, -1, false))
local listed, list_err, deleted = api.session.list_deleted()
assert(listed, list_err)
fixture.equal(3, #deleted)
assert(api.session.restore(first.id))

assert(api.session.delete_all())
ok, err, count = api.session.delete_all({
    confirm_all = function()
        error("empty catalog must not prompt")
    end,
})
assert(ok, err)
fixture.equal(0, count)
