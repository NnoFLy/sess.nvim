fixture.setup()

local api = require("sess.api")
local views = require("sess.terminal.views")
local process = require("sess.agent.process_probe")
local _, _, session = api.session.create(fixture.directory("project"))
assert(api.session.load(session.id))

local jobs = {}
vim.fn.job_info = function(job)
    return { status = jobs[job] and "run" or "dead" }
end

local foreground = {}
local generations = {}
vim.fn.jobpid = function(job)
    return 1000 + job
end
process.job_agent = function()
    return "pi"
end
process.tree_agent = process.job_agent
process.foreground_agent = function(pid)
    local run = foreground[pid]
    if run then
        return run.agent, run.key
    end
end
process.generation = function(pid)
    return generations[pid]
end

local function terminal(id, job)
    local buf = vim.api.nvim_create_buf(not id, true)
    vim.api.nvim_open_term(buf, {})
    vim.b[buf].terminal_job_id = job
    jobs[job] = true
    if id then
        assert(api.agent.register(nil, { id = id, name = "pi", bufnr = buf, status = "working" }))
    end
    return buf
end

local left = terminal("left", 101)
local right = terminal("right", 102)
local builtin = terminal("builtin", 103)
local another_builtin = terminal("another-builtin", 105)
local discovered = terminal(nil, 106)
local unverified_discovered = terminal(nil, 107)
local discovered_id = "terminal:" .. discovered
foreground[1106] = { agent = "pi", key = "300:1" }
local editor = vim.api.nvim_create_buf(false, true)
assert(api.agent.register(nil, { id = "editor", name = "pi", bufnr = editor, status = "blocked" }))
local history = vim.api.nvim_create_buf(false, true)
assert(api.agent.register(nil, { id = "history", name = "pi", bufnr = history, status = "done" }))
assert(api.agent.register(nil, { id = "alias", name = "pi", bufnr = 0, status = "working" }))

local record = {
    owner = session.id,
    id = "pane-token",
    session = "$1",
    window = "@2",
    pane = "%3",
    server = 123,
    pid = 456,
    running = true,
    command = "pi",
    agent_terminal = "logical-recovery-id",
}
local right_record = vim.deepcopy(record)
local workloads = { [left] = record, [right] = right_record, [history] = false }
views.is_managed = function(buf)
    return workloads[buf] ~= nil
end
views.agent_workload = function(buf, job)
    if buf == left and job ~= 101 or buf == right and job ~= 102 then
        return false
    end
    return workloads[buf]
end

local function snapshots()
    local active = api.active.snapshot({ marks = false })
    local rows = {}
    for _, agent in ipairs(active.agents_by_id[session.id]) do
        rows[agent.id] = agent
    end
    return rows
end

local function live_entries()
    local ok, err, entries = api.agent.list_live()
    assert(ok, err)
    local rows = {}
    for _, entry in ipairs(entries) do
        rows[entry.agent.id] = entry
    end
    return rows
end

local before = snapshots()
assert(type(before.left.workload_id) == "string" and before.left.workload_id ~= "")
assert(before.left.workload_id == before.right.workload_id, "two clients show one pane incarnation")
assert(
    type(before.builtin.workload_id) == "string"
        and before.builtin.workload_id ~= before.left.workload_id
)
assert(before["another-builtin"].workload_id ~= before.builtin.workload_id)
assert(before.editor.verified ~= false and before.editor.status == "blocked")
assert(before.editor.workload_id == nil and not before.editor.terminal_target)
local unverified_row = before["terminal:" .. unverified_discovered]
assert(unverified_row.terminal_target and not unverified_row.live_identity)
assert(before.history.verified == false and before.history.workload_id == nil)
assert(before.alias.verified == false and before.alias.workload_id == nil)

local function explain(id)
    local ok, err, explanation = api.agent.explain(session.id, id)
    assert(ok, err)
    return explanation
end

local manual = explain("editor")
assert(
    manual.status == "blocked" and manual.source == "integration" and manual.authority == "manual"
)
assert(api.agent.report(session.id, "editor", { source = "fixture", seq = 1, status = "working" }))
local reported = explain("editor")
assert(
    reported.status == "working"
        and reported.source == "integration"
        and reported.authority == "lifecycle"
)

local live = live_entries()
assert(live.editor == nil and live.history == nil)
fixture.equal({
    owner = record.owner,
    id = record.id,
    session = record.session,
    window = record.window,
    pane = record.pane,
    server = record.server,
    pid = record.pid,
}, live.left.identity.persistent)
assert(live.left.identity.bufnr == left and live.left.identity.job_id == 101)
assert(live.left.identity.workload_id == before.left.workload_id)
assert(live.builtin.identity.bufnr == builtin and live.builtin.identity.job_id == 103)
assert(live.builtin.identity.persistent == nil)
assert(live["another-builtin"].identity.bufnr == another_builtin)
assert(api.agent.live_available(live.left))
assert(live.builtin.identity.registered and not live.builtin.identity.run)
assert(live["terminal:" .. unverified_discovered] == nil, "process names do not verify a run")
assert(live[discovered_id].identity.registered == false)
assert(
    live[discovered_id].identity.run == "300:1" and live[discovered_id].identity.foreground == "pi"
)
assert(api.agent.live_available(live[discovered_id]))

-- A second launch of the same agent in the same terminal invalidates the old
-- row, even though its agent ID and workload ID still match for summaries.
foreground[1106].key = "301:2"
local rerun = live_entries()[discovered_id]
assert(rerun.identity.workload_id == live[discovered_id].identity.workload_id)
assert(rerun.agent.name == live[discovered_id].agent.name)
assert(not api.agent.live_available(live[discovered_id]))
local previous_buf = vim.api.nvim_get_current_buf()
assert(not api.agent.focus_live(live[discovered_id]))
assert(vim.api.nvim_get_current_buf() == previous_buf)

-- Change the run during status collection, after the action captured its
-- matching identity. The final guard must not focus or acknowledge it.
local detector = require("sess.agent.discovery")
local original_explain, original_ack = detector.explain, detector.acknowledge
local acknowledgements = 0
local replace_after_probe
local probes = 0
detector.acknowledge = function()
    acknowledgements = acknowledgements + 1
end
detector.explain = function(buf, ...)
    local result, diagnostics = original_explain(buf, ...)
    if buf == discovered then
        probes = probes + 1
        if probes == replace_after_probe then
            foreground[1106].key = "302:3"
        end
    end
    return result, diagnostics
end
replace_after_probe = 1
local focused, focus_err = api.agent.focus_live(rerun)
assert(not focused and focus_err:find("foreground run changed", 1, true))
assert(probes == 1 and acknowledgements == 0)
assert(vim.api.nvim_get_current_buf() == previous_buf)
assert(require("sess.state").get_focused_agent_id(session.id) ~= discovered_id)

-- Inspect must reject a replacement during the selected explanation probe too.
foreground[1106].key = rerun.identity.run
probes, replace_after_probe = 0, 2
local inspected, inspect_err, stale = api.agent.explain(session.id, discovered_id, rerun.identity)
assert(probes == 2 and not inspected and not stale)
assert(inspect_err:find("foreground run changed", 1, true))
detector.explain, detector.acknowledge = original_explain, original_ack
foreground[1106].key = rerun.identity.run
assert(api.agent.focus_live(rerun))
assert(vim.api.nvim_get_current_buf() == discovered)

-- A different foreground agent, or loss of the run probe, is also stale.
foreground[1106].agent = "codex"
assert(not api.agent.live_available(rerun))
local codex = live_entries()[discovered_id]
assert(codex.agent.name == "codex" and codex.identity.workload_id == rerun.identity.workload_id)
foreground[1106] = nil
assert(not api.agent.live_available(codex))
assert(live_entries()[discovered_id] == nil)

-- A registration with verified process evidence is versioned too and does
-- not fall back to a plain terminal row when its known run disappears.
foreground[1105] = { agent = "pi", key = "400:1" }
assert(not api.agent.live_available(live["another-builtin"]))
local registered_run = live_entries()["another-builtin"]
assert(registered_run.identity.registered and registered_run.identity.run == "400:1")
foreground[1105] = nil
assert(not api.agent.live_available(registered_run))
assert(live_entries()["another-builtin"] == nil)

-- Labels, paths, and recovery IDs cannot link or split display workloads.
record.command, record.name, record.cwd, record.agent_terminal =
    "other", "title", "/other", "other-recovery-id"
assert(snapshots().left.workload_id == before.left.workload_id)
assert(api.agent.live_available(live.left))

-- The pane process can change without changing the Neovim buffer or client job.
record.pid = 457
local replaced = snapshots()
assert(replaced.left.workload_id ~= before.left.workload_id)
assert(replaced.right.workload_id == before.right.workload_id)
assert(not api.agent.live_available(live.left))
assert(live_entries().left.identity.persistent.pid == 457)

-- Managed pane generations are checked separately from display workload
-- identity; the tmux association and pane PID can be reused.
generations[123], generations[456] = "123:1", "456:1"
foreground[456] = { agent = "pi", key = "500:1" }
local pane_run = live_entries().right
assert(pane_run.identity.run == "500:1")
assert(pane_run.identity.pane_generation.owner == "456:1")
foreground[456].key = "501:2"
assert(not api.agent.live_available(pane_run))
local pane_rerun = live_entries().right
assert(pane_rerun.identity.workload_id == pane_run.identity.workload_id)
generations[456] = "456:2"
assert(not api.agent.live_available(pane_rerun))
assert(live_entries().right.identity.workload_id == pane_rerun.identity.workload_id)

-- An incomplete managed association must never degrade to builtin buf/job identity.
right_record.pane = nil
workloads[left] = false
jobs[103] = false
local unavailable = snapshots()
for _, id in ipairs({ "builtin", "left", "right" }) do
    local agent = unavailable[id]
    assert(agent.verified == false and agent.workload_id == nil and agent.status == "unknown")
end
local unverified = explain("right")
assert(unverified.status == "unknown" and unverified.authority == "none")
local remaining = live_entries()
assert(remaining.left == nil and remaining.right == nil and remaining.builtin == nil)

vim.b[builtin].terminal_job_id = 104
jobs[104] = true
assert(snapshots().builtin.workload_id ~= before.builtin.workload_id)
assert(not api.agent.live_available(live.builtin))

local registrations = require("sess.state").get_agents(session.id)
assert(registrations.left.workload_id == nil and registrations.right.verified == nil)
