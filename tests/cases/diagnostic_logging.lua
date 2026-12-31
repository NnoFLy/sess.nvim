fixture.setup()

local log = require("sess.log")
local notices = {}
vim.notify = function(message, level)
    notices[#notices + 1] = { message, level }
end

log.diagnostics({ "quiet diagnostic" }, { silent = true })
fixture.equal({}, notices)
log.diagnostics({ "first issue", "first issue", "second issue" })
fixture.equal(1, #notices)
fixture.equal(vim.log.levels.WARN, notices[1][2])
assert(notices[1][1]:find("2 warnings", 1, true))
assert(notices[1][1]:find("first issue", 1, true))
assert(notices[1][1]:find("second issue", 1, true))
fixture.equal({ "second issue", "first issue", "quiet diagnostic" }, log.recent_diagnostics())

-- A noncritical background Git failure is inspectable but never notifies.
local storage = require("sess.storage")
local read_git_status = storage.read_git_status
storage.read_git_status = function()
    return nil, "Git summary unavailable"
end
require("sess.git").saved({ id = "test", metadata = { cwd = fixture.root } })
storage.read_git_status = read_git_status
fixture.equal(1, #notices)
fixture.equal("sidebar Git status: Git summary unavailable", log.recent_diagnostics()[1])

log.error("explicit operation failed")
fixture.equal({ "[sess.nvim] explicit operation failed", vim.log.levels.ERROR }, notices[2])

local device = "could not restore 6 terminals: the Sess session device changed"
local stale = "stale mark @1: session not found: abc"
local trash = "skipping trash entry xyz: unsupported legacy session snapshot (session.vim)"
log.diagnostics({ device, stale, trash }, { silent = true })
log.diagnostics({ "sidebar: " .. device, "sidebar: " .. stale, trash })
fixture.equal(3, #notices)
log.diagnostics({ device, stale, trash })
fixture.equal(3, #notices)
fixture.equal(trash, log.recent_diagnostics()[1])
local changed = "could not restore terminal abc: the Sess session device changed"
log.diagnostics({ device, changed })
fixture.equal("[sess.nvim] " .. changed, notices[4][1])
for i = 5, 6 do
    log.diagnostics({ changed, "could not restore terminal abc: permission denied" })
    fixture.equal("[sess.nvim] could not restore terminal abc: permission denied", notices[i][1])
end

for i = 1, 101 do
    log.record("message " .. i)
end
local recent = log.recent_diagnostics()
fixture.equal(100, #recent)
fixture.equal("message 101", recent[1])
fixture.equal("message 2", recent[100])
