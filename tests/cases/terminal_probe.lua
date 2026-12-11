local terminal = vim.api.nvim_get_current_buf()
vim.bo[terminal].bufhidden = "hide"
local job = vim.fn.jobstart({ "/bin/sh", "-c", "exit 0" }, { term = true })
assert(job > 0)
assert(vim.fn.jobwait({ job }, 1000)[1] ~= -1)

local probe = require("sess.agent.terminal_probe")
assert(not probe.job_alive(terminal), "a terminal that exited before Sess loaded is unavailable")

local bufnr = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_name(bufnr, "term:///tmp//123:sh -c echo status:codex")
assert(probe.name(bufnr) == "sh -c echo status:codex")
assert(require("sess.agent.process_probe").command_agent(probe.name(bufnr)) == nil)

vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
    "\27]0;old title\7\27[31mstartup\27[0m",
    "transcript",
    "\27[2K› \27]2;\27[31mcurrent title\27[0m\7",
    "answer",
    "",
    "   ",
})

local screen = probe.snapshot(bufnr)
assert(screen.complete)
assert(screen.bufnr == bufnr)
assert(type(screen.changedtick) == "number")
assert(screen.error == nil)
assert(screen.osc_title == "current title")
assert(vim.deep_equal(screen.top_lines, { "startup", "transcript", "› ", "answer" }))
assert(vim.deep_equal(screen.bottom_lines, { "startup", "transcript", "› ", "answer" }))
assert(vim.deep_equal(screen.current_prompt_lines, { "answer" }))
assert(#screen.recent_lines == 6 and screen.recent_lines[6] == "   ")
assert(vim.deep_equal(probe.lines(bufnr), screen.bottom_lines))

local long = string.rep("x", 2000)
vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "❯ " .. long })
screen = probe.snapshot(bufnr)
assert(screen.complete)
assert(#screen.bottom_lines == 1 and #screen.bottom_lines[1] <= 1000)
assert(#screen.current_prompt_lines == 1 and #screen.current_prompt_lines[1] <= 1000)

local original_get_lines = vim.api.nvim_buf_get_lines
vim.api.nvim_buf_get_lines = function()
    return { "safe", 42 }
end
local malformed = probe.snapshot(bufnr)
vim.api.nvim_buf_get_lines = original_get_lines
assert(not malformed.complete)
assert(type(malformed.error) == "string" and #malformed.error > 0)
assert(#malformed.error <= 1000)
assert(#malformed.bottom_lines == 0 and #malformed.recent_lines == 0)

local missing = probe.snapshot(-1)
assert(not missing.complete)
assert(type(missing.error) == "string" and #missing.error > 0)
assert(#missing.bottom_lines == 0 and #missing.recent_lines == 0)

local tmux = require("sess.terminal.tmux")
local process = require("sess.agent.process_probe")
local capture_live, foreground_agent = tmux.capture_live, process.foreground_agent
local pane = { flag = "-L", endpoint = "test", server = 1, pane = "%1", pid = 2 }
local run, live_status = "2:1", "idle"
tmux.capture_live = function()
    if live_status then
        return "visible screen", pane.title, live_status, "codex"
    end
end
process.foreground_agent = function()
    return "codex", run
end

pane.title = "initial"
assert(not probe.pane_sample(pane, run).trusted)
pane.title, live_status = "changed", "working"
assert(probe.pane_sample(pane, run).trusted)
pane.title, live_status = "failed", nil
assert(probe.pane_sample(pane, run) == nil)
pane.title = "changed"
assert(probe.pane_sample(pane, run) == nil, "capture failure served an earlier grid")
live_status = "working"
local recovered = probe.pane_sample(pane, run)
assert(recovered.trusted and recovered.native == "working")
run = "2:2"
assert(not probe.pane_sample(pane, run).trusted)
tmux.capture_live, process.foreground_agent = capture_live, foreground_agent
