fixture.setup()
local api = require("sess.api")
local _, _, item = api.session.create(fixture.directory("project"), { name = "project" })
api.active.snapshot_async = function(callback)
    callback(api.active.initial_snapshot())
end
local sidebar = require("sess.ui.sidebar")
sidebar.configure({ refresh_interval = 60000 })
local function open()
    assert(sidebar.open())
    vim.api.nvim_win_set_cursor(vim.api.nvim_get_current_win(), { 3, 0 })
end
local function key(lhs)
    return vim.fn.maparg(lhs, "n", false, true).callback()
end
open()
local prompts, callback = 0
vim.ui.input = function(_, done)
    prompts = prompts + 1
    callback = done
end
local function name()
    local ok, err, session = api.session.get(item.id)
    assert(ok, err)
    return session.metadata.name
end
key("rr")
local first = callback
key("rr")
key("p")
key("<Tab>")
assert(not sidebar.refresh())
fixture.equal(1, prompts)
first(nil)
fixture.equal("project", name())
key("rr")
callback("   ")
fixture.equal("project", name())
key("rr")
callback(" name | let g:sess_injected = 1 ")
fixture.equal("name | let g:sess_injected = 1", name())
assert(vim.g.sess_injected == nil)
callback("duplicate")
fixture.equal("name | let g:sess_injected = 1", name())

-- Old callbacks must not release a newer prompt's guard after close/reopen.
key("rr")
local old = callback
assert(sidebar.close())
open()
key("rr")
local current = callback
old("stale")
assert(not sidebar.refresh())
current("fresh")
fixture.equal("fresh", name())
first("very late")
fixture.equal("fresh", name())

-- A disappearing active target is rejected even if its stored record survives.
key("rr")
local vanished = callback
assert(api.session.unload(item.id))
vanished("inactive rename")
fixture.equal("fresh", name())
assert(sidebar.is_open())
assert(api.session.load(item.id))
assert(sidebar.refresh())
vim.api.nvim_set_current_win(vim.fn.bufwinid("Sess Sidebar"))
vim.api.nvim_win_set_cursor(0, { 3, 0 })

-- Throwing prompt providers/callbacks release the pending guard.
vim.ui.input = function()
    error("input provider failed")
end
key("rr")
assert(sidebar.refresh())
vim.ui.input = function(_, done)
    callback = done
end
key("rr")
local original_rename = api.session.rename
api.session.rename = function()
    error("rename callback failed")
end
callback("throw")
api.session.rename = original_rename
assert(sidebar.refresh())
assert(sidebar.close())

-- Late async refresh completion cannot overwrite a reopened instance.
local refresh_done
api.active.snapshot_async = function(done)
    refresh_done = done
    return function() end
end
open()
local late = refresh_done
assert(sidebar.close())
open()
local latest = refresh_done
late({ sessions = {} })
assert(not sidebar.refresh() or sidebar.is_open())
latest(api.active.initial_snapshot())
local session_line = vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 2, 3, false)[1]
assert(session_line:find("fresh", 1, true))
-- Refresh exceptions and reported failures both release the refresh guard.
api.active.snapshot_async = function()
    error("refresh provider failed")
end
assert(not sidebar.refresh())
api.active.snapshot_async = function(_, options)
    options.on_error("refresh failed")
end
assert(sidebar.refresh())
api.active.snapshot_async = function(done)
    done(api.active.initial_snapshot())
end
assert(sidebar.refresh())
assert(sidebar.close())

-- Duplicate diagnostics from several agents and repeated refreshes should
-- warn once until a completed refresh shows the issue has cleared.
local warnings, diagnostics = {}, { "terminal probe failed", "terminal probe failed" }
vim.notify = function(message, level)
    if level == vim.log.levels.WARN then
        warnings[#warnings + 1] = message
    end
end
api.active.snapshot_async = function(done)
    local snapshot = api.active.initial_snapshot()
    snapshot.diagnostics = diagnostics
    done(snapshot)
end
open()
assert(sidebar.refresh())
diagnostics = { "mark read failed", "terminal probe failed" }
assert(sidebar.refresh())
diagnostics = {}
assert(sidebar.refresh())
diagnostics = { "terminal probe failed" }
assert(sidebar.refresh())
fixture.equal({
    "[sess.nvim] sidebar: terminal probe failed",
    "[sess.nvim] sidebar: mark read failed",
    "[sess.nvim] sidebar: terminal probe failed",
}, warnings)
assert(sidebar.close())

local notifications = {}
api.active.snapshot_async = function(done)
    done(api.active.initial_snapshot())
end
vim.notify = function(message, level)
    notifications[#notifications + 1] = { message, level }
end
open()
local function check_delete_prompt(target, membership, effect, approve)
    local prompted = false
    vim.fn.confirm = function(message, _, default)
        fixture.equal(2, default)
        assert(message:find('Delete session "' .. target.metadata.name .. '"?', 1, true))
        assert(message:find("Path: " .. target.metadata.cwd, 1, true))
        assert(message:find("State: " .. membership, 1, true))
        assert(message:find(effect, 1, true))
        prompted = true
        return approve and approve() or default
    end
    key("dd")
    assert(prompted)
    assert(api.session.get(target))
end
local current = api.state.current()
fixture.equal(item.id, current.id)
check_delete_prompt(current, "current", "closes the current session's editing layout")
fixture.equal({}, notifications)

local original_setreg = vim.fn.setreg
local function check_copy(write, expected_message, expected_level)
    vim.fn.setreg = function(register, value)
        fixture.equal("+", register)
        fixture.equal(current.metadata.cwd, value)
        return write()
    end
    local before = #notifications
    key("yp")
    fixture.equal(before + 1, #notifications)
    local message, level = unpack(notifications[#notifications])
    assert(message:find(expected_message, 1, true))
    fixture.equal(expected_level, level)
end
check_copy(function()
    return 1
end, "failed to copy session path", vim.log.levels.ERROR)
check_copy(function()
    error("clipboard unavailable")
end, "clipboard unavailable", vim.log.levels.ERROR)
check_copy(function()
    return 0
end, "Copied path", vim.log.levels.INFO)
vim.fn.setreg = original_setreg

-- Simulate disk replacement with the same ID and metadata while the prompt
-- is open. The live active entry alone is not sufficient proof to delete it.
local storage = require("sess.storage")
local original_identity = storage.session_identity
check_delete_prompt(current, "current", "closes the current session's editing layout", function()
    storage.session_identity = function(id)
        local identity, err = original_identity(id)
        if identity and id == current.id then
            identity.ino = identity.ino + 1
        end
        return identity, err
    end
    return 1
end)
storage.session_identity = original_identity
assert(notifications[#notifications][1]:find("selected session changed before deletion", 1, true))

-- A second active session must not be described as the current session.
local created, create_err, other =
    api.session.create(fixture.directory("other"), { name = "other" })
assert(created, create_err)
assert(sidebar.refresh())
local win = vim.fn.bufwinid("Sess Sidebar")
vim.api.nvim_set_current_win(win)
local selected_line
for line, text in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if text:find("fresh", 1, true) then
        selected_line = line
        break
    end
end
vim.api.nvim_win_set_cursor(win, { assert(selected_line), 0 })
check_delete_prompt(current, "active", "removes the session from the active list")
vim.fn.confirm = function()
    return 1
end
key("dd")
assert(not api.session.get(current))
fixture.equal('[sess.nvim] Moved session "fresh" to trash.', notifications[#notifications][1])
fixture.equal(other.id, api.state.current().id)
assert(sidebar.close())
