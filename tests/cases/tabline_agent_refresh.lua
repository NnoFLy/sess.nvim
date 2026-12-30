vim.o.showtabline = 2
pcall(function()
    vim.o.showtabline = 3
end)
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    tabline = { show_agent_status = true },
}))

local api = require("sess.api")
local detector = require("sess.agent.detect")
local tabline = require("sess.ui.tabline")
local created, err, session = api.session.create(fixture.directory("project"))
assert(created, err)
assert(api.session.load(session.id))

local file_tab = vim.api.nvim_get_current_tabpage()
local buffers = {}
for _ = 1, 8 do
    vim.cmd.tabnew()
    local buf = vim.api.nvim_get_current_buf()
    assert(vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true }) > 0)
    buffers[#buffers + 1] = buf
end
local focused_tab = vim.api.nvim_get_current_tabpage()
-- The same terminal can be the editing buffer in more than one tab.
vim.cmd("tab sbuffer " .. buffers[1])
vim.api.nvim_set_current_tabpage(focused_tab)

local probes = {}
local status_calls = 0
detector.terminal_agent = function(buf)
    probes[#probes + 1] = buf
    return "codex"
end
api.agent.snapshot_active = function()
    status_calls = status_calls + 1
    return true, nil, {}
end

vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true })
fixture.equal({}, probes)
assert(vim.wait(1000, function()
    return #probes > 0
end, 10))
fixture.equal(1, #probes)
fixture.equal(buffers[#buffers], probes[1])
assert(vim.wait(4000, function()
    return #probes >= #buffers
end, 10))
local probed_buffers = vim.deepcopy(probes)
table.sort(probed_buffers)
fixture.equal(buffers, probed_buffers)
fixture.equal(0, status_calls)
for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if tab ~= file_tab then
        fixture.equal("󰚩 codex", tabline.tab_name(tab))
    end
end

local list_uis = vim.api.nvim_list_uis
vim.api.nvim_list_uis = function()
    return { { ext_tabline = true } }
end
assert(not vim.wait(400, function()
    return #probes > #buffers
end, 10), "external tabline continued probing terminals")
vim.api.nvim_list_uis = list_uis
vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true })
assert(
    vim.wait(400, function()
        return #probes > #buffers
    end, 10),
    "native tabline did not resume probing terminals"
)

local probes_before_hide = #probes
vim.o.showtabline = 0
assert(not vim.wait(400, function()
    return #probes > probes_before_hide
end, 10), "hidden tabline continued probing terminals")

-- A sidebar refresh already knows the names of all open agents, including
-- those in background tabs. Render that snapshot before the next sweep.
vim.o.showtabline = 2
vim.o.columns = 240
vim.api.nvim_set_current_tabpage(file_tab)
local function rendered()
    return vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true, maxwidth = 240 }).str
end
rendered()
local second_win = vim.api.nvim_tabpage_get_win(vim.api.nvim_list_tabpages()[3])
local observed_agents = {
    { id = "first", name = "claude", target = { bufnr = buffers[1] }, status = "idle" },
    {
        id = "second",
        name = "pi",
        target = { bufnr = buffers[2], winid = second_win },
        status = "working",
    },
}
api.agent.snapshot_active = function()
    return true, nil, observed_agents, nil, nil, true
end
local sidebar = require("sess.ui.sidebar")
assert(sidebar.open())
local sidebar_buf = vim.api.nvim_get_current_buf()
assert(vim.wait(1000, function()
    local lines = table.concat(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false), "\n")
    return lines:find("claude", 1, true) and lines:find("pi", 1, true)
end, 10))
local labels = rendered()
assert(labels:find("2: 󰚩 claude ○ idle", 1, true), labels)
assert(labels:find("3: 󰚩 pi ● working", 1, true), labels)
assert(labels:find("10: 󰚩 claude ○ idle", 1, true), labels)

local snapshot_async = api.active.snapshot_async
local first_tab = vim.api.nvim_list_tabpages()[2]
local first_buf = buffers[1]
local first_win = vim.api.nvim_tabpage_get_win(first_tab)
local tab_name = require("sess.tab_name")
local job = vim.b[first_buf].terminal_job_id
local original_name = vim.api.nvim_buf_get_name(first_buf)
local function expect_sidebar_fallback()
    fixture.equal(nil, sidebar.tabline_agent(session.id, first_tab, first_win, first_buf))
    fixture.equal(tab_name.for_buffer(first_buf, session.metadata.cwd), tabline.tab_name(first_tab))
    labels = rendered()
    assert(not labels:find("2: 󰚩 claude", 1, true), labels)
    assert(not labels:find("10: 󰚩 claude", 1, true), labels)
    assert(labels:find("3: 󰚩 pi ● working", 1, true), labels)
end

-- Delay an actual sampled snapshot until the buffer has changed identity.
local deliver_snapshot
api.active.snapshot_async = function(callback, options)
    return snapshot_async(function(snapshot, captured_targets)
        deliver_snapshot = function()
            callback(snapshot, captured_targets)
        end
    end, options)
end
assert(sidebar.refresh())
assert(vim.wait(1000, function()
    return deliver_snapshot ~= nil
end, 10))
vim.api.nvim_buf_set_name(first_buf, fixture.root .. "/renamed-during-refresh")
deliver_snapshot()
expect_sidebar_fallback()
vim.api.nvim_buf_set_name(first_buf, original_name)
fixture.equal(nil, sidebar.tabline_agent(session.id, first_tab, first_win, first_buf))
api.active.snapshot_async = snapshot_async
-- One status failure must not invalidate the other freshly discovered members.
observed_agents[3] = {
    id = "failed",
    name = "failed status",
    target = { bufnr = buffers[3] },
    status = "unknown",
    probe_failed = true,
}
assert(sidebar.refresh())
assert(vim.wait(1000, function()
    return sidebar.tabline_agent(session.id, first_tab, first_win, first_buf) == "claude"
end, 10))
local failed_tab = vim.api.nvim_list_tabpages()[4]
local failed_win = vim.api.nvim_tabpage_get_win(failed_tab)
fixture.equal(nil, sidebar.tabline_agent(session.id, failed_tab, failed_win, buffers[3]))

-- Keep the committed agent observations while the editor changes underneath them.
api.active.snapshot_async = function()
    return function() end
end
assert(sidebar.refresh())
-- A changed job ID in the same buffer must not inherit the previous job's label.
vim.b[first_buf].terminal_job_id = job + 1000
expect_sidebar_fallback()
vim.b[first_buf].terminal_job_id = job
vim.api.nvim_buf_set_name(first_buf, fixture.root .. "/renamed-terminal")
expect_sidebar_fallback()
local redrawn = false
vim.schedule(function()
    redrawn = true
end)
assert(vim.wait(1000, function()
    return redrawn
end, 10))
-- A sidebar redraw for BufFilePost must not restamp the old agent with the new name.
fixture.equal(nil, sidebar.tabline_agent(session.id, first_tab, first_win, first_buf))
tab_name.set(first_tab, "custom label")
fixture.equal("custom label", tabline.tab_name(first_tab))
tab_name.set(first_tab, nil)

vim.api.nvim_buf_set_name(first_buf, original_name)
fixture.equal("󰚩 claude", tabline.tab_name(first_tab))
-- Drop the tabline's own target so only the sidebar could reintroduce the old name.
vim.o.showtabline = 0
tabline.provider()
assert(vim.fn.jobstop(job) == 1)
local probe = require("sess.agent.terminal_probe")
assert(vim.wait(1000, function()
    return probe.job_exited(first_buf, job)
end, 10))
expect_sidebar_fallback()
vim.o.showtabline = 2
expect_sidebar_fallback()

assert(sidebar.close())
api.active.snapshot_async = snapshot_async
vim.api.nvim_set_current_win(second_win)
assert(api.agent.register(session.id, {
    id = "registered",
    name = "pi",
    bufnr = buffers[2],
    status = "blocked",
}))
assert(vim.wait(4000, function()
    return rendered():find("3: 󰚩 pi ! needs input", 1, true)
end, 20))
assert(api.agent.report(session.id, "registered", { source = "test", seq = 1, status = "done" }))
assert(vim.wait(4000, function()
    return rendered():find("3: 󰚩 pi ◇ finished", 1, true)
end, 20))
