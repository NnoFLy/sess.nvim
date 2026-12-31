fixture.setup()

local api = require("sess.api")
local command = require("sess.ui.command")
command.setup()
local notices = {}
vim.notify = function(message, level)
    notices[#notices + 1] = { message = message, level = level }
end
local function notified(fragment, level)
    assert(
        vim.iter(notices):any(function(notice)
            return notice.level == level and notice.message:find(fragment, 1, true) ~= nil
        end),
        vim.inspect(notices)
    )
end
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
    assert(message:find("including pinned sessions", 1, true))
    assert(message:find("terminal history", 1, true))
    fixture.equal(2, default)
    return 2
end
vim.cmd("Sess delete-all")
vim.fn.confirm = confirm
fixture.equal({}, ids)
fixture.equal(current.id, api.state.current().id)
assert(api.session.get(first) and api.session.get(second))

notified("No session snapshots were moved to trash", vim.log.levels.INFO)

-- Cancel at the second session's individual terminal prompt after the first
-- move has already committed. Exercise the real plan and trash records.
local tmux = require("sess.terminal.tmux")
local discover = tmux.discover
tmux.discover = function(id)
    return id == second.id and { { id = "terminal", running = true } } or {}, nil, {}
end
local prompts = 0
vim.fn.confirm = function(_, _, default)
    fixture.equal(2, default)
    prompts = prompts + 1
    return prompts == 1 and 1 or 2
end
notices = {}
vim.cmd("Sess delete-all")
vim.fn.confirm = confirm
tmux.discover = discover
fixture.equal(2, prompts)
fixture.equal({ first.id }, ids)
assert(not api.session.get(first) and api.session.get(second) and api.session.get(current))
fixture.equal(current.id, api.state.current().id)
notified("Moved 1 session snapshot to trash", vim.log.levels.INFO)
notified("The other session snapshots were not moved", vim.log.levels.INFO)
notified(":Sess restore {target}", vim.log.levels.INFO)
assert(not vim.iter(notices):any(function(notice)
    return notice.message:find(":Sess trash:", 1, true) ~= nil
end))

-- Recover by an exact key from command completion without a picker. The live
-- session and editor buffer must stay where they were.
local available, _, trash = api.session.list_deleted()
assert(available and #trash == 1)
fixture.equal(first.id, trash[1].id)
assert(vim.tbl_contains(vim.fn.getcompletion("Sess restore ", "cmdline"), trash[1].key))
notices = {}
vim.cmd("Sess restore " .. trash[1].key)
notified('Restored snapshot "first"', vim.log.levels.INFO)
notified(first.metadata.cwd, vim.log.levels.INFO)
notified("not loaded", vim.log.levels.INFO)
assert(api.session.get(first))
fixture.equal(current.id, api.state.current().id)
fixture.equal(buffer, vim.api.nvim_get_current_buf())
ids = {}

-- A failed move leaves that session and the current one alone, but reports
-- previously committed deletions without rolling them back.
local rename = vim.uv.fs_rename
vim.uv.fs_rename = function(source, destination)
    if source:match("/sessions/second$") and destination:find("/trash/", 1, true) then
        return nil, "injected rename failure"
    end
    return rename(source, destination)
end
notices = {}
vim.fn.confirm = function()
    return 1
end
vim.cmd("Sess delete-all")
vim.fn.confirm = confirm
vim.uv.fs_rename = rename
notified("injected rename failure", vim.log.levels.ERROR)
notified("Moved 1 session snapshot to trash", vim.log.levels.ERROR)
notified("The other session snapshots were not moved", vim.log.levels.ERROR)
fixture.equal({ first.id }, ids)
assert(not api.session.get(first) and api.session.get(second) and api.session.get(current))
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
local ok, err, count = api.session.delete_all({
    confirm_all = function()
        error("empty catalog must not prompt")
    end,
})
assert(ok, err)
fixture.equal(0, count)
