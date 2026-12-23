fixture.setup()

local api = require("sess.api")
local state = require("sess.state")
local id = "project"
local session = { id = id, metadata = { name = id } }
state.add_active_session(session)
state.set_current_session(session)

-- Step the fallback event queue by hand so ordering and cancellation don't
-- depend on timers or the installed Neovim having vim.async.
local original_async, original_schedule = vim.async, vim.schedule
local queue = {}
vim.async = false
vim.schedule = function(callback)
    queue[#queue + 1] = callback
end
local function tick()
    assert(#queue > 0)
    table.remove(queue, 1)()
end
local function drain()
    for _ = 1, 50 do
        if #queue == 0 then
            return
        end
        tick()
    end
    error("active snapshot queue did not drain")
end

local normal = { marks = false }
local fresh = { marks = false, cache = false, include_status_epoch = true }
local probes, marks = {}, 0
local status = "working"
local raw_row
local function probe(session_id, epochs)
    probes[#probes + 1] = { session_id, epochs }
    raw_row = { id = "pi", status = status, target = { bufnr = 12 } }
    if epochs then
        raw_row.status_epoch = 3
        raw_row.completion = { revision = 7 }
    end
    return true, nil, { raw_row }, "pi", { "probe diagnostic" }
end
api.agent.snapshot_active = probe
api.session.list_marks = function()
    marks = marks + 1
    return true, nil, { { id = id, mark = "m" } }, { "mark diagnostic" }
end
local function row(snapshot, session_id)
    return snapshot.agents_by_id[session_id or id][1]
end

local picker, notifications
api.active.snapshot_async(function(snapshot)
    picker = snapshot
end, { include_status_epoch = true }) -- This option is only honored with cache=false.
api.active.snapshot_async(
    function(snapshot)
        notifications = snapshot
    end,
    vim.tbl_extend("force", fresh, {
        previous_snapshot = { marks_by_id = { [id] = "@previous" }, marks_loaded = true },
    })
)
drain()
fixture.equal({ { id, true } }, probes)
assert(marks == 1 and picker.marks_by_id[id] == "@m" and picker.marks_loaded)
assert(notifications.marks_by_id[id] == "@previous" and notifications.marks_loaded)
fixture.equal({ "mark diagnostic", "probe diagnostic" }, picker.diagnostics)
fixture.equal({ "probe diagnostic" }, notifications.diagnostics)
assert(row(picker).status_epoch == nil and row(picker).completion == nil)
assert(row(notifications).status_epoch == 3 and row(notifications).completion.revision == 7)
row(picker).target.bufnr = 99
row(notifications).completion.revision = 42
picker.sessions[1].metadata.name = "changed"
assert(row(notifications).target.bufnr == 12 and raw_row.target.bufnr == 12)
assert(raw_row.completion.revision == 7 and notifications.sessions[1].metadata.name == id)
local initial = api.active.initial_snapshot()
assert(row(initial).target.bufnr == 12 and row(initial).completion == nil)

-- No completed-result TTL: a later cache opt-out gets a new observation and
-- never replaces the initial picker's last completed cacheable result.
status = "idle"
api.active.snapshot_async(function(snapshot)
    notifications = snapshot
end, fresh)
drain()
assert(#probes == 2 and row(notifications).status == "idle")
assert(row(api.active.initial_snapshot()).status == "working")

local completed, errors = 0, 0
local function complete()
    completed = completed + 1
end
local function on_error()
    errors = errors + 1
end
local cancel_one =
    api.active.snapshot_async(complete, vim.tbl_extend("force", fresh, { on_error = on_error }))
api.active.snapshot_async(complete, normal)
tick()
tick() -- Both have subscribed, but no probe has run yet.
cancel_one()
drain()
assert(completed == 1 and errors == 0 and #probes == 3)
fixture.equal({ id, false }, probes[3]) -- A canceled listener no longer asks for epochs.

status = "must not publish"
local cancel_first = api.active.snapshot_async(complete, normal)
local cancel_second = api.active.snapshot_async(complete, fresh)
tick()
tick()
cancel_first()
cancel_second()
drain()
assert(completed == 1 and errors == 0 and #probes == 3)
assert(row(api.active.initial_snapshot()).status == "idle")

-- A thrown probe is a stale diagnostic, not a fatal on_error. Each consumer
-- gets its own fallback and a callback failure only reaches its own on_error.
local failures = 0
api.agent.snapshot_active = function()
    failures = failures + 1
    error("injected probe failure")
end
local function previous(status_value)
    return { agents_by_id = { [id] = { { id = "previous", status = status_value } } } }
end
local first_previous, second_previous = previous("first"), previous("second")
api.active.snapshot_async(
    function(snapshot)
        picker = snapshot
        error("injected callback failure")
    end,
    vim.tbl_extend("force", normal, {
        previous_snapshot = first_previous,
        on_error = function(err)
            if tostring(err):find("injected callback failure", 1, true) then
                on_error()
            end
        end,
    })
)
api.active.snapshot_async(function(snapshot)
    notifications = snapshot
end, vim.tbl_extend("force", fresh, { previous_snapshot = second_previous }))
drain()
assert(failures == 1 and errors == 1)
assert(picker.stale_by_id[id] and notifications.agent_membership_uncertain_by_id[id])
assert(picker.diagnostics[1]:find("injected probe failure", 1, true))
assert(row(picker).status == "first" and row(notifications).status == "second")
row(notifications).status = "changed"
assert(row(second_previous).status == "second")

-- A marks exception bails out just that request; its sibling still gets live
-- data without receiving the other consumer's error or fallback.
api.session.list_marks = function()
    error("injected marks exception")
end
api.agent.snapshot_active = probe
status = "done"
api.active.snapshot_async(complete, { on_error = on_error })
api.active.snapshot_async(complete, fresh)
drain()
assert(completed == 2 and errors == 2 and #probes == 4)

-- Switch during the first probe. Neither consumer can query the remaining
-- old row or publish stale data, and they share their restarted probe too.
local old = { id = "old", metadata = { name = "old" } }
local other = { id = "new", metadata = { name = "new" } }
state.add_active_session(old)
api.agent.snapshot_active = function(session_id, epochs)
    if session_id == id then
        state.remove_active_session(id)
        state.remove_active_session(old.id)
        state.add_active_session(other)
        state.set_current_session(other)
    end
    return probe(session_id, epochs)
end
picker, notifications = nil, nil
api.active.snapshot_async(function(snapshot)
    picker = snapshot
end, normal)
api.active.snapshot_async(function(snapshot)
    notifications = snapshot
end, fresh)
drain()
assert(#probes == 6)
fixture.equal({ id, true }, probes[5])
fixture.equal({ other.id, true }, probes[6])
for _, snapshot in ipairs({ assert(picker), assert(notifications) }) do
    assert(#snapshot.sessions == 1 and snapshot.current_id == other.id)
    assert(snapshot.generation == state.get_active_generation())
    assert(snapshot.agents_by_id[id] == nil and row(snapshot, other.id).status == status)
end

-- Cancelling after the probe but before delivery must not publish or seed the
-- picker cache. A new caller cannot join the now-completed probe either.
local probes_before = #probes
local abandoned, next_snapshot
status = "abandoned"
local cancel_delivery = api.active.snapshot_async(function(snapshot)
    abandoned = snapshot
end, normal)
tick() -- Subscribe.
tick() -- Finish the raw probe and queue delivery.
cancel_delivery()
status = "new observation"
api.active.snapshot_async(function(snapshot)
    next_snapshot = snapshot
end, fresh)
drain()
assert(abandoned == nil and #probes == probes_before + 2)
assert(row(next_snapshot, other.id).status == "new observation")
assert(row(api.active.initial_snapshot(), other.id).status == "done")

vim.async, vim.schedule = original_async, original_schedule

if original_async then
    local release, started, closed = nil, 0, 0
    local freeze_observation = false
    api.agent.snapshot_active = function(session_id, epochs)
        started = started + 1
        local sampled = freeze_observation and vim.F.pack_len(probe(session_id, epochs))
        if started % 2 == 1 then
            original_async.await(function(done)
                release = done
                return {
                    close = function(_, on_close)
                        closed = closed + 1
                        on_close()
                    end,
                }
            end)
        end
        if sampled then
            return vim.F.unpack_len(sampled)
        end
        return probe(session_id, epochs)
    end

    local cancel_running = api.active.snapshot_async(complete, normal)
    local cancel_peer = api.active.snapshot_async(complete, normal)
    assert(vim.wait(1000, function()
        return release ~= nil
    end))
    cancel_running()
    assert(closed == 0)
    -- This cache opt-out arrived after sampling began: it must not join the
    -- older observation, even though the other subscriber is still pending.
    api.active.snapshot_async(complete, fresh)
    assert(vim.wait(1000, function()
        return completed == 3
    end))
    assert(started == 2 and closed == 0)
    release()
    assert(vim.wait(1000, function()
        return completed == 4
    end))
    cancel_peer()

    release = nil
    local closed_before, probes_before = closed, #probes
    local cancel_a = api.active.snapshot_async(complete, fresh)
    local cancel_b = api.active.snapshot_async(complete, normal)
    assert(vim.wait(1000, function()
        return release ~= nil
    end))
    cancel_a()
    assert(closed == closed_before)
    cancel_b()
    assert(vim.wait(1000, function()
        return closed == closed_before + 1
    end))
    api.active.snapshot_async(complete, fresh)
    assert(vim.wait(1000, function()
        return completed == 5
    end))
    assert(started == 4 and #probes == probes_before + 1)

    -- A late sidebar subscriber needs targets captured with its own observation.
    -- An ordinary late subscriber still shares the suspended probe.
    release = nil
    freeze_observation = true
    status = "shared observation"
    local first, peer, sidebar_snapshot, sidebar_targets, captured_at
    api.active.snapshot_async(function(snapshot)
        first = snapshot
    end, normal)
    assert(vim.wait(1000, function()
        return release ~= nil
    end))
    status = "with captured targets"
    api.active.snapshot_async(function(snapshot, captured_targets)
        sidebar_snapshot, sidebar_targets = snapshot, captured_targets
    end, {
        marks = false,
        capture_current_agent_targets = function()
            captured_at = started
            return { [12] = "terminal" }
        end,
    })
    api.active.snapshot_async(function(snapshot)
        peer = snapshot
    end, normal)
    assert(vim.wait(1000, function()
        return sidebar_snapshot ~= nil
    end))
    assert(first == nil and peer == nil and started == 6 and captured_at == 5)
    fixture.equal({ [12] = "terminal" }, sidebar_targets)
    fixture.equal("with captured targets", row(sidebar_snapshot, other.id).status)
    fixture.equal("with captured targets", row(api.active.initial_snapshot(), other.id).status)
    release()
    assert(vim.wait(1000, function()
        return first and peer
    end))
    assert(started == 6)
    for _, snapshot in ipairs({ first, peer }) do
        fixture.equal("shared observation", row(snapshot, other.id).status)
    end
    fixture.equal("with captured targets", row(api.active.initial_snapshot(), other.id).status)
end
