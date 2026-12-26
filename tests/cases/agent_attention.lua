local attention = require("sess.agent.attention")
local equal = fixture.equal
local time = 10
local reducer = attention.new({
    clock = function()
        return time
    end,
})

local function observe(state, opts)
    opts = opts or {}
    opts.state = state
    opts.alias = opts.alias or 1
    opts.source = opts.source or "screen"
    return reducer.observe("verified-run", opts)
end

local baseline, notice = observe("blocked", { focused = true })
equal("verified-run", baseline.attention_key)
assert(baseline.attention_token)
assert(reducer.query("verified-run").eligible)
assert(not reducer.query("verified-run").notify)
equal(nil, baseline.state_since)
equal(nil, baseline.seen)
equal(nil, notice)
assert(not reducer.mark_seen("verified-run", baseline.attention_token))

local working = observe("working")
equal(10, working.state_since)
assert(not reducer.query("verified-run", baseline.attention_token))
time = 30
local blocked
blocked, notice = observe("blocked")
equal(30, blocked.state_since)
equal(blocked.attention_token, notice)
assert(reducer.query("verified-run", notice).notify)
local duplicate, duplicate_notice = observe("blocked", { alias = 2, focused = true })
equal(blocked, duplicate)
equal(nil, duplicate_notice)
assert(reducer.query("verified-run", notice).eligible)
assert(not reducer.query("verified-run", notice).notify)

-- Invalid observations do not create or replace accepted state. Returning
-- to a confirmed snapshot makes the same occurrence available, not replayed.
for _, invalid in ipairs({ { stale = true }, { ambiguous = true } }) do
    local projection, invalid_notice = observe("done", invalid)
    equal(nil, projection.seen)
    equal(nil, projection.attention_token)
    equal(nil, invalid_notice)
    assert(not reducer.query("verified-run").eligible)
    assert(not reducer.query("verified-run", notice))
end
local recovered, recovered_notice = observe("blocked")
equal(blocked, recovered)
equal(nil, recovered_notice)

observe("working")
time = 50
local done, done_notice = observe("done", { alias = 2 })
equal(false, done.seen)
equal(50, done.state_since)
equal(done.attention_token, done_notice)
assert(reducer.query("verified-run", done_notice).notify)
time = 70
local seen, seen_notice = observe("done", { focused = true })
equal(true, seen.seen)
equal(done.state_since, seen.state_since)
equal(done_notice, seen.attention_token)
equal(nil, seen_notice)
assert(not reducer.query("verified-run", done_notice).eligible)

-- A second completion cannot be marked by an old selection. Marking it
-- seen does not replace the state, token, or transition time.
observe("working")
time = 65
local newer, newer_notice = observe("done")
equal(70, newer.state_since)
assert(newer_notice and newer_notice ~= done_notice)
assert(not reducer.mark_seen("verified-run", done_notice))
assert(not reducer.mark_seen("verified-run"))
assert(reducer.mark_seen("verified-run", newer_notice))
local acknowledged = reducer.query("verified-run", newer_notice)
equal("done", acknowledged.state)
equal(true, acknowledged.seen)
equal(70, acknowledged.state_since)
assert(not acknowledged.notify)

observe("working")
local focused, focused_notice = observe("done", { focused = true })
equal(true, focused.seen)
equal(nil, focused_notice)
assert(not reducer.query("verified-run", focused.attention_token).notify)
observe("idle")
local quiet, quiet_notice = observe("unknown")
equal(nil, quiet.seen)
equal(nil, quiet_notice)
assert(not reducer.query("verified-run").eligible)

-- A source reset discards the old occurrence and baselines even a fresh done.
local reset, reset_notice = observe("done", { source = "native", revision = 2 })
equal(true, reset.seen)
equal(nil, reset.state_since)
equal(nil, reset_notice)
assert(not reducer.mark_seen("verified-run", focused.attention_token))
local newer_revision, revision_notice = observe("done", { source = "native", revision = 3 })
assert(revision_notice and revision_notice ~= reset.attention_token)
equal(false, newer_revision.seen)
local old_revision, old_notice =
    observe("done", { source = "native", revision = 2, focused = true })
equal(newer_revision, old_revision)
equal(nil, old_notice)
assert(reducer.query("verified-run", revision_notice).notify)
local current_revision, current_notice = observe("done", { source = "native", revision = 3 })
equal(newer_revision, current_revision)
equal(nil, current_notice)

-- A native revision alone never creates done. A revision already present
-- at baseline must not replay once the blocker clears; a later masked
-- revision can count once it is actually observed as done.
local function native(state, revision)
    return observe(state, { source = "native-after-clear", revision = revision })
end
local masked, masked_notice = native("blocked", 10)
equal(nil, masked.state_since)
equal(nil, masked_notice)
local exposed, exposed_notice = native("done", 10)
equal(true, exposed.seen)
equal(nil, exposed.state_since)
equal(nil, exposed_notice)
local new_masked, blocker_notice = native("blocked", 11)
equal(new_masked.attention_token, blocker_notice)
equal("blocked", reducer.query("verified-run", blocker_notice).state)
equal(nil, new_masked.seen)
time = 100
local latest, latest_notice = native("done", 11)
equal(false, latest.seen)
equal(100, latest.state_since)
equal(latest.attention_token, latest_notice)
time = 120
native("blocked", 11)
assert(not reducer.query("verified-run", latest_notice))
assert(not reducer.mark_seen("verified-run", latest_notice))
time = 140
local resurfaced, resurfaced_notice = native("done", 11)
equal(false, resurfaced.seen)
equal(100, resurfaced.state_since)
equal(nil, resurfaced_notice)
assert(resurfaced.attention_token ~= latest_notice)
assert(not reducer.query("verified-run", latest_notice))
assert(not reducer.mark_seen("verified-run", latest_notice))
local restored = reducer.query("verified-run", resurfaced.attention_token)
assert(restored.eligible and not restored.notify)
assert(reducer.mark_seen("verified-run", resurfaced.attention_token))
native("blocked", 11)
local seen_again, seen_again_notice = native("done", 11)
equal(true, seen_again.seen)
equal(100, seen_again.state_since)
equal(nil, seen_again_notice)
assert(not reducer.query("verified-run", resurfaced.attention_token))

-- A replacement view detaches from its old run but leaves the duplicate
-- alone. Retiring the last alias erases history and invalidates its tokens.
local replacement, replacement_notice = reducer.observe("replacement-run", {
    alias = 1,
    source = "native-after-clear",
    state = "done",
    revision = 11,
})
equal(true, replacement.seen)
equal(nil, replacement.state_since)
equal(nil, replacement_notice)
local late = observe("done", { stale = true })
equal(nil, late)
assert(reducer.query("replacement-run", replacement.attention_token))
assert(reducer.query("verified-run", seen_again.attention_token))
reducer.retire_alias(2)
assert(not reducer.query("verified-run"))
reducer.retire("replacement-run")
assert(not reducer.mark_seen("replacement-run", replacement.attention_token))
assert(attention.default ~= reducer)
