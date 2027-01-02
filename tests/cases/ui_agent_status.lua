local status = require("sess.ui.agent_status")
local display = require("sess.ui.display")
local icons = require("sess.ui.icons")

local function text(parts)
    return table.concat(vim.tbl_map(function(part)
        return part.text
    end, parts))
end

local states = {
    { "blocked", "!", "needs input" },
    { "done", "◇", "finished" },
    { "working", "●", "working" },
    { "unknown", "?", "unknown" },
    { "idle", "○", "idle" },
}
for _, case in ipairs(states) do
    local state, marker, label = unpack(case)
    local agent = { id = state, status = state }
    local opts = { highlights = { [state] = "Test" .. state } }
    local parts = status.parts(agent, opts)
    assert(status.label(agent) == label)
    assert(parts[1].state == state and parts[1].highlight == "Test" .. state)
    assert(text(parts) == marker .. " " .. label)
    assert(text(status.parts(agent, opts, 1)) == marker)
    assert(text(status.parts(agent, { style = "compact" })) == marker)
end
assert(status.state("BLOCKED") == "blocked")
assert(status.label({ status = "approval" }) == "unknown")
assert(status.label({ status = "ready" }) == "unknown")
assert(vim.deep_equal(status.parts(nil), {}))
assert(icons.status.done ~= icons.metadata.previous)
assert(text(status.parts({ status = "done" }, { icons = false })) == "x finished")
assert(text(status.parts({ status = "working" }, { ascii_fallback = true })) == "* working")

local options = { symbols = { status = { working = "界" } } }
local working = { status = "working", elapsed_minutes = 2.9 }
assert(text(status.parts(working, options, 1)) == "")
assert(text(status.parts(working, options, 2)) == "界")
local full_width = display.display_width("界 working")
assert(text(status.parts(working, options, 4)) == "界")
assert(text(status.parts(working, options, 5)) == "界 2m")
assert(text(status.parts(working, options, full_width + 2)) == "界 2m")
assert(text(status.parts(working, options, full_width + 3)) == "界 working 2m")
local seen = { status = "done", seen = true, elapsed_minutes = 0 }
assert(status.parts(seen, { highlights = { done_seen = "Muted" } })[1].highlight == "Muted")
assert(text(status.parts(seen)) == "◇ finished 0m")
assert(text(status.parts(seen, { style = "attention" })) == "")
assert(text(status.parts({ status = "done" }, { style = "attention" })) == "")
assert(
    text(status.parts({ status = "done", seen = false }, { style = "attention" })) == "◇ finished"
)
assert(text(status.parts(working, { style = "attention" })) == "")
local attention_blocker = status.parts({ status = "blocked" }, { style = "attention" })
assert(
    text(attention_blocker) == "! needs input"
        and attention_blocker[1].highlight == "SessAgentBlocked"
)

local agents = {
    { id = "blocked", status = "blocked", name = "agent" },
    { id = "blocked", status = "blocked", workload_id = "run" },
    { id = "alias", status = "blocked", workload_id = "run" },
    { id = "unseen", status = "done", seen = false },
    { id = "unspecified", status = "done" },
    { id = "seen", status = "done", seen = true },
    { id = "hidden", status = "working", hidden = true, name = "agent" },
    { id = "idle", status = "idle" },
    { id = "missing-status" },
    { status = "blocked", name = "agent" },
}
local original = vim.deepcopy(agents)
assert(vim.deep_equal(status.counts(agents), {
    blocked = 1,
    done = 3,
    unseen_done = 1,
    working = 1,
    idle = 1,
    unknown = 1,
}))
local summary = status.summary(agents, { highlights = { blocked = "Warning" } })
assert(text(summary) == "! 1  ◇ 1  ● 1")
assert(summary[1].state == "blocked" and summary[1].highlight == "Warning")
assert(summary[1].omit_priority == nil and summary[2].omit_priority < summary[3].omit_priority)
assert(text(status.summary(agents, nil, 8)) == "! 1  ◇ 1")
assert(text(status.summary(agents, nil, 7)) == "! 1")
assert(text(status.summary(agents, nil, 1)) == "!")
assert(text(status.summary(agents, nil, 0)) == "")
assert(text(status.summary(agents, { loaded = false })) == "agents: loading")
assert(text(status.summary(nil)) == "agents: loading")
assert(text(status.summary(agents, { stale = true })) == "agents: stale")
assert(text(status.summary({}, { loaded = true })) == "")
assert(text(status.summary({ agents[5], agents[6], agents[8], agents[9] }, {})) == "")
assert(vim.deep_equal(agents, original))
assert(status.summary(agents)[1].highlight == "SessAgentBlocked")

local duplicates = {
    { id = "working", workload_id = "one", status = "working", verified = true },
    { id = "done", workload_id = "one", status = "done", seen = false },
    { id = "blocker", workload_id = "one", status = "blocked" },
    { id = "seen", workload_id = "two", status = "done", seen = true },
    { id = "unseen", workload_id = "two", status = "done", seen = false },
    { id = "unverified", workload_id = "two", status = "blocked", verified = false },
    { id = "working", workload_id = "two", status = "blocked", verified = false },
    { id = "other", status = "working", verified = true },
    { id = "unverified-only", status = "blocked", verified = false },
    { id = "unknown", workload_id = "three", status = "unknown" },
    { id = "idle", workload_id = "three", status = "idle" },
}
local reverse = {}
for i = #duplicates, 1, -1 do
    reverse[#reverse + 1] = duplicates[i]
end
for _, observations in ipairs({ duplicates, reverse }) do
    assert(vim.deep_equal(status.counts(observations), {
        blocked = 1,
        done = 1,
        unseen_done = 1,
        working = 1,
        idle = 1,
        unknown = 0,
    }))
    assert(text(status.summary(observations)) == "! 1  ◇ 1  ● 1")
end
assert(text(status.summary({ duplicates[1], duplicates[2] })) == "◇ 1")

local left = { id = "alias", workload_id = "left", status = "blocked" }
local right = { id = "alias", workload_id = "right", status = "done", seen = false }
local left_owner = { id = "left-owner", workload_id = "left", status = "working" }
local right_owner = { id = "right-owner", workload_id = "right", status = "working" }
assert(text(status.summary({ left, right, left_owner, right_owner })) == "! 1  ● 2")
assert(text(status.summary({ right_owner, left_owner, right, left })) == "! 1  ● 2")

local report = {
    name = "\27[31mcodex\27[0m\n",
    status = "blocked",
    source = "screen",
    target = { bufnr = 9 },
    identity = { command = "PRIVATE argv" },
    matched_rule = { id = "approval" },
    evidence = { "PRIVATE terminal output" },
    integration = { info = "PRIVATE report", fresh = true },
    diagnostics = { "PRIVATE diagnostic" },
}
local lines = status.details(report, {
    session = "my project",
    terminal = "Term 1",
    directory = "~/my project",
    observed_at = "2m ago",
})
assert(vim.deep_equal(lines, {
    "Agent: codex",
    "Session: my project",
    "Terminal: Term 1",
    "Directory: ~/my project",
    "Status: needs input",
    "Evidence: terminal screen estimate",
    "Last observation: 2m ago",
}))
report.source = "integration"
assert(vim.deep_equal(status.details(report), {
    "Agent: codex",
    "Target: buffer 9",
    "Status: needs input",
    "Evidence: verified integration report",
}))
report.integration.fresh = false
assert(vim.deep_equal(status.details(report), {
    "Agent: codex",
    "Target: buffer 9",
    "Status: needs input",
    "Evidence: unavailable",
    "Reason: No current integration report is available",
}))
report.authority = "manual"
assert(vim.tbl_contains(status.details(report), "Evidence: explicit status"))
report.authority = "lifecycle"
for _, source in ipairs({ "terminal-osc", "tmux-program-status", "program" }) do
    report.source = source
    assert(vim.deep_equal(status.details(report), {
        "Agent: codex",
        "Target: buffer 9",
        "Status: needs input",
        "Evidence: native program report",
    }))
end
report.source = "stale"
assert(vim.tbl_contains(status.details(report), "Evidence: retained estimate"))
report.source, report.authority, report.integration.fresh = "integration", "retained", true
assert(vim.deep_equal(status.details(report), {
    "Agent: codex",
    "Target: buffer 9",
    "Status: needs input",
    "Evidence: retained estimate",
    "Reason: No current observation is available",
}))
report.authority, report.integration.released = "lifecycle", true
assert(vim.tbl_contains(status.details(report), "Evidence: unavailable"))
assert(vim.deep_equal(status.details(nil), { "Agent evidence unavailable" }))

for _, case in ipairs({
    { "blocked", "Time waiting" },
    { "working", "Time working" },
    { "done", "Time since completion" },
}) do
    local explanation = { status = case[1] }
    local agent = { status = case[1], state_since = 1001, elapsed_minutes = 5, seen = true }
    local function parts_at(now)
        return status.parts(agent, { attention_now = now })
    end
    assert(#parts_at(nil) == 1 and #parts_at(1000) == 1)
    assert(parts_at(61000)[2].text == " 0m")
    assert(parts_at(61001)[2].text == " 1m")
    local details = status.details(explanation, { agent = agent, attention_now = 181001 })
    assert(vim.tbl_contains(details, case[2] .. ": 3m"))
end

local waiting = { status = "done", seen = false, state_since = 1001 }
for _, enabled in ipairs({ true, false }) do
    local opts = { attention_now = 601001, icons = enabled, highlights = { done = false } }
    local marker = enabled and "◇" or "x"
    local full = marker .. " finished 10m"
    local compact = marker .. " 10m"
    assert(text(status.parts(waiting, opts, 0)) == "")
    assert(text(status.parts(waiting, opts, display.display_width(marker))) == marker)
    assert(text(status.parts(waiting, opts, display.display_width(compact) - 1)) == marker)
    assert(text(status.parts(waiting, opts, display.display_width(compact))) == compact)
    assert(text(status.parts(waiting, opts, display.display_width(full) - 1)) == compact)
    assert(text(status.parts(waiting, opts, display.display_width(full))) == full)
    assert(status.parts(waiting, opts)[1].highlight == nil)
    opts.style = "compact"
    assert(text(status.parts(waiting, opts, 80)) == compact)
    assert(text(status.parts(waiting, opts, display.display_width(compact) - 1)) == marker)
end
-- Picker results use the same fallback with their own identity columns.
local picker = require("telescope._extensions.sess.result_display")
local gutter = display.display_width(icons.for_display({ icons = false }).agent) + 4
for _, boundary in ipairs({
    { 1, "x", nil },
    { 5, "x 10m", " 10m" },
    { 14, "x finished 10m", " 10m" },
}) do
    local render = picker.columns({ { name = "a", agent = waiting } }, {
        icons = false,
        available_width = gutter + boundary[1],
        attention_now = 601001,
    })
    local rendered, age = render(1)
    rendered = type(rendered) == "function" and rendered() or rendered
    assert(rendered:sub(-#boundary[2]) == boundary[2], rendered)
    assert(display.display_width(rendered) <= gutter + boundary[1], rendered)
    assert(age == boundary[3])
end

local unavailable = { status = "unknown", state_since = 1001, elapsed_minutes = 2 }
assert(text(status.parts(unavailable, { attention_now = 601001 })) == "? unknown")
assert(status.age_label(unavailable, 601001) == nil)
assert(text(status.summary({
    { id = "done", workload_id = "one", status = "done", seen = true },
    { id = "working", workload_id = "one", status = "working" },
})) == "● 1")
