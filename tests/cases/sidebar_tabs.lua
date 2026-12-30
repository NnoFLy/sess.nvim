local options = {
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    sidebar = {
        active_expand = "current",
        refresh_interval = 60000,
        cursor_follow = "tab",
        width = 60,
    },
    tabline = { enabled = false },
}
assert(require("sess").setup(options))
local api = require("sess.api")
local editor = require("sess.editor")
local sidebar = require("sess.ui.sidebar")
local tabline = require("sess.ui.tabline")
local first_dir, second_dir = fixture.directory("one"), fixture.directory("two")
local ok, err, one = api.session.create(first_dir, { name = "first session" })
assert(ok, err)
assert(sidebar.open())
local buf = vim.api.nvim_get_current_buf()
local function row(text)
    for index, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find(text, 1, true) then
            return index, line
        end
    end
end
local function count_rows(text)
    local count = 0
    for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find(text, 1, true) then
            count = count + 1
        end
    end
    return count
end
local function wait_row(text)
    assert(
        vim.wait(1000, function()
            return row(text) ~= nil
        end),
        text .. "\n" .. table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    )
    return row(text)
end
local function assert_cursor_on(text)
    local line = wait_row(text)
    fixture.equal({ line, 0 }, vim.api.nvim_win_get_cursor(vim.fn.bufwinid(buf)))
end
local function act(key, text)
    local win = vim.fn.bufwinid("Sess Sidebar")
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(win, { wait_row(text), 0 })
    return vim.fn.maparg(key, "n", false, true).callback()
end

local function rename(text, name)
    local previous_input = vim.ui.input
    vim.ui.input = function(_, callback)
        callback(name)
    end
    local accepted = vim.wait(1000, function()
        return act("rr", text)
    end)
    vim.ui.input = previous_input
    assert(accepted, text)
end

local first_tab = vim.api.nvim_get_current_tabpage()
local win = editor.editing_window(first_tab)
vim.api.nvim_set_current_win(win)
local first_file, second_file = first_dir .. "/one.lua", first_dir .. "/two.lua"
vim.fn.writefile({ "return 1" }, first_file)
vim.fn.writefile({ "return 2" }, second_file)
vim.cmd.edit(first_file)
vim.cmd.tabedit(second_file)
local second_tab = vim.api.nvim_get_current_tabpage()
local first_line = wait_row("1: one.lua")
local second_line, second_text = wait_row("2: two.lua")
assert(first_line < second_line and second_text:find("> 2:", 1, true))
assert_cursor_on("> 2: two.lua")
vim.api.nvim_set_current_tabpage(first_tab)
assert_cursor_on("> 1: one.lua")
vim.api.nvim_set_current_tabpage(second_tab)
assert_cursor_on("> 2: two.lua")
vim.cmd("tabmove 0")
if vim.fn.exists("##TabMoved") == 0 then
    assert(sidebar.refresh())
end
assert(wait_row("1: two.lua") < wait_row("2: one.lua"))
vim.cmd.tabmove()
if vim.fn.exists("##TabMoved") == 0 then
    assert(sidebar.refresh())
end
wait_row("1: one.lua")
vim.cmd.file(first_dir .. "/renamed.lua")
wait_row("2: renamed.lua")
vim.cmd.file(second_file)

vim.cmd.tabnew()
local terminal_tab = vim.api.nvim_get_current_tabpage()
local terminal_buf = vim.api.nvim_get_current_buf()
local terminal_job = vim.fn.jobstart({
    "/bin/sh",
    "-c",
    [[
        read -r; printf '\033]7;file:///elsewhere/one\007'
        read -r; printf '\033]7;file://%s\007' "$1"
        read -r title; printf '\033]2;%s\007' "$title"
        read -r; printf '\033]7;file:///hint%%20dir\007'
        read -r
    ]],
    "sh",
    first_dir,
}, { term = true, cwd = first_dir })
assert(terminal_job > 0)
assert(vim.wait(1000, function()
    local _, terminal_row = row("3:  sh")
    return terminal_row
        and not terminal_row:find("●", 1, true)
        and not terminal_row:find("○", 1, true)
        and terminal_row:find("running", 1, true) == nil
        and terminal_row:find("attached", 1, true) == nil
end))
fixture.equal(1, count_rows(" sh")) -- An existing terminal tab must not get a duplicate row.
fixture.equal(" ./", tabline.tab_name(terminal_tab))
local supports_directory = vim.fn.exists("##TermRequest") == 1
vim.fn.chansend(terminal_job, "report a different directory with the same basename\n")
if supports_directory then
    local line, text = wait_row("3:  sh  /elsewhere/one")
    local ns = vim.api.nvim_get_namespaces()["sess-sidebar"]
    assert(
        vim.iter(
            vim.api.nvim_buf_get_extmarks(
                buf,
                ns,
                { line - 1, 0 },
                { line - 1, -1 },
                { details = true }
            )
        ):any(function(mark)
            return mark[4].hl_group == "Comment"
                and vim.trim(text:sub(mark[3] + 1, mark[4].end_col)) == "/elsewhere/one"
        end),
        "running terminal path should be dimmed"
    )
end
vim.fn.chansend(terminal_job, "report launch directory\n")
if supports_directory then
    assert(vim.wait(1000, function()
        local _, launch_row = row("3:  sh")
        return launch_row and not launch_row:find("/elsewhere/one", 1, true)
    end))
end
vim.fn.chansend(terminal_job, "Build %#Demo#\n")
wait_row("3: Build %#Demo#")
fixture.equal("Build %%#Demo#", tabline.label(terminal_tab))
if supports_directory then
    local cwd = vim.fn.getcwd()
    vim.fn.chansend(terminal_job, "report\n")
    wait_row("3: Build %#Demo#  /hint dir")
    assert(vim.wait(1000, function()
        return act("i", "3: Build %#Demo#")
    end))
    local details = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    assert(vim.list_contains(details, "SESS TERMINAL DETAILS"))
    assert(vim.list_contains(details, "Directory: /hint dir"))
    assert(vim.fn.maparg("q", "n", false, true).callback())
    fixture.equal(cwd, vim.fn.getcwd())
end
rename("3: Build %#Demo#", "Build tab")
if supports_directory then
    wait_row("3: Build tab  /hint dir")
end
fixture.equal("Build tab", tabline.tab_name(terminal_tab))
rename("3: Build tab", "")
wait_row("3: Build %#Demo#")
assert(api.agent.register(one.id, {
    id = "build-agent",
    name = "build-agent",
    status = "working",
    bufnr = terminal_buf,
}))
vim.cmd("tab sbuffer " .. terminal_buf)
local duplicate_tab = vim.api.nvim_get_current_tabpage()
assert(sidebar.refresh())
local agent_label, duplicate_label = "3: 󰚩 build-agent", "4: 󰚩 build-agent"
local _, terminal_row = wait_row(agent_label)
local _, duplicate_row = wait_row(duplicate_label)
assert(terminal_row:find("● working", 1, true))
assert(duplicate_row:find("● working", 1, true))
if supports_directory then
    assert(terminal_row:find("  /hint dir", 1, true) and duplicate_row:find("  /hint dir", 1, true))
end
vim.api.nvim_set_current_tabpage(terminal_tab)
local original_explain, original_focus = api.agent.explain, api.agent._focus_in_window
local checked = {}
local function reject(target, id, identity)
    checked[#checked + 1] = { target = target, id = id, identity = identity }
    return false, "agent terminal or foreground run changed"
end
api.agent.explain = reject
api.agent._focus_in_window = function(target, id, win, identity)
    fixture.equal(editor.editing_window(duplicate_tab), win)
    return reject(target, id, identity)
end
assert(not act("i", duplicate_label))
assert(act("<C-o>", duplicate_label))
fixture.equal(terminal_tab, vim.api.nvim_get_current_tabpage())
fixture.equal(2, #checked)
for _, entry in ipairs(checked) do
    fixture.equal(one.id, entry.target)
    fixture.equal("build-agent", entry.id)
    fixture.equal(terminal_job, entry.identity.job_id)
end
api.agent.explain, api.agent._focus_in_window = original_explain, original_focus
assert(vim.wait(1000, function()
    return act("<C-o>", duplicate_label)
end))
fixture.equal(duplicate_tab, vim.api.nvim_get_current_tabpage())
assert(vim.wait(1000, function()
    return act("<C-o>", agent_label)
end))
fixture.equal(terminal_tab, vim.api.nvim_get_current_tabpage())
wait_row(duplicate_label)
local terminal_win = editor.editing_window(terminal_tab)
assert(api.agent.unregister(one.id, "build-agent"))
assert(api.agent.register(one.id, {
    id = "build-agent",
    name = "build-agent",
    status = "working",
    bufnr = terminal_buf,
    winid = terminal_win,
}))
vim.api.nvim_set_current_win(terminal_win)
vim.cmd("rightbelow vsplit " .. vim.fn.fnameescape(first_file))
local file_split = vim.api.nvim_get_current_win()
assert(sidebar.refresh())
wait_row("3: one.lua")
wait_row("4: Build %#Demo#")
assert(not row(duplicate_label))
assert(act("<C-o>", "build-agent"))
fixture.equal(terminal_win, vim.api.nvim_get_current_win())
vim.api.nvim_win_close(file_split, false)
vim.api.nvim_set_current_tabpage(duplicate_tab)
vim.cmd.tabclose()
assert(api.agent.unregister(one.id, "build-agent"))
vim.api.nvim_buf_delete(terminal_buf, { force = true })

assert(vim.wait(1000, function()
    return sidebar.is_open() and act("<CR>", "1: one.lua")
end))
fixture.equal(first_tab, vim.api.nvim_get_current_tabpage())
fixture.equal(win, vim.api.nvim_get_current_win())
local malicious_name = "A%#B' | let g:tab_injected = 1"
rename("2: two.lua", malicious_name)
wait_row("2: A%#B'")
fixture.equal("A%%#B' | let g:tab_injected = 1", tabline.label(second_tab))

rename("2: A%#B'", "")
wait_row("2: two.lua")
vim.api.nvim_set_current_win(win)
vim.cmd("rightbelow vsplit " .. vim.fn.fnameescape(second_file))
local agent_window = editor.editing_window(second_tab)
assert(api.agent.register(one.id, {
    id = "helper",
    name = "helper",
    status = "working",
    bufnr = vim.api.nvim_win_get_buf(agent_window),
    winid = agent_window,
}))
assert(sidebar.refresh())
local _, agent_tab = wait_row("2: 󰚩 helper")
assert(agent_tab:find("working", 1, true))
wait_row("1: two.lua")
fixture.equal(1, count_rows("helper"))
assert(not row("agents:"))
rename("2: 󰚩 helper", malicious_name)
assert(api.session.save())

local created, create_err, two = api.session.create(second_dir, { name = "second session" })
assert(created, create_err)
wait_row("second session")
wait_row("1: [No Name]")
assert(not row("A%#B'"), "the previous session starts collapsed")
assert(vim.wait(1000, function()
    return act("<Tab>", "first session")
end))
local parked_first = wait_row("1: two.lua")
local parked_second, parked_text = wait_row("2: A%#B'")
assert(wait_row("first session") < parked_first and parked_first < parked_second)
assert(parked_text:find("working", 1, true) and not parked_text:find("> 2:", 1, true))
assert(not row("helper"), "the parked agent should be shown on its tab row")

-- A reconnect can add tabs before the selected tab. Select the captured tab
-- during restore, while its identity and editing window are known.
local terminal_views = require("sess.terminal.views")
local reconcile = terminal_views.reconcile
terminal_views.reconcile = function(owner, diagnostics)
    reconcile(owner, diagnostics)
    fixture.equal(one.id, owner)
    local origin = vim.api.nvim_get_current_win()
    vim.cmd("0tabnew")
    vim.api.nvim_set_current_win(origin)
end
assert(vim.wait(1000, function()
    return act("<CR>", "2: A%#B'")
end))
terminal_views.reconcile = reconcile
fixture.equal(one.id, api.state.current().id)
fixture.equal(3, vim.api.nvim_tabpage_get_number(0))
fixture.equal(second_file, vim.api.nvim_buf_get_name(0))
assert_cursor_on("> 3: A%#B'")
vim.cmd("1tabclose")
fixture.equal(2, vim.api.nvim_tabpage_get_number(0))

sidebar.configure({ mode = "agents" })
assert(sidebar.refresh())
wait_row("helper")
assert(vim.wait(1000, function()
    return not row("A%#B'") and not row("agents:")
end))
sidebar.configure({ mode = "tabs" })
assert(sidebar.refresh())
wait_row("2: A%#B'")
assert(api.session.unload(two.id))
vim.wait(1000, function()
    return not row("second session")
end)
assert(not row("second session"))
assert(api.session.unload(one.id, {
    confirm = function()
        return "discard"
    end,
}))
assert(vim.wait(1000, function()
    return not row("A%#B'")
end))

-- Reload from disk with no runtime view. Quotes and Ex metacharacters in
-- the name must round-trip as data.
fixture.startup(string.format(
    [[
assert(require("sess").setup(%s))
local tabline = require("sess.ui.tabline")
local observed
vim.api.nvim_create_autocmd("User", {
    pattern = "SessLoaded",
    once = true,
    callback = function()
        vim.cmd.tablast()
        observed = tabline.tab_name()
        vim.cmd("tabmove 0")
    end,
})
vim.schedule(function()
    check(function()
        assert(require("sess.api").session.load(%q))
        local tabs = vim.api.nvim_list_tabpages()
        assert(#tabs == 2)
        assert(observed == %q)
        assert(tabline.tab_name(tabs[1]) == observed)
        assert(vim.g.tab_injected == nil)
    end)
end)
]],
    vim.inspect(options),
    one.id,
    malicious_name
))
