local api = require("sess.api")
local git = require("sess.git")
local sidebar = require("sess.ui.sidebar")
local storage = require("sess.storage")

local repo = fixture.directory("repo")
local subdir = fixture.directory("repo/subdir")
local other = fixture.directory("other")
fixture.directory("repo/.git")
fixture.directory("other/.git")
fixture.setup()
sidebar.configure({ width = 60, refresh_interval = 60000 })

local probes = {}
git.read = function(cwd, done)
    local probe = { cwd = cwd, done = done }
    probes[#probes + 1] = probe
    return function()
        probe.cancelled = true
    end
end

local function wait_probe(index, cwd)
    assert(vim.wait(1000, function()
        return probes[index] ~= nil
    end))
    fixture.equal(index, #probes)
    fixture.equal(cwd, probes[index].cwd)
    return probes[index]
end

local function no_probe_after(count)
    assert(not vim.wait(350, function()
        return #probes > count
    end), "unexpected Git status probe")
end

local function event(name, buffer)
    vim.api.nvim_exec_autocmds(name, { group = "sess-sidebar", buffer = buffer })
end

local clean = { branch = "current", staged = 0, unstaged = 0, untracked = 0 }
local changed = { branch = "current", staged = 1, unstaged = 0, untracked = 0 }
assert(api.session.create(other, { id = "other", name = "Other" }))
wait_probe(1, other).done({ branch = "inactive", staged = 0, unstaged = 0, untracked = 0 })
assert(api.session.create(subdir, { id = "current", name = "Current" }))
wait_probe(2, subdir).done(clean)
assert(sidebar.open())
local sidebar_buf = vim.api.nvim_get_current_buf()
wait_probe(3, subdir).done(clean)

local outside = vim.fn.bufadd(other .. "/file")
event("BufWritePost", outside)
no_probe_after(3)

-- A session can start in a subdirectory and still observe saves at the worktree root.
local inside = vim.fn.bufadd(repo .. "/file")
event("BufWritePost", inside)
event("BufWritePost", inside)
local in_flight = wait_probe(4, subdir)
event("FocusGained")
event("TermLeave")
no_probe_after(4)
assert(not in_flight.cancelled)
in_flight.done(changed)
local lines = table.concat(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false), "\n")
assert(lines:find("current +1", 1, true))
assert(lines:find("inactive", 1, true))

local follow_up = wait_probe(5, subdir)
local tick = vim.api.nvim_buf_get_changedtick(sidebar_buf)
follow_up.done(changed)
fixture.equal(tick, vim.api.nvim_buf_get_changedtick(sidebar_buf))
no_probe_after(5)

event("FocusGained")
local previous = wait_probe(6, subdir)
event("TermLeave")
no_probe_after(6)
assert(api.session.load("other"))
wait_probe(7, other).done({ branch = "inactive", staged = 0, unstaged = 0, untracked = 0 })
previous.done(clean)
fixture.equal(1, storage.read_git_status("current", subdir).staged)
no_probe_after(7)

event("TermLeave")
assert(sidebar.close())
event("FocusGained")
no_probe_after(7)

-- A newer request must still run if the original guard expires before launch.
local current = require("sess.state").get_current_session()
local valid = true
local function no_redraw()
    error("unchanged status redrew the sidebar")
end
git.refresh(current, no_redraw, function()
    return valid
end)
git.refresh(current, no_redraw, function()
    return true
end)
valid = false
wait_probe(8, other).done({ branch = "inactive", staged = 0, unstaged = 0, untracked = 0 })
