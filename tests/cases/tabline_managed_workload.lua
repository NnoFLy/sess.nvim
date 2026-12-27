vim.o.showtabline = 2
fixture.setup()

local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
local tabline = require("sess.ui.tabline")
local views = require("sess.terminal.views")
local created, err, session = api.session.create(fixture.directory("project"))
assert(created, err)
assert(api.session.load(session.id))

local buf = vim.api.nvim_get_current_buf()
local tab = vim.api.nvim_get_current_tabpage()
local win = vim.api.nvim_get_current_win()
local job = vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true })
assert(job > 0)
local name = vim.api.nvim_buf_get_name(buf)

-- Simulate the cached record returned by the persistent pane watcher, without tmux.
local workload = { pid = 123, command = "shell", title = "old" }
local native_name = "old native agent"
views.agent_workload = function(target_buf, target_job)
    assert(target_buf == buf and target_job == job)
    return workload
end
require("sess.agent.detect").terminal_agent = function()
    return native_name
end
api.agent.snapshot_active = function()
    return true, nil, { { id = "agent", name = "old sidebar agent", target = { bufnr = buf } } }
end
local function rendered()
    return vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str
end
local function sidebar_name()
    return sidebar.tabline_agent(session.id, tab, win, buf)
end

rendered()
assert(vim.wait(1000, function()
    return tabline.tab_name(tab) == "󰚩 " .. native_name
end))
assert(sidebar.open())
assert(vim.wait(1000, function()
    return sidebar_name() == "old sidebar agent"
end))

-- A fresh watcher record for the same workload does not invalidate the label.
workload = vim.tbl_extend("force", workload, { cwd = fixture.root })
fixture.equal("old sidebar agent", sidebar_name())

local snapshot_async = api.active.snapshot_async
local deliver
api.active.snapshot_async = function(callback, options)
    return snapshot_async(function(snapshot, captured_targets)
        deliver = function()
            callback(snapshot, captured_targets)
        end
    end, options)
end
assert(sidebar.refresh())
assert(vim.wait(1000, function()
    return deliver ~= nil
end))

-- The pane title can change while the buffer, job and name all stay the same.
workload = vim.tbl_extend("force", workload, { title = "new" })
native_name = "new native agent"
vim.api.nvim_exec_autocmds("User", { pattern = "SessTerminalViewChanged" })
fixture.equal(job, vim.b[buf].terminal_job_id)
fixture.equal(name, vim.api.nvim_buf_get_name(buf))
fixture.equal(nil, sidebar_name())
local fallback = require("sess.tab_name").for_buffer(buf, session.metadata.cwd)
fixture.equal(fallback, tabline.tab_name(tab))
assert(not rendered():find("old native agent", 1, true))

deliver()
fixture.equal(nil, sidebar_name())
fixture.equal(fallback, tabline.tab_name(tab))
assert(not rendered():find("old sidebar agent", 1, true))
