fixture.setup()
local attention = require("sess.agent.attention")
local discovery = require("sess.agent.discovery")
local now, revision, run, generation = 10, 0, "first", "server|pane-owner"
local state, source, unavailable, title_only
local tracker = attention.new({
    clock = function()
        return now
    end,
})
local events = {}
local away = vim.api.nvim_get_current_buf()
local first = vim.api.nvim_create_buf(true, false)
local second = vim.api.nvim_create_buf(true, false)
vim.api.nvim_open_term(first, {})
vim.api.nvim_open_term(second, {})
local detector = discovery.new({
    attention = tracker,
    on_attention = function(key, token)
        events[#events + 1] = { key, token }
    end,
    process = {
        tree_agent = function()
            return "fixture"
        end,
        foreground_agent = function()
            return "fixture", run
        end,
        generation = function(pid)
            return pid == 10 and "server" or "pane-owner"
        end,
    },
    terminal = {
        job_id = function(buf)
            return buf
        end,
        name = function()
            return "tmux"
        end,
        job_alive = function()
            return true
        end,
        workload = function(buf)
            return { server = 10, pid = 20, pane = "%1", flag = "-S", endpoint = tostring(buf) }
        end,
        pane_sample = function()
            if not unavailable then
                return {
                    revision = revision,
                    generation = generation,
                    verified_generation = generation,
                }
            end
        end,
        pane_snapshot = function(buf)
            return { bufnr = buf, complete = true, changedtick = revision }
        end,
    },
    status = {
        observe = function()
            return {
                state = state,
                source = source,
                rule_region = title_only and "osc_title" or "current_prompt",
                rule_priority = 100,
            }
        end,
    },
})

local function inspect(buf)
    return assert(detector.explain(buf, nil, { cache = false })).observation
end
local function screen(new_state, time)
    revision = revision + 1
    state, source, now = new_state, "screen", time
end

screen("done", 10)
local baseline = inspect(first)
assert(baseline.seen == true and not baseline.state_since and #events == 0)
fixture.equal(baseline.attention_token, inspect(second).attention_token)

screen("working", 20)
local work = inspect(first)
fixture.equal(20, work.state_since)
now = 25
fixture.equal(work.state_since, inspect(second).state_since)

screen("idle", 31) -- Verified work-to-quiet transition from the other client.
local done = inspect(second)
fixture.equal("done", done.state)
fixture.equal(false, done.seen)
fixture.equal(31, done.state_since)
fixture.equal(done.attention_token, inspect(first).attention_token)
fixture.equal({ { done.attention_key, done.attention_token } }, events)

-- A high-confidence blocker can override an integration report for this
-- view, but it does not become an observation of the pane's shared lane.
screen("blocked", 32)
local overridden = assert(detector.explain(first, nil, {
    cache = false,
    integration = { source = "fixture", seq = 1, status = "working" },
})).observation
assert(overridden.source == "screen" and overridden.state == "blocked")
assert(not overridden.attention_key and not overridden.attention_token)
local unaffected = assert(tracker.query(done.attention_key, done.attention_token))
fixture.equal("done", unaffected.state)
fixture.equal(31, unaffected.state_since)
fixture.equal(false, unaffected.seen)
fixture.equal(1, #events)
screen("idle", 33)
fixture.equal(done.attention_token, inspect(first).attention_token)

unavailable = true
local stale = inspect(first)
assert(stale.stale and stale.seen == true and not stale.attention_token)
assert(not tracker.query(done.attention_key, done.attention_token))
unavailable = false
-- The usable alias recovers the same completion, not a new event.
fixture.equal(done.attention_token, inspect(second).attention_token)
fixture.equal(1, #events)

vim.api.nvim_set_current_buf(first)
local focused = inspect(second)
fixture.equal("idle", focused.state)
local read = assert(tracker.query(done.attention_key, done.attention_token))
assert(read.seen and read.focused and not read.notify)
vim.api.nvim_exec_autocmds("FocusLost", {})
detector.visit(first)
assert(not tracker.query(done.attention_key, done.attention_token).focused)
vim.api.nvim_exec_autocmds("FocusGained", {})

screen("working", 40)
inspect(second)
screen("blocked", 50)
local blocked = inspect(second)
local focused_blocker = assert(tracker.query(blocked.attention_key, blocked.attention_token))
assert(focused_blocker.eligible and focused_blocker.focused and not focused_blocker.notify)
fixture.equal(1, #events)
vim.api.nvim_set_current_buf(away)
detector.visit(away)

screen("working", 52)
inspect(first)
screen("blocked", 53)
local pending = inspect(first)
assert(tracker.query(pending.attention_key, pending.attention_token).notify)
vim.api.nvim_set_current_buf(second)
detector.visit(second) -- Focus suppresses a queued blocker without another status probe.
assert(not tracker.query(pending.attention_key, pending.attention_token).notify)
assert(tracker.query(pending.attention_key, pending.attention_token).eligible)
vim.api.nvim_set_current_buf(away)
detector.visit(away)

screen("working", 60)
inspect(first)
screen("idle", 70)
source = "fallback"
local fallback = inspect(second)
assert(not fallback.attention_token and #events == 2)
screen("done", 80)
title_only = true
local hint = inspect(first)
assert(hint.seen == true and not hint.attention_token and #events == 2)
title_only = false

run = "replacement"
screen("done", 90)
local replacement = inspect(second)
assert(replacement.seen == true and not replacement.state_since)
assert(replacement.attention_key ~= done.attention_key)
assert(not tracker.query(done.attention_key), "a replacement foreground retires every alias")
fixture.equal(2, #events)
