local opts = require("sess.api.opts")

local default_sidebar = opts.get().sidebar
assert(default_sidebar.enabled == true)
assert(default_sidebar.position == "left")
assert(default_sidebar.active_expand == "all")
assert(default_sidebar.mode == "tabs")
assert(default_sidebar.keymaps.copy_path == "yp")
assert(default_sidebar.keymaps.inspect == "i")

local sess = require("sess")
local valid, config_err = sess.setup({ sidebar = { mode = "all" } })
assert(not valid and config_err:find("sidebar.mode must be agents or tabs", 1, true), config_err)
for _, name in ipairs({ "start_open", "start_on_open", "show_all_tabs", "toggle_key", "mouse" }) do
    local accepted, err = sess.setup({ sidebar = { [name] = false } })
    assert(not accepted and err == "unknown sidebar option: " .. name, err)
end
for _, keymaps in ipairs({
    "yp",
    { unknown = "Y" },
    { copy_path = "" },
    { copy_path = "<cr>" },
    { inspect = "?" },
    { inspect = "" },
    { accept_mouse = "A" },
    { accept = "<2-LeftMouse>" },
    { acknowledge = "gS", stop_terminal = "gS" },
}) do
    local valid, config_err = sess.setup({ sidebar = { keymaps = keymaps } })
    assert(not valid and config_err:find("sidebar.keymaps", 1, true), config_err)
end

local store = fixture.root .. "/sidebar"
local ok, err = sess.setup({
    store_path = store,
    auto_resume = false,
    auto_save = false,
    sidebar = {
        enabled = true,
        width = 24,
        min_width = 20,
        max_width = 30,
        refresh_interval = 50,
        keymaps = {
            copy_path = "Y",
            rename = "YY",
            refresh_alt = false,
            help = "gh",
            inspect = "zi",
            acknowledge = "gS",
        },
    },
})
assert(ok, err)
fixture.equal("gS", opts.get().sidebar.keymaps.acknowledge)
fixture.equal(false, opts.get().sidebar.keymaps.stop_terminal)
fixture.equal("<C-g>", opts.get().sidebar.keymaps.show_completed)

local sidebar = require("sess.ui.sidebar")
local warning = vim.api.nvim_get_hl(0, { name = "DiagnosticWarn", link = false })
local blocked = vim.api.nvim_get_hl(0, { name = "SessSidebarBlocked", link = false })
assert(blocked.bold and blocked.cterm.bold)
for _, property in ipairs({ "fg", "bg", "sp", "ctermfg", "ctermbg" }) do
    fixture.equal(warning[property], blocked[property])
end
local sidebar_highlights = {
    SessSidebarCurrent = "Identifier",
    SessSidebarActive = "Identifier",
    SessSidebarName = "Normal",
    SessSidebarPath = "Comment",
    SessSidebarMark = "Number",
    SessSidebarMetadata = "Comment",
    SessSidebarStale = "DiagnosticHint",
    SessSidebarAgent = "Identifier",
    SessSidebarFocused = "IncSearch",
    SessSidebarWorking = "Identifier",
    SessSidebarIdle = "Comment",
    SessSidebarDone = "DiagnosticOk",
    SessSidebarUnknown = "DiagnosticInfo",
    SessSidebarTitle = "Title",
}
for group, link in pairs(sidebar_highlights) do
    local highlight = vim.api.nvim_get_hl(0, { name = group, link = true })
    assert(highlight.link == link, group .. " should link to " .. link)
end
assert(not sidebar.is_open())
fixture.equal(
    "Keep one editing window and the Sess sidebar",
    vim.fn.maparg("<C-w>o", "n", false, true).desc
)
assert(sidebar.open())
assert(sidebar.is_open())
local sidebar_buf = vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win())
assert(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(sidebar_buf), ":t") == "Sess Sidebar")
assert(vim.b[sidebar_buf].sess_transient_ui)
assert(sidebar.refresh())
assert(vim.fn.maparg("<S-Tab>", "n") ~= "")
assert(vim.fn.maparg("<2-LeftMouse>", "n", false, true).buffer == 1)
assert(vim.fn.maparg("yp", "n") == "")
assert(vim.fn.maparg("rr", "n") == "")
assert(vim.fn.maparg("<C-r>", "n") == "")
assert(vim.fn.maparg("?", "n") == "")
assert(vim.fn.maparg("i", "n") == "")
assert(vim.fn.maparg("zi", "n", false, true).buffer == 1)
local copy = vim.fn.maparg("Y", "n", false, true)
assert(copy.buffer == 1 and copy.nowait == 0)
assert(vim.fn.maparg("YY", "n", false, true).nowait == 1)
local function help_window()
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(win).relative ~= "" then
            return win, vim.api.nvim_win_get_buf(win)
        end
    end
    error("sidebar help window missing")
end
vim.fn.maparg("gh", "n", false, true).callback()
local _, help_buf = help_window()
local help_text = table.concat(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false), "\n")
assert(help_text:match("Y +Copy full session cwd"))
assert(help_text:match("YY +Rename selected tab or session"))
assert(help_text:match("gh +Open this help"))
assert(help_text:match("zi +Inspect agent status and evidence"))
assert(help_text:find("Accept clicked row", 1, true))
assert(not help_text:find("<C-r>", 1, true))
vim.fn.maparg("q", "n", false, true).callback()

local editor = require("sess.editor")
local function check_attachment(win, ...)
    fixture.equal(win, editor.sidebar_window())
    local expected = win and { win, ... } or {}
    local windows = {}
    for _, candidate in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(candidate) == sidebar_buf then
            assert(editor.is_sidebar_window(candidate))
            fixture.equal(candidate, editor.sidebar_window(vim.api.nvim_win_get_tabpage(candidate)))
            windows[#windows + 1] = candidate
        end
    end
    table.sort(expected)
    table.sort(windows)
    fixture.equal(expected, windows)
end

-- The editor guard dismisses help, not the native split, even when the
-- transition aborts. The live capture excludes the attached split.
local original_sidebar = vim.api.nvim_get_current_win()
check_attachment(original_sidebar)
vim.fn.maparg("gh", "n", false, true).callback()
local help_win = help_window()
fixture.equal(original_sidebar, vim.api.nvim_get_current_win())
local closed = 0
local watch_close = vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(original_sidebar),
    callback = function()
        closed = closed + 1
    end,
})
local guarded, guard_err = editor.protected(function()
    assert(editor.is_transient_ui_suspended())
    assert(not vim.api.nvim_win_is_valid(help_win))
    check_attachment(original_sidebar)
    assert(sidebar.refresh())
    assert(not editor.capture().buffers[sidebar_buf])
    return false, "blocked transition"
end)
assert(not guarded)
fixture.equal("blocked transition", guard_err)
check_attachment(original_sidebar)
fixture.equal(0, closed)

-- New tabs have a distinct view immediately, without taking editing focus.
local first_tab = vim.api.nvim_get_current_tabpage()
local first_content = editor.editing_window(first_tab)
vim.api.nvim_set_current_win(first_content)
vim.api.nvim_win_set_width(original_sidebar, 21)
vim.api.nvim_win_set_cursor(original_sidebar, { 1, 2 })
vim.cmd("tabnew")
local second_tab = vim.api.nvim_get_current_tabpage()
local second_content = vim.api.nvim_get_current_win()
local second_sidebar = assert(editor.sidebar_window(second_tab))
assert(second_sidebar ~= original_sidebar and second_sidebar ~= second_content)
check_attachment(second_sidebar, original_sidebar)
fixture.equal(21, vim.api.nvim_win_get_width(second_sidebar))
fixture.equal({ 1, 2 }, vim.api.nvim_win_get_cursor(second_sidebar))
vim.cmd("tabprevious")
check_attachment(original_sidebar, second_sidebar)
fixture.equal(first_content, vim.api.nvim_get_current_win())
fixture.equal(first_tab, vim.api.nvim_win_get_tabpage(original_sidebar))
vim.cmd("tabnext")
check_attachment(second_sidebar, original_sidebar)
fixture.equal(second_content, vim.api.nvim_get_current_win())
vim.cmd("tabclose")
fixture.equal(first_content, vim.api.nvim_get_current_win())
check_attachment(original_sidebar)
assert(not vim.api.nvim_win_is_valid(second_sidebar))
fixture.equal(0, closed)
vim.api.nvim_del_autocmd(watch_close)

-- A repurposed split belongs to its new buffer; refreshing or reopening the
-- sidebar never overwrites that buffer or closes the repurposed window.
local replacement_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(original_sidebar, replacement_buf)
assert(not editor.is_sidebar_window(original_sidebar))
check_attachment(nil)
assert(not sidebar.is_open())
assert(not sidebar.refresh())
assert(sidebar.open(false))
local tab_sidebar_win = editor.sidebar_window()
assert(tab_sidebar_win ~= original_sidebar)
check_attachment(tab_sidebar_win)
fixture.equal(replacement_buf, vim.api.nvim_win_get_buf(original_sidebar))
vim.api.nvim_win_close(original_sidebar, false)
-- Native split resizing survives refresh and later attachments.
vim.api.nvim_win_call(tab_sidebar_win, function()
    vim.cmd("vertical resize 10")
end)
assert(sidebar.refresh())
fixture.equal(10, vim.api.nvim_win_get_width(tab_sidebar_win))
vim.wait(100)
local sidebar_width = vim.api.nvim_win_get_width(tab_sidebar_win)
local sidebar_lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
for _, line in ipairs(sidebar_lines) do
    assert(
        vim.fn.strdisplaywidth(line) <= sidebar_width,
        "sidebar line exceeds narrow width: " .. line
    )
end
vim.api.nvim_win_set_width(tab_sidebar_win, 55)
vim.cmd.tabnew()
local wide_tab_sidebar = assert(editor.sidebar_window())
fixture.equal(55, vim.api.nvim_win_get_width(wide_tab_sidebar))
vim.cmd.tabclose()
check_attachment(tab_sidebar_win)
assert(not vim.api.nvim_win_is_valid(wide_tab_sidebar))

local original_tab = vim.api.nvim_get_current_tabpage()
local original_content = vim.api.nvim_get_current_win()

-- A tab close retires only that view, even when it was focused.
vim.cmd.tabnew()
assert(sidebar.focus())
local focused_sidebar = editor.sidebar_window()
vim.cmd.tabclose()
assert(vim.wait(1000, sidebar.is_open))
assert(not vim.api.nvim_win_is_valid(focused_sidebar))
check_attachment(tab_sidebar_win)

-- An explicit sidebar close must stay closed even if its tab is then
-- destroyed before the deferred WinClosed handler runs.
vim.cmd.tabnew()
assert(sidebar.focus())
local close_first_tab = vim.api.nvim_get_current_tabpage()
vim.cmd("close | tabclose")
assert(not vim.api.nvim_tabpage_is_valid(close_first_tab))
vim.wait(100)
assert(not sidebar.is_open(), "explicitly closed sidebar reopened after its host closed")
check_attachment(nil)
fixture.equal(original_tab, vim.api.nvim_get_current_tabpage())
fixture.equal(original_content, vim.api.nvim_get_current_win())
assert(sidebar.open(false))

local retained_sidebar = assert(editor.sidebar_window())
local file = fixture.root .. "/sidebar-file.txt"
vim.fn.writefile({ "file window" }, file)
vim.cmd.tabedit(file)
local closing_tab = vim.api.nvim_get_current_tabpage()
vim.cmd("split")
vim.cmd("close")
vim.wait(20)
fixture.equal(2, #vim.api.nvim_tabpage_list_wins(closing_tab))
local closing_sidebar = assert(editor.sidebar_window(closing_tab))
vim.api.nvim_win_set_width(closing_sidebar, 44)
assert(sidebar.refresh())
local function check_editing_root(tab, win, ...)
    assert(
        vim.wait(1000, function()
            return vim.api.nvim_tabpage_is_valid(tab) and editor.editing_window(tab) ~= nil
        end),
        "the remaining tab should have an editing root"
    )
    fixture.equal(tab, vim.api.nvim_get_current_tabpage())
    fixture.equal(editor.editing_window(tab), vim.api.nvim_get_current_win())
    local new_content = vim.api.nvim_get_current_buf()
    assert(new_content ~= sidebar_buf and vim.api.nvim_buf_get_name(new_content) == "")
    check_attachment(win, ...)
end
local hidden = vim.o.hidden
vim.o.hidden = false
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved text" })
assert(not pcall(vim.cmd.quit))
vim.o.hidden = hidden
fixture.equal(closing_tab, vim.api.nvim_get_current_tabpage())
check_attachment(closing_sidebar, retained_sidebar)
vim.cmd.edit({ bang = true })
vim.cmd.quit()
assert(
    vim.wait(1000, function()
        return not vim.api.nvim_tabpage_is_valid(closing_tab) and sidebar.is_open()
    end),
    ":quit should close a tab whose only remaining window is the sidebar"
)
fixture.equal(original_tab, vim.api.nvim_get_current_tabpage())
fixture.equal(original_content, vim.api.nvim_get_current_win())
check_attachment(retained_sidebar)
assert(not vim.api.nvim_win_is_valid(closing_sidebar))

vim.cmd.tabedit(file)
local overlay_tab = vim.api.nvim_get_current_tabpage()
local overlay_sidebar = assert(editor.sidebar_window(overlay_tab))
fixture.equal(44, vim.api.nvim_win_get_width(overlay_sidebar))
local overlay_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(overlay_buf, 0, -1, false, { "overlay" })
local overlay = vim.api.nvim_open_win(overlay_buf, false, {
    relative = "editor",
    row = 0,
    col = 0,
    width = 8,
    height = 1,
    focusable = true,
})
vim.cmd("quit")
check_editing_root(overlay_tab, overlay_sidebar, retained_sidebar)
assert(vim.api.nvim_win_is_valid(overlay))
fixture.equal({ "overlay" }, vim.api.nvim_buf_get_lines(overlay_buf, 0, -1, false))

vim.api.nvim_set_current_tabpage(original_tab)
vim.cmd("tabonly")
vim.api.nvim_win_close(original_content, false)
check_editing_root(original_tab, retained_sidebar)

-- Closing a sidebar split without destroying its tab closes every view.
vim.cmd.tabnew()
local last_tab = vim.api.nvim_get_current_tabpage()
local last_content = vim.api.nvim_get_current_win()
local last_sidebar = assert(editor.sidebar_window(last_tab))
vim.api.nvim_win_close(last_sidebar, false)
assert(vim.wait(1000, function()
    return not sidebar.is_open() and not vim.api.nvim_win_is_valid(retained_sidebar)
end))
fixture.equal(last_tab, vim.api.nvim_get_current_tabpage())
fixture.equal(last_content, vim.api.nvim_get_current_win())
check_attachment(nil)
vim.cmd("tabclose")
check_attachment(nil)
vim.cmd("tabnew")
check_attachment(nil)
vim.cmd("tabclose")
check_attachment(nil)

require("sess.ui.command").setup()
assert(vim.list_contains(vim.fn.getcompletion("Sess ", "cmdline"), "sidebar"))
fixture.equal(
    { "close", "focus", "open", "toggle" },
    vim.fn.getcompletion("Sess sidebar ", "cmdline")
)
fixture.equal({ "focus" }, vim.fn.getcompletion("Sess sidebar f", "cmdline"))
fixture.equal({}, vim.fn.getcompletion("Sess sidebar focus ", "cmdline"))
local notifications = {}
local original_notify = vim.notify
vim.notify = function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
end
local failed_command = require("sess.ui.command").execute({
    fargs = { "load", "missing-session" },
    bang = false,
    line1 = 1,
    line2 = 1,
})
vim.notify = original_notify
assert(not failed_command)
local failure_count = 0
for _, notification in ipairs(notifications) do
    if notification.message:find("missing%-session", 1, false) then
        failure_count = failure_count + 1
    end
end
assert(failure_count == 1, "command failure should be reported exactly once")

local editing_win = vim.api.nvim_get_current_win()
vim.cmd("Sess sidebar focus")
assert(sidebar.is_open())
local sidebar_win = vim.fn.bufwinid("Sess Sidebar")
assert(vim.api.nvim_get_current_win() == sidebar_win)
vim.api.nvim_set_current_win(editing_win)
vim.cmd("Sess sidebar open")
assert(vim.api.nvim_get_current_win() == editing_win)
vim.cmd("Sess sidebar focus")
assert(vim.api.nvim_get_current_win() == sidebar_win)
vim.cmd("Sess sidebar close")
assert(not sidebar.is_open())
vim.cmd("Sess sidebar close")
assert(not sidebar.is_open())
local win_entered = false
local win_enter_autocmd = vim.api.nvim_create_autocmd("WinEnter", {
    callback = function()
        win_entered = true
    end,
})
vim.cmd("Sess sidebar open")
vim.api.nvim_del_autocmd(win_enter_autocmd)
assert(sidebar.is_open())
assert(vim.api.nvim_get_current_win() == editing_win)
assert(not win_entered, "opening the sidebar should not enter its window")
vim.cmd("Sess sidebar toggle")
assert(not sidebar.is_open())
assert(vim.api.nvim_get_current_win() == editing_win)
vim.cmd("Sess sidebar toggle")
assert(sidebar.is_open())
assert(vim.api.nvim_get_current_win() == editing_win)
vim.cmd("Sess sidebar close")
assert(not sidebar.is_open())

vim.cmd("Sess sidebar")
assert(sidebar.is_open())
assert(vim.api.nvim_get_current_win() == editing_win)
vim.cmd("Sess sidebar")
assert(not sidebar.is_open())

sidebar.configure({ enabled = false })
local disabled_ok, disabled_err = sidebar.open()
assert(not disabled_ok)
assert(disabled_err and disabled_err:find("disabled", 1, true))
local command_ok = require("sess.ui.command").execute({
    fargs = { "sidebar" },
    bang = false,
    line1 = 1,
    line2 = 1,
})
assert(not command_ok)
sidebar.configure({ enabled = true })

vim.cmd("vertical 10split")
assert(sidebar.open())
assert(sidebar.close())
vim.cmd("close")

-- Wiping an attached buffer closes its owned split and rejects reentrant
-- opens through the rest of the wipe event.
assert(sidebar.open())
local wiped_win = vim.api.nvim_get_current_win()
local wiped_buf = vim.api.nvim_win_get_buf(wiped_win)
local reentry_attempted = false
vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = wiped_buf,
    callback = function()
        reentry_attempted = true
        assert(not sidebar.open(), "sidebar cleanup must reject nested open")
    end,
})
vim.api.nvim_buf_delete(wiped_buf, { force = true })
assert(reentry_attempted, "BufWipeout re-entry callback should run")
assert(not vim.api.nvim_win_is_valid(wiped_win))
fixture.equal(nil, editor.sidebar_window())
assert(not sidebar.is_open())
vim.wait(20)

-- Wiping a retired sidebar buffer must not touch the repurposed window.
assert(sidebar.open())
local repurposed = editor.sidebar_window()
local retired_buf = vim.api.nvim_win_get_buf(repurposed)
local next_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(repurposed, next_buf)
vim.api.nvim_buf_delete(retired_buf, { force = true })
assert(not sidebar.is_open())
fixture.equal(nil, editor.sidebar_window())
fixture.equal(next_buf, vim.api.nvim_win_get_buf(repurposed))
