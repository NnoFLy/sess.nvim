local api = require("sess.api")
local notify = require("sess.ui.notifications")
local attention = require("sess.agent.attention")

fixture.equal(
    { enabled = true, done = true, blocked = false, refresh_interval = 1000 },
    api.opts.get().notifications
)
fixture.equal("a", api.opts.get().sidebar.keymaps.acknowledge)
local interval_error = "notifications.refresh_interval must be a positive integer below 2^53"
for _, example in ipairs({
    { false, "notifications must be a table" },
    { { other = true }, "unknown notifications option: other" },
    { { enabled = "yes" }, "notifications.enabled must be boolean" },
    { { done = 1 }, "notifications.done must be boolean" },
    { { blocked = "no" }, "notifications.blocked must be boolean" },
    { { refresh_interval = 0 }, interval_error },
    { { refresh_interval = 1.5 }, interval_error },
    { { refresh_interval = 2 ^ 53 }, interval_error },
}) do
    local ok, err = api.opts.setup({ notifications = example[1] })
    assert(not ok)
    fixture.equal(example[2], err)
end

local time, timers, interval = 0, {}, 100
local function schedule(delay, repeat_ms, callback)
    local timer = { at = time + delay, repeat_ms = repeat_ms, callback = callback }
    timers[timer] = true
    return function()
        timers[timer] = nil
    end
end

local function advance(ms)
    local target = time + ms
    while true do
        local next_timer
        for timer in pairs(timers) do
            if timer.at <= target and (not next_timer or timer.at < next_timer.at) then
                next_timer = timer
            end
        end
        if not next_timer then
            break
        end
        time = next_timer.at
        if next_timer.repeat_ms > 0 then
            next_timer.at = time + next_timer.repeat_ms
        else
            timers[next_timer] = nil
        end
        next_timer.callback()
    end
    time = target
end

local original_query = attention.default.query
local original_active = api.state.active
local original_snapshot_async = api.active.snapshot_async
local reducer = attention.new({
    clock = function()
        return time
    end,
})
attention.default.query = reducer.query
local setup = notify.setup
notify.setup = function(group, opts)
    return setup(group, opts, schedule)
end

assert(api.opts.setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    sidebar = { enabled = false },
    tabline = { enabled = false },
    notifications = { refresh_interval = interval },
}))
local opts = api.opts.get()
local function configure()
    require("sess.autocmd").setup(opts)
    vim.api.nvim_exec_autocmds("VimEnter", { group = "SessNvimInternal" })
    local ready = false
    vim.schedule(function()
        ready = true
    end)
    assert(vim.wait(100, function()
        return ready
    end))
    advance(0)
end

local messages, fail_delivery = {}, false
vim.notify = function(message, level, config)
    if config and config.title == "sess.nvim" then
        messages[#messages + 1] = { message, level }
        if fail_delivery then
            error("delivery unavailable")
        end
    end
end
local attached = false
vim.api.nvim_list_uis = function()
    return attached and { {} } or {}
end
local function set_ui(value)
    attached = value
    vim.api.nvim_exec_autocmds(value and "UIEnter" or "UILeave", {})
    advance(0)
end

local backend = { id = "backend", metadata = { name = "backend" } }
local frontend = { id = "frontend", metadata = { name = "frontend" } }
local runs = { a = { name = "codex" }, b = { name = "Pi" }, c = { name = "Claude" } }
local function observe(key, status, focus, revision)
    local run = runs[key]
    local projection = reducer.observe(key, {
        state = status,
        source = "stable-source",
        focused = focus,
        revision = revision,
    })
    run.projection = projection
    return projection and projection.attention_token
end
local hide_a = false
local function row(key)
    if key == "a" and hide_a then
        return {}
    end
    local run = runs[key]
    return vim.tbl_extend("force", { name = run.name, target = run.target }, run.projection or {})
end

local raw_status = "working"
local function snapshot()
    return {
        sessions = { backend, frontend },
        agents_by_id = {
            backend = {
                row("a"),
                row("b"),
                row("c"),
                {
                    name = "manual",
                    source = "integration",
                    authority = "manual",
                    status = raw_status,
                },
                { name = "report", source = "integration", status = raw_status },
                { name = "unverified", source = "fallback", status = raw_status },
            },
            frontend = { row("a"), row("b") },
        },
    }
end

local calls, cancelled, held, hold = 0, 0, nil, false
api.state.active = function()
    return { backend, frontend }
end
api.active.snapshot_async = function(callback, options)
    assert(options.marks == false and options.cache == false)
    calls = calls + 1
    if hold then
        held = callback
        return function()
            cancelled = cancelled + 1
        end
    end
    callback(snapshot())
end

local info, warn = vim.log.levels.INFO, vim.log.levels.WARN
local finished = { "Pi · backend · finished", info }
local blocked = { "codex · backend · needs input", warn }
observe("a", "working")
observe("a", "blocked") -- an event from before the monitor started
observe("b", "working")
observe("b", "done", false, 1)
observe("c", "working")
configure()
fixture.equal(0, calls)
set_ui(true)
assert(not require("sess.ui.sidebar").is_open())
advance(500)
fixture.equal({}, messages, "no replay on startup or repeated polls")

observe("a", "working")
observe("b", "working")
advance(interval)
observe("a", "blocked")
observe("b", "done", false, 2)
raw_status = "done"
advance(interval + 249)
fixture.equal({}, messages)
local before = calls
advance(1)
fixture.equal(before, calls, "delivery must not discover terminals")
fixture.equal(
    { finished },
    messages,
    "defaults allow only completion notices, with no raw fallback"
)
advance(500)
fixture.equal({ finished }, messages, "the aliases and repeat polls must not duplicate a notice")

opts.notifications.blocked = true
configure()
observe("a", "working")
observe("b", "working")
advance(interval)
observe("b", "done", false, 3) -- finish observed before blockers
advance(interval)
observe("a", "blocked")
raw_status = "blocked"
advance(interval)
local win = vim.api.nvim_get_current_win()
local tab = vim.api.nvim_get_current_tabpage()
local original = vim.api.nvim_get_current_buf()
vim.api.nvim_tabpage_set_var(tab, "sess_tab_name", "Build\n\27]0;SECRET\7Tab")
runs.c.target = { winid = win, bufnr = original }
observe("c", "blocked")
advance(interval + 49)
fixture.equal({ finished }, messages)
advance(1)
fixture.equal({
    finished,
    {
        "Agents need input\n- Claude · backend · Build Tab · needs input\n- codex · backend · needs input",
        warn,
    },
    finished,
}, messages, "burst closes on its first deadline, with blockers before completion")

messages = {}
observe("a", "working")
observe("b", "working")
observe("c", "working")
advance(interval)
observe("a", "blocked")
local token = observe("b", "done", false, 4)
observe("c", "blocked")
advance(3 * interval - 1) -- after the last poll before the burst deadline
before = calls
observe("a", "blocked", true)
assert(reducer.mark_seen("b", token))
reducer.retire("c")
advance(1)
fixture.equal(before, calls)
fixture.equal({}, messages, "focus, acknowledgement and retirement invalidate queued events")
observe("a", "blocked", false)
advance(400)
fixture.equal({}, messages, "leaving a visited blocker does not make it a new event")

observe("b", "working")
observe("b", "done", true, 5)
advance(400)
fixture.equal({}, messages, "completion on a focused live workload is silent")
observe("b", "working")
token = observe("b", "done", false, 6)
fail_delivery = true
advance(400)
fixture.equal({ finished }, messages)
assert(reducer.query("b", token).seen == false and reducer.query("b", token).notify)
advance(400)
fixture.equal({ finished }, messages, "a failed delivery must not cause another attempt")
fail_delivery = false

-- Two distinct finishes survive one burst, even if a snapshot initially
-- carries an obsolete token from one run. Repeated polls and aliases are
-- duplicates, not additional lines; delivery leaves both results unseen.
local earlier_messages = messages
messages = {}
observe("a", "working")
observe("c", "working")
advance(interval) -- seed c again after its retirement above
observe("a", "done", false, 1)
local outdated = runs.a.projection
observe("a", "working")
local a_token = observe("a", "done", false, 2)
local latest_a = runs.a.projection
local c_token = observe("c", "done", false, 1)
runs.a.projection = outdated
advance(interval)
runs.a.projection = latest_a
advance(interval + 150)
local expected = {
    {
        "Agents finished\n- Claude · backend · Build Tab · finished\n- codex · backend · finished",
        info,
    },
}
fixture.equal(expected, messages)
for key, occurrence in pairs({ a = a_token, c = c_token }) do
    local current = assert(reducer.query(key, occurrence))
    assert(current.seen == false and current.eligible)
end
runs.a.projection = outdated
advance(400)
runs.a.projection = latest_a
advance(400)
fixture.equal(expected, messages, "an old snapshot and recovery cannot replay either finish")

-- A result that becomes stale after enqueue cannot leak out of the burst.
observe("a", "working")
local stale_token = observe("a", "done", false, 3)
advance(interval)
reducer.observe("a", { state = "done", source = "stable-source", stale = true })
advance(250)
fixture.equal(expected, messages, "the queued occurrence is suppressed while stale")
fixture.equal(stale_token, observe("a", "done", false, 3))
advance(400)
fixture.equal(expected, messages, "recovering the same occurrence does not replay a notice")
messages = earlier_messages

observe("a", "working")
observe("a", "blocked")
advance(interval)
hold = true
advance(interval)
assert(held)
local late = held
before = calls
advance(20)
fixture.equal(before, calls)
set_ui(false)
fixture.equal(1, cancelled)
assert(next(timers) == nil)
advance(400)
fixture.equal({ finished }, messages, "detaching cancels a queued blocker")
held = nil
set_ui(true)
assert(held and late ~= held)
late(snapshot())
advance(400)
fixture.equal(before + 1, calls, "old callbacks cannot complete a new request")
local reply = held
hold, hide_a = false, true
reply(snapshot())
advance(interval)
hide_a = false
advance(400)
fixture.equal(
    { finished },
    messages,
    "reconnecting must not replay runs absent from the first snapshot"
)

opts.notifications.done = false
configure()
observe("a", "working")
observe("a", "blocked")
observe("b", "working")
observe("b", "done", false, 7)
advance(400)
fixture.equal(
    { finished, blocked },
    messages,
    "turning off finish notices does not disable blockers"
)

observe("a", "working")
observe("a", "blocked")
advance(interval)
hold = true
advance(interval)
vim.api.nvim_exec_autocmds("VimLeavePre", { group = "SessNvimInternal" })
fixture.equal(2, cancelled)
assert(next(timers) == nil)
held(snapshot())
advance(400)
fixture.equal(
    { finished, blocked },
    messages,
    "stopping cancels the queued blocker and in-flight request"
)

opts.notifications.enabled = false
configure()
before = calls
advance(400)
fixture.equal(before, calls)
assert(next(timers) == nil)
opts.notifications.enabled, opts.notifications.blocked = true, false
configure()
advance(400)
fixture.equal(before, calls)
assert(next(timers) == nil)

-- Keep an end-to-end check of the registration compatibility change: raw
-- status and target are still projected by the real active-session snapshot.
attention.default.query = original_query
api.state.active = original_active
local _, _, session = api.session.create(fixture.directory("registered"))
assert(api.session.load(session))
assert(api.agent.register(session.id, {
    id = "manual",
    name = "Manual status",
    bufnr = vim.api.nvim_create_buf(false, true),
    status = "working",
}))
local completed = 0
api.active.snapshot_async = function(callback, options)
    return original_snapshot_async(function(result)
        callback(result)
        completed = completed + 1
    end, options)
end
local function wait_for_scan(expected)
    assert(vim.wait(100, function()
        return completed == expected
    end))
end
messages = {}
opts.notifications.done, opts.notifications.blocked = true, true
configure()
wait_for_scan(1)
for i, status in ipairs({ "done", "blocked" }) do
    assert(api.agent.update(session.id, "manual", { status = status }))
    advance(interval)
    wait_for_scan(i + 1)
end
advance(250)
fixture.equal({}, messages, "registered statuses without verified attention never notify")
