vim.o.tabline = ""
vim.o.showtabline = 2
local opts = require("sess.api").opts
local ok, err = opts.setup({ terminal_icons = "false" })
assert(not ok and err == "terminal_icons must be boolean")
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    smart_auto_load = "none",
    auto_save = false,
    terminal_icons = false,
    tabline = { show_agent_status = false },
}))
assert(vim.o.tabline ~= "")
fixture.equal(2, vim.o.showtabline)
local rendered = vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str
assert(rendered:find("1: [No Name]", 1, true), rendered)

-- Tabpage handles need not match their current tab numbers.
vim.cmd("tabnew")
local remaining = vim.api.nvim_get_current_tabpage()
vim.cmd("tabonly!")
assert(remaining ~= 1)
vim.api.nvim_buf_set_name(0, fixture.root .. "/unsafe\n%#ErrorMsg#.lua")
local format = require("sess.ui.tabline").provider()
assert(format:find("%1T%#TabLineSel# 1: unsafe %%#ErrorMsg#.lua ", 1, true), format)
assert(not format:find("%" .. remaining .. "T", 1, true), format)
rendered = vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str
assert(rendered:find("1: unsafe %#ErrorMsg#.lua", 1, true), rendered)

vim.cmd.tabnew()
local terminal_dir = fixture.directory("shell")
local tabline = require("sess.ui.tabline")
local ordinary = vim.api.nvim_get_current_buf()
local ordinary_job = vim.fn.jobstart(
    { "/bin/sh", "-c", "read -r" },
    { term = true, cwd = terminal_dir }
)
assert(ordinary_job > 0)
rendered = vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str
assert(rendered:find("2: Term · shell", 1, true), rendered)

-- A terminal can show an agent even before a Sess session has been loaded.
vim.api.nvim_buf_set_name(ordinary, "term://" .. terminal_dir .. "//123:codex")
assert(vim.wait(1000, function()
    return tabline.tab_name() == "codex"
end, 20))
vim.bo[ordinary].bufhidden = "hide"
assert(vim.fn.chansend(ordinary_job, "\n") > 0)
assert(vim.wait(1000, function()
    return tabline.tab_name() == "Term · shell"
end, 20))
fixture.equal(nil, require("sess.agent.detect").terminal_agent(ordinary))

local terminal_label = require("sess.ui.icons").terminal_label
fixture.equal("Tmux · ./work", terminal_label("live", "./work", false))
fixture.equal("Hist · 12345678 · shell", terminal_label("history", "12345678 · shell", false))

local api = require("sess.api")
local created, create_err, session = api.session.create(fixture.directory("project"))
assert(created, create_err)
assert(api.session.load(session.id))
vim.cmd.tabnew()
local terminal = vim.api.nvim_get_current_buf()
local job = vim.fn.jobstart({ "/bin/sh", "-c", [[printf '\033]2;Shell title\007'; read -r]] }, {
    term = true,
    cwd = terminal_dir,
})
assert(job > 0)
assert(vim.wait(1000, function()
    return vim.b[terminal].term_title == "Shell title"
end, 20))
local function displayed_name()
    local actual = vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str
    return actual:match("2: (.-)%s*$")
end
fixture.equal("Shell title", displayed_name())
local prefix = string.rep("a", 199)
vim.b[terminal].term_title = prefix .. string.rep("é", 500)
fixture.equal(prefix, tabline.tab_name())
vim.b[terminal].term_title = "Shell title"
assert(api.agent.register(session.id, { id = "helper", name = "agent % title", bufnr = terminal }))
assert(
    vim.wait(2500, function()
        return tabline.tab_name() == "agent % title"
    end, 20),
    "native tabline did not pick up the agent name"
)
fixture.equal("agent % title", displayed_name())
assert(api.agent.update(session.id, "helper", { status = "working" }))
local sidebar = require("sess.ui.sidebar")
assert(sidebar.open())
local sidebar_buf = vim.api.nvim_get_current_buf()
assert(vim.wait(1000, function()
    local lines = table.concat(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false), "\n")
    return lines:find("agent % title", 1, true) and lines:find("working", 1, true)
end, 20))
fixture.equal("agent % title", displayed_name())
assert(sidebar.close())
require("sess.tab_name").set(0, "Custom name")
fixture.equal("Custom name", displayed_name())
require("sess.tab_name").set(0)
fixture.equal("agent %% title", tabline.label())
assert(api.agent.unregister(session.id, "helper"))
assert(
    vim.wait(2500, function()
        return tabline.tab_name() == "Shell title"
    end, 20),
    "native tabline did not restore the terminal label"
)
fixture.equal("Shell title", displayed_name())
