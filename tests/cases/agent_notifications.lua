local api = require("sess.api")

fixture.equal(
    { enabled = true, done = true, blocked = true, refresh_interval = 1000 },
    api.opts.get().notifications
)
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

local interval = 10
assert(api.opts.setup({
    store_path = fixture.root .. "/store",
    smart_auto_load = "none",
    auto_save = false,
    sidebar = { enabled = false },
    tabline = { enabled = false },
    notifications = { refresh_interval = interval },
}))
fixture.equal(
    { enabled = true, done = true, blocked = true, refresh_interval = interval },
    api.opts.get().notifications
)

local messages = {}
vim.notify = function(message, level, opts)
    if opts and opts.title == "sess.nvim" then
        messages[#messages + 1] = { message, level }
    end
end

local attached = false
vim.api.nvim_list_uis = function()
    return attached and { {} } or {}
end

local active = api.active
local snapshot_async = active.snapshot_async
local started, completed, cancelled = 0, 0, 0
local held_callback
local hold = false
active.snapshot_async = function(callback, opts)
    assert(opts.marks == false and opts.cache == false and opts.include_status_epoch == true)
    started = started + 1
    if hold then
        held_callback = callback
        return function()
            cancelled = cancelled + 1
        end
    end
    return snapshot_async(function(snapshot)
        callback(snapshot)
        completed = completed + 1
    end, opts)
end

local function scan()
    local expected = completed + 1
    assert(vim.wait(1000, function()
        return completed >= expected
    end, 2))
end

local function set_ui(value)
    attached = value
    vim.api.nvim_exec_autocmds(value and "UIEnter" or "UILeave", {})
end

local function startup()
    vim.api.nvim_exec_autocmds("VimEnter", { group = "SessNvimInternal" })
end

local _, _, background = api.session.create(fixture.directory("background"))
local _, _, current = api.session.create(fixture.directory("current"))
assert(api.session.load(background))
local buf = vim.api.nvim_create_buf(false, true)
assert(
    api.agent.register(
        background.id,
        { id = "build", name = "Build", status = "blocked", bufnr = buf }
    )
)
assert(api.session.load(current))
assert(api.state.current().id == current.id and vim.api.nvim_buf_is_valid(buf))
startup()

local picker_snapshot
snapshot_async(function(snapshot)
    picker_snapshot = snapshot
end, { marks = false })
assert(vim.wait(1000, function()
    return picker_snapshot ~= nil
end, 2))
assert(started == 0)
set_ui(true)
scan()
fixture.equal({}, messages)
assert(not require("sess.ui.sidebar").is_open())

local function update(status)
    assert(api.agent.update(background.id, "build", { status = status }))
    scan()
end

local info, warn = vim.log.levels.INFO, vim.log.levels.WARN
local finished, blocked =
    { "Build finished in background", info }, { "Build needs input in background", warn }
update("working")
update("done")
scan()
update("unknown")
update("done")
fixture.equal({ finished }, messages)
assert(active.initial_snapshot().agents_by_id[background.id][1].status == "blocked")

local snapshot_active = api.agent.snapshot_active
local uncertain, probe_failed = false, false
api.agent.snapshot_active = function(id)
    local ok, err, agents, focused, diagnostics = snapshot_active(id)
    if id == background.id then
        if uncertain then
            return true, nil, {}, nil, {}, true
        end
        if probe_failed then
            agents[1].probe_failed, agents[1].stale = true, true
        end
    end
    return ok, err, agents, focused, diagnostics
end

uncertain = true
scan()
uncertain = false
probe_failed = true
update("blocked")
fixture.equal({ finished }, messages)
probe_failed = false
scan()
fixture.equal({ finished, blocked }, messages)
api.agent.snapshot_active = snapshot_active

assert(api.agent.unregister(background.id, "build"))
scan()
assert(
    api.agent.register(
        background.id,
        { id = "build", name = "Build", status = "done", bufnr = buf }
    )
)
scan()
fixture.equal({ finished, blocked }, messages)

local opts = api.opts.get()
local function configure()
    require("sess.autocmd").setup(opts)
    startup()
end

opts.notifications.done = false
configure()
scan()
update("working")
update("done")
update("blocked")
fixture.equal({ finished, blocked, blocked }, messages)

opts.notifications.done = true
opts.notifications.blocked = false
configure()
scan()
update("working")
update("blocked")
update("done")
fixture.equal({ finished, blocked, blocked, finished }, messages)

hold = true
assert(vim.wait(1000, function()
    return held_callback ~= nil
end, 2))
local before = started
vim.wait(interval * 4, function()
    return started ~= before
end, 2)
fixture.equal(before, started)
set_ui(false)
assert(vim.wait(1000, function()
    return cancelled == 1
end, 2))
local late = held_callback
held_callback = nil
set_ui(true)
assert(vim.wait(1000, function()
    return held_callback ~= nil
end, 2))
late(picker_snapshot)

vim.api.nvim_exec_autocmds("VimLeavePre", { group = "SessNvimInternal" })
fixture.equal(2, cancelled)
held_callback(picker_snapshot)
fixture.equal({ finished, blocked, blocked, finished }, messages)

opts.notifications.enabled = false
configure()
before = started
vim.wait(interval * 4, function()
    return started ~= before
end, 2)
fixture.equal(before, started)

opts.notifications = { enabled = true, done = false, blocked = false, refresh_interval = interval }
configure()
vim.wait(interval * 4, function()
    return started ~= before
end, 2)
fixture.equal(before, started)

hold = false
messages = {}
opts.notifications.done = true
opts.notifications.blocked = true
local agents = {
    { background.id, "build", "Build", "blocked" },
    { background.id, "lint", "Lint", "done" },
    { current.id, "review", "Review", "blocked" },
    { current.id, "tests", "Tests", "done" },
}
assert(api.agent.update(background.id, "build", { status = "working" }))
for index = 2, #agents do
    local agent = agents[index]
    assert(api.agent.register(agent[1], {
        id = agent[2],
        name = agent[3],
        status = "working",
        bufnr = vim.api.nvim_create_buf(false, true),
    }))
end
configure()
scan()
fixture.equal({}, messages)
for _, agent in ipairs(agents) do
    assert(api.agent.update(agent[1], agent[2], { status = agent[4] }))
end
scan()
scan()
fixture.equal(2, #messages)
for index, expected in ipairs({
    { warn, "Agents need input", { "- Build (background)", "- Review (current)" } },
    { info, "Agents finished", { "- Lint (background)", "- Tests (current)" } },
}) do
    local lines = vim.split(messages[index][1], "\n", { plain = true })
    fixture.equal(expected[1], messages[index][2])
    fixture.equal(expected[2], table.remove(lines, 1))
    table.sort(lines)
    fixture.equal(expected[3], lines)
end

messages = {}
local sample = { source = "fallback", authority = "none", status = "blocked", status_epoch = 1 }
api.agent.snapshot_active = function(id, include_status_epoch)
    local ok, err, rows, focused, diagnostics = snapshot_active(id, include_status_epoch)
    if id == background.id then
        rows[1] = vim.tbl_extend("force", rows[1], sample)
    end
    return ok, err, rows, focused, diagnostics
end
scan()
sample.source, sample.authority, sample.status = "terminal-osc", "lifecycle", "done"
scan()
fixture.equal({}, messages)
sample.status = "working"
scan()
sample.status = "idle"
scan()
sample.status, sample.probe_failed = "done", true
scan()
sample.status_epoch, sample.probe_failed = 2, nil
scan()
fixture.equal({}, messages)
sample.status = "working"
scan()
sample.status = "done"
scan()
fixture.equal({ finished }, messages)
