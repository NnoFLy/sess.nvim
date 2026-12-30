vim.o.showtabline = 2
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    tabline = { show_agent_status = true },
}))

local tabline = require("sess.ui.tabline")
local editor = require("sess.editor")
local probe = require("sess.agent.terminal_probe")
local detector = require("sess.agent.detect")
local opts = require("sess.api.opts")
local agent = require("sess.api.agent")
local state = require("sess.state")

vim.api.nvim_buf_set_name(0, fixture.root .. "/file.lua")
local file_tab = vim.api.nvim_get_current_tabpage()
local function start_terminal()
    local buf = vim.api.nvim_get_current_buf()
    assert(vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true }) > 0)
    vim.bo[buf].bufhidden = "hide"
    return buf
end
vim.cmd.tabnew()
local terminal = start_terminal()
local terminal_tab = vim.api.nvim_get_current_tabpage()
vim.cmd("tab sbuffer " .. terminal)

local function work(window, exited, workload, discovery, status)
    return {
        editing_window = window,
        job_exited = exited,
        workload = workload,
        terminal_agent = discovery,
        status_for_terminal = status,
    }
end
local counts = work(0, 0, 0, 0, 0)
local function track(module, name)
    local original = module[name]
    module[name] = function(...)
        counts[name] = counts[name] + 1
        return original(...)
    end
end
local available, detected = true, "codex"
local workload = probe.workload
probe.workload = function(...)
    if not available then
        return false
    end
    return workload(...)
end
detector.terminal_agent = function()
    return detected
end
agent.status_for_terminal = function()
    return "working"
end
track(editor, "editing_window")
track(probe, "job_exited")
track(probe, "workload")
track(detector, "terminal_agent")
track(agent, "status_for_terminal")

-- Run just the tabline's scheduled work, without wall-clock sleeps or editor redraws.
local pending = {}
local defer_fn = vim.defer_fn
vim.defer_fn = function(callback)
    pending[#pending + 1] = callback
end
local function tick(expected)
    fixture.equal(1, #pending)
    counts = work(0, 0, 0, 0, 0)
    table.remove(pending, 1)()
    -- :redrawtabline may itself evaluate the tabline before returning.
    counts.editing_window = nil
    fixture.equal(expected, counts)
    counts.editing_window = 0
end
local function scheduled(exited, workload, discovery, status)
    return work(nil, exited, workload, discovery, status)
end
local function render()
    return vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str
end
local function expect_label(name)
    local rendered = render()
    assert(rendered:find("2: " .. name, 1, true), rendered)
    assert(rendered:find("3: " .. name, 1, true), rendered)
    fixture.equal(name, tabline.label(terminal_tab))
    return rendered
end
local show_status = false
opts.tabline_agent_status_enabled = function()
    return show_status
end
local function redraw_batch()
    counts = work(0, 0, 0, 0, 0)
    for _ = 1, 10 do
        render()
    end
    fixture.equal(work(30, 0, 0, 0, 0), counts)
    counts = work(0, 0, 0, 0, 0)
    for _ = 1, 10 do
        fixture.equal("file.lua", tabline.label(file_tab))
        tabline.label(terminal_tab)
    end
    fixture.equal(work(20, 0, 0, 0, 0), counts)
end

redraw_batch()
-- Both views share one refresh and still show a discovered name with statuses disabled.
tick(scheduled(1, 1, 1, 0))
assert(not expect_label("󰚩 codex"):find("working", 1, true))
redraw_batch()
show_status = true
redraw_batch()
tick(scheduled(1, 1, 1, 1))
assert(expect_label("󰚩 codex"):find("working", 1, true))
redraw_batch()

-- An inconclusive liveness query drops the label but must not park a live job.
local job_alive = probe.job_alive
probe.job_alive = function()
    return false
end
tick(scheduled(1, 0, 0, 0))
expect_label(require("sess.tab_name").for_buffer(terminal))
probe.job_alive = job_alive
tick(scheduled(1, 1, 1, 1))
expect_label("󰚩 codex")

-- Foreground programs can change without replacing the shell or its job.
detected = "claude"
tick(scheduled(1, 1, 1, 1))
expect_label("󰚩 claude")
local fallback = require("sess.tab_name").for_buffer
vim.api.nvim_buf_set_name(terminal, fixture.root .. "/renamed-terminal")
fixture.equal(fallback(terminal), tabline.label(terminal_tab))
expect_label(fallback(terminal))
detected = "pi"
tick(scheduled(1, 1, 1, 1))
expect_label("󰚩 pi")

-- A session rollover cannot reuse the previous session's observation.
state.get_current_session = function()
    return { id = "new-session", metadata = {} }
end
state.get_current_session_id = function()
    return "new-session"
end
fixture.equal(fallback(terminal), tabline.label(terminal_tab))
expect_label(fallback(terminal))
tick(scheduled(1, 1, 1, 1))
expect_label("󰚩 pi")

-- A managed terminal without a workload stops polling, but the normal view
-- change event can rearm it for the same shell and job.
available = false
tick(scheduled(1, 1, 0, 0))
expect_label(fallback(terminal))
fixture.equal(0, #pending)
available = true
vim.api.nvim_exec_autocmds("User", { pattern = "SessTerminalViewChanged" })
expect_label(fallback(terminal))
tick(scheduled(1, 1, 1, 1))
expect_label("󰚩 pi")

vim.api.nvim_exec_autocmds("TermClose", { group = "sess-tabline", buffer = terminal })
fixture.equal(fallback(terminal), tabline.label(terminal_tab))
expect_label(fallback(terminal))
tick(scheduled(0, 0, 0, 0))
redraw_batch()
fixture.equal(0, #pending)

-- A replacement in one view must not inherit the exited job's label, while
-- the other view continues to display the original, exited terminal.
vim.cmd.enew()
local replacement = start_terminal()
assert(replacement ~= terminal)
fixture.equal(fallback(terminal), tabline.label(terminal_tab))
local rendered = render()
assert(not rendered:find("pi", 1, true), rendered)
detected = "replacement"
tick(scheduled(1, 1, 1, 1))
rendered = render()
assert(rendered:find("3: 󰚩 replacement", 1, true), rendered)
assert(rendered:find("2: " .. fallback(terminal), 1, true), rendered)

-- No redraw needs to happen for a queued refresh to notice a displaced view.
vim.cmd.enew()
tick(scheduled(0, 0, 0, 0))
fixture.equal(0, #pending)
vim.defer_fn = defer_fn
