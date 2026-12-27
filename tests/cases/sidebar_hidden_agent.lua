fixture.setup()

local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
sidebar.configure({ refresh_interval = 60000 })
local created, err, session = api.session.create(fixture.directory("project"))
assert(created, err)

local original_tab = vim.api.nvim_get_current_tabpage()
local original_win = vim.api.nvim_get_current_win()
local agent = vim.api.nvim_get_current_buf()
-- Run a harmless stand-in whose executable name is visible to the real process probe.
local codex = fixture.directory("bin") .. "/codex"
local uv = vim.uv or vim.loop
assert(uv.fs_copyfile(vim.fn.exepath("sleep"), codex))
assert(uv.fs_chmod(codex, 493)) -- 0755
local job = vim.fn.jobstart({ codex, "60" }, { term = true })
assert(job > 0)
assert(
    vim.wait(1000, function()
        return require("sess.agent.process_probe").foreground_agent(vim.fn.jobpid(job)) == "codex"
    end),
    "fixture process did not verify as codex"
)

vim.cmd.tabnew()
local other_tab = vim.api.nvim_get_current_tabpage()
assert(sidebar.open())
local sidebar_buf = vim.api.nvim_get_current_buf()
local function row(text)
    for i, line in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
        if line:find(text, 1, true) then
            return i
        end
    end
end
local function wait_row(text)
    assert(
        vim.wait(1000, function()
            return row(text) ~= nil
        end),
        text .. "\n" .. table.concat(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false), "\n")
    )
    return row(text)
end
local function accept(line)
    local win = vim.fn.bufwinid(sidebar_buf)
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(win, { line, 0 })
    assert(vim.fn.maparg("<CR>", "n", false, true).callback())
end

-- A background tab already represents the agent; don't add a second row.
fixture.equal(wait_row("1: 󰚩 codex"), row("codex"))
vim.api.nvim_set_current_win(original_win)
local file = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_name(file, session.metadata.cwd .. "/notes.txt")
vim.api.nvim_win_set_buf(original_win, file)
vim.api.nvim_buf_set_lines(file, 0, -1, false, { "unsaved notes" })
local listed, list_err, agents = api.agent.list(session.id)
assert(listed, list_err)
fixture.equal(agent, assert(agents[1]).target.bufnr)
wait_row("1: notes.txt")
local hidden_row = wait_row("codex")
assert(not row("1: 󰚩 codex"))
assert(hidden_row > wait_row("2: [No Name]"))

-- Open the very same terminal buffer, leaving the other tabs untouched.
accept(hidden_row)
local agent_tab = vim.api.nvim_get_current_tabpage()
assert(agent_tab ~= original_tab and agent_tab ~= other_tab)
fixture.equal(3, #vim.api.nvim_list_tabpages())
fixture.equal(agent, vim.api.nvim_get_current_buf())
fixture.equal(file, vim.api.nvim_win_get_buf(original_win))
assert(vim.bo[file].modified)
local agent_prefix = vim.api.nvim_tabpage_get_number(agent_tab) .. ": "
local agent_label = agent_prefix .. "󰚩 codex"
wait_row(agent_label)

-- If the agent is in an unfocused split in another tab, jump to it instead.
local agent_win = vim.api.nvim_get_current_win()
vim.cmd("rightbelow vsplit")
vim.api.nvim_win_set_buf(0, file)
vim.api.nvim_set_current_tabpage(other_tab)
wait_row(agent_prefix .. "notes.txt")
local split_row = wait_row("codex")
assert(not row(agent_label))
accept(split_row)
fixture.equal(agent_tab, vim.api.nvim_get_current_tabpage())
fixture.equal(agent_win, vim.api.nvim_get_current_win())
fixture.equal(3, #vim.api.nvim_list_tabpages())
wait_row(agent_label)

-- A title-only fallback can appear in the sidebar, but accepting it must not reveal it.
local unverified = vim.api.nvim_create_buf(true, false)
vim.api.nvim_win_set_buf(agent_win, unverified)
assert(vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true }) > 0)
vim.api.nvim_buf_set_name(unverified, "term:///project//123:claude")
vim.api.nvim_win_set_buf(agent_win, agent)
vim.api.nvim_set_current_tabpage(other_tab)
assert(sidebar.refresh())
local fallback_row = wait_row("claude")
local notify = vim.notify
local rejected = false
vim.notify = function(message, ...)
    if message:find("Agent terminal has no verified live identity", 1, true) then
        rejected = true
    else
        notify(message, ...)
    end
end
accept(fallback_row)
assert(
    vim.wait(1000, function()
        return rejected
    end),
    "expected the title-only row to be rejected"
)
vim.notify = notify
fixture.equal(other_tab, vim.api.nvim_get_current_tabpage())
fixture.equal(sidebar_buf, vim.api.nvim_get_current_buf())
fixture.equal(3, #vim.api.nvim_list_tabpages())
fixture.equal(-1, vim.fn.bufwinid(unverified))
