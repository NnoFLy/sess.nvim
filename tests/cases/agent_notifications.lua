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

-- Exercise discovery and the notification poller together. A skipped redraw
-- and a visible approval must not turn a Pi editor redraw into completion.
do
    messages = {}
    opts.notifications.blocked = false
    configure()
    local previous_win = vim.api.nvim_get_current_win()
    vim.cmd.new()
    local pi_win = vim.api.nvim_get_current_win()
    local pi_buf = vim.api.nvim_get_current_buf()
    local channel = vim.api.nvim_open_term(pi_buf, {})
    local job = 991
    vim.b[pi_buf].terminal_job_id = job
    vim.api.nvim_set_current_win(previous_win)
    local job_info = vim.fn.job_info
    vim.fn.job_info = function(id)
        if id == job then
            return { status = "run", cmd = { "pi" } }
        end
        return job_info(id)
    end
    assert(api.agent.register(current.id, { id = "pi", name = "pi", bufnr = pi_buf }))
    local function expect_frame(text, expected_status)
        local tick = vim.api.nvim_buf_get_changedtick(pi_buf)
        vim.api.nvim_chan_send(channel, "\27[2J\27[H" .. text)
        assert(
            vim.wait(1000, function()
                if vim.api.nvim_buf_get_changedtick(pi_buf) == tick then
                    return false
                end
                local ok, err, observed = api.agent.explain(current.id, "pi")
                assert(ok, err)
                return observed.status == expected_status
            end, 10),
            "expected Pi " .. expected_status
        )
        scan()
        fixture.equal({}, messages)
    end
    local work =
        "── ⠋ Working ───────────\r\n\r\n────────────────────────\r\nmodel"
    local draft = "❯ Existing draft"
    expect_frame(draft, "idle")
    expect_frame(work, "working")
    expect_frame(draft, "idle")
    expect_frame(work, "working")
    expect_frame("❯ Allow command? [y/n]", "blocked")
    expect_frame(draft, "idle")
    scan() -- Poll the same frame again.
    fixture.equal({}, messages)
    assert(api.agent.unregister(current.id, "pi"))
    vim.fn.job_info = job_info
    vim.api.nvim_win_close(pi_win, true)
    opts.notifications.blocked = true
    configure()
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
sample.completion = { epoch = 1, run = "test-run" }
scan()
sample.status, sample.completion.revision = "done", 4
scan()
scan()
fixture.equal({ finished }, messages)

-- Clearing a dialog can reveal the same completion again, not a second turn.
sample.status = "blocked"
scan()
sample.status = "done"
scan()
fixture.equal({ finished, blocked }, messages)

-- Work and completion can both arrive between UI polls.
sample.completion.revision = 6
scan()
fixture.equal({ finished, blocked, finished }, messages)

-- A lost native source or replacement run starts a new baseline.
sample.source, sample.completion = "screen", { epoch = 2 }
scan()
sample.source, sample.completion = "terminal-osc", { epoch = 3, run = "test-run", revision = 6 }
scan()
fixture.equal({ finished, blocked, finished }, messages)

-- Losing native authority must not suppress a new screen approval.
sample.source, sample.status, sample.completion = "screen", "blocked", { epoch = 4 }
scan()
fixture.equal({ finished, blocked, finished, blocked }, messages)

-- Multiple views may have different local epochs but see the same pane run.
messages = {}
local view_buf = vim.api.nvim_create_buf(false, true)
local view_status = "blocked"
sample.status_epoch = 3
sample.source, sample.status = "tmux-program-status", "blocked"
sample.completion = { epoch = 5, run = "shared-pane", revision = 10 }
local single_view_snapshot = api.agent.snapshot_active
api.agent.snapshot_active = function(id, include_status_epoch)
    local ok, err, rows, focused, diagnostics = single_view_snapshot(id, include_status_epoch)
    if id == background.id then
        rows[#rows + 1] = vim.tbl_extend("force", sample, {
            id = "second-view",
            name = "Build",
            target = { bufnr = view_buf },
            status = view_status,
            status_epoch = 20,
            completion = vim.tbl_extend("force", sample.completion, { epoch = 2 }),
        })
    end
    return ok, err, rows, focused, diagnostics
end
configure()
scan()
sample.status, view_status = "done", "done"
scan()
fixture.equal({}, messages, "clearing a dialog must not announce an initial completion")

sample.status, view_status, sample.completion.revision = "working", "working", nil
scan()
sample.status, view_status, sample.completion.revision = "done", "done", 11
scan()
fixture.equal({ finished }, messages, "both views of the same pane must share one notice")

-- A second view revealing a newer completion on a later poll is still not
-- a second completion. A genuinely new completion hidden by both views is.
sample.status, view_status, sample.completion.revision = "done", "blocked", 12
scan()
view_status = "done"
scan()
fixture.equal({ finished, blocked, finished }, messages)
sample.status, view_status, sample.completion.revision = "blocked", "blocked", 13
scan()
fixture.equal(4, #messages)
sample.status, view_status = "done", "done"
scan()
fixture.equal(5, #messages)
fixture.equal(finished, messages[5])
