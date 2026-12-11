vim.o.showtabline = 2
pcall(function()
    vim.o.showtabline = 3
end)
fixture.setup()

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
        fixture.equal("codex", tabline.tab_name(tab))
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
api.agent.snapshot_active = function()
    return true,
        nil,
        {
            { id = "first", name = "claude", target = { bufnr = buffers[1] }, status = "idle" },
            {
                id = "second",
                name = "pi",
                target = { bufnr = buffers[2], winid = second_win },
                status = "working",
            },
        },
        nil,
        nil,
        true
end
local sidebar = require("sess.ui.sidebar")
assert(sidebar.open())
local sidebar_buf = vim.api.nvim_get_current_buf()
assert(vim.wait(1000, function()
    local lines = table.concat(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false), "\n")
    return lines:find("claude", 1, true) and lines:find("pi", 1, true)
end, 10))
local labels = rendered()
assert(labels:find("2: claude ○ idle", 1, true), labels)
assert(labels:find("3: pi ● working", 1, true), labels)
assert(labels:find("10: claude ○ idle", 1, true), labels)

assert(sidebar.close())
vim.api.nvim_set_current_win(second_win)
assert(api.agent.register(session.id, {
    id = "registered",
    name = "pi",
    bufnr = buffers[2],
    status = "blocked",
}))
assert(vim.wait(4000, function()
    return rendered():find("3: pi ⚠ blocked", 1, true)
end, 20))
assert(api.agent.report(session.id, "registered", { source = "test", seq = 1, status = "done" }))
assert(vim.wait(4000, function()
    return rendered():find("3: pi ✓ done", 1, true)
end, 20))
