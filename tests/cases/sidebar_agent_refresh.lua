fixture.setup()

local api = require("sess.api")
local process = require("sess.agent.process_probe")
local sidebar = require("sess.ui.sidebar")
sidebar.configure({ show_all_tabs = false, refresh_interval = 100 })

local created, err, session = api.session.create(fixture.directory("project"))
assert(created, err)
assert(api.session.load(session.id))
local job = vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true })
assert(job > 0)

-- A shell can change workloads without changing the terminal job or screen.
local agent, pane_title
local probed = false
local job_agent = process.job_agent
process.job_agent = function(job_id, ...)
    if job_id ~= job then
        return job_agent(job_id, ...)
    end
    probed = true
    if pane_title then
        return agent, nil, { server = 123, pane = "%0", pid = 456, title = pane_title }
    end
    return agent
end

assert(sidebar.open())
local sidebar_buf = vim.api.nvim_get_current_buf()
local function has_text(value)
    local lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
    return table.concat(lines, "\n"):find(value, 1, true) ~= nil
end

assert(
    vim.wait(1500, function()
        return probed
    end),
    "sidebar did not probe the shell"
)
assert(not has_text("codex"))

agent = "codex"
assert(
    vim.wait(1500, function()
        return has_text("codex")
    end),
    "sidebar did not discover the agent started inside the shell"
)
agent = nil
assert(
    vim.wait(1500, function()
        return not has_text("codex")
    end),
    "sidebar kept showing the agent after it left the shell"
)

-- An external tmux pane supplies the title separately from the Neovim buffer.
agent, pane_title = "codex", "⠋ project | work"
assert(
    vim.wait(1500, function()
        return has_text("working")
    end),
    "sidebar did not pick up the external pane's working title"
)
pane_title = "Action Required"
assert(
    vim.wait(1500, function()
        return has_text("blocked")
    end),
    "sidebar did not pick up a title-only status change"
)

agent = nil
assert(
    vim.wait(1500, function()
        return not has_text("codex")
    end),
    "sidebar kept showing the agent after it left the live pane"
)
assert(vim.fn.jobwait({ job }, 0)[1] == -1)
