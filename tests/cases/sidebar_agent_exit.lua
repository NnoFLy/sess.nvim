fixture.setup()

local api = require("sess.api")
local detector = require("sess.agent.detect")
local sidebar = require("sess.ui.sidebar")
sidebar.configure({ mode = "agents", refresh_interval = 60000 })

local created, err, session = api.session.create(fixture.directory("project"))
assert(created, err)
assert(api.session.load(session.id))

local agent_buf = vim.api.nvim_get_current_buf()
local agent_job = vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true })
assert(agent_job > 0)
vim.api.nvim_buf_set_name(agent_buf, "term:///project//123:codex")

vim.cmd.split()
local helper_buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_win_set_buf(0, helper_buf)
assert(vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true }) > 0)
assert(api.agent.register(session.id, { id = "helper", name = "helper", bufnr = helper_buf }))

local explain = detector.explain
local helper_probe_failed = false
detector.explain = function(buf, ...)
    if buf == helper_buf then
        if helper_probe_failed then
            error("helper status probe failed")
        end
        return { observation = { state = "working" } }
    end
    return explain(buf, ...)
end

-- Keep the exit output visible in the editor while the sidebar removes the agent.
vim.bo[agent_buf].bufhidden = "hide"
api.session.list_marks = function()
    return true, nil, {}, { "invalid mark record" }
end
local mark_warnings = 0
vim.notify = function(message)
    if message:find("invalid mark record", 1, true) then
        mark_warnings = mark_warnings + 1
    end
end
assert(sidebar.open())
local sidebar_buf = vim.api.nvim_get_current_buf()
local function has_row(name)
    local lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
    return table.concat(lines, "\n"):find(name, 1, true) ~= nil
end
assert(
    vim.wait(1000, function()
        return has_row("codex") and has_row("helper")
    end),
    "sidebar did not list both agents"
)
fixture.equal(1, mark_warnings)

-- Preserve an exit-driven refresh until a pending input prompt settles.
local sidebar_win = vim.fn.bufwinid(sidebar_buf)
local editor_win = require("sess.editor").editing_window(vim.api.nvim_get_current_tabpage())
vim.api.nvim_set_current_win(editor_win)
vim.cmd.split()
local next_buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_win_set_buf(0, next_buf)
local next_job = vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true })
assert(next_job > 0)
vim.bo[next_buf].bufhidden = "hide"
vim.api.nvim_buf_set_name(next_buf, "term:///project//124:opencode")
assert(sidebar.refresh())
assert(vim.wait(1000, function()
    return has_row("opencode")
end))

local input = vim.ui.input
local finish_prompt
vim.ui.input = function(_, callback)
    finish_prompt = callback
end
vim.api.nvim_set_current_win(sidebar_win)
for line, text in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
    if text:find("project", 1, true) then
        vim.api.nvim_win_set_cursor(sidebar_win, { line, 0 })
        break
    end
end
assert(vim.fn.maparg("rr", "n", false, true).callback())
assert(type(finish_prompt) == "function")
assert(vim.fn.chansend(next_job, "\n") > 0)
assert(vim.wait(1000, function()
    return require("sess.agent.terminal_probe").job_exited(next_buf, next_job)
end))
local exit_handled = false
vim.schedule(function()
    exit_handled = true
end)
assert(vim.wait(1000, function()
    return exit_handled
end))
assert(has_row("opencode"))
vim.ui.input = input
finish_prompt(nil)
assert(
    vim.wait(1000, function()
        return not has_row("opencode")
    end),
    "cancelling the prompt dropped the terminal exit refresh"
)

-- Failure to read another agent's status must not resurrect the exited one.
helper_probe_failed = true
assert(vim.fn.chansend(agent_job, "\n") > 0)
assert(
    vim.wait(1000, function()
        return not has_row("codex")
    end),
    "sidebar still lists the exited agent"
)
assert(has_row("helper"), "sidebar dropped the remaining agent after a status probe failed")
assert(vim.api.nvim_buf_is_loaded(agent_buf), "the terminal output was discarded")
local snapshot_async = api.active.snapshot_async
local refreshed = false
api.active.snapshot_async = function(done, options)
    return snapshot_async(function(snapshot)
        done(snapshot)
        refreshed = true
    end, options)
end
assert(sidebar.refresh())
assert(vim.wait(1000, function()
    return refreshed
end))
fixture.equal(1, mark_warnings)

-- Output arriving during a snapshot should cause exactly one follow-up.
local requests = 0
local cancelled = false
local complete_snapshot, refresh_options
api.active.snapshot_async = function(done, options)
    requests = requests + 1
    complete_snapshot, refresh_options = done, options
    return function()
        cancelled = true
    end
end
assert(sidebar.refresh())
for _ = 1, 3 do
    vim.api.nvim_exec_autocmds("User", { pattern = "SessTerminalViewChanged", modeline = false })
end
local events_handled = false
vim.schedule(function()
    events_handled = true
end)
assert(vim.wait(1000, function()
    return events_handled
end))
fixture.equal(1, requests)
fixture.equal(false, cancelled)
complete_snapshot(api.active.initial_snapshot())
assert(vim.wait(1000, function()
    return requests >= 2
end))
fixture.equal(2, requests)
fixture.equal(false, refresh_options.marks, "terminal output must not rescan marks")

-- A public refresh queued behind a terminal refresh still reloads marks.
assert(sidebar.refresh())
complete_snapshot(api.active.initial_snapshot())
assert(vim.wait(1000, function()
    return requests == 3
end))
fixture.equal(true, refresh_options.marks)
complete_snapshot(api.active.initial_snapshot())
api.active.snapshot_async = snapshot_async
