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
vim.fn.maparg("gh", "n", false, true).callback()
local help_text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
assert(help_text:match("Y +Copy full session cwd"))
assert(help_text:match("YY +Rename selected tab or session"))
assert(help_text:match("gh +Open this help"))
assert(help_text:match("zi +Inspect agent status and evidence"))
assert(help_text:find("Accept clicked row", 1, true))
assert(not help_text:find("<C-r>", 1, true))
vim.fn.maparg("q", "n", false, true).callback()

-- A failed transient suspend keeps the visible owner active and polling.
local editor = require("sess.editor")
local suspend_window = vim.api.nvim_get_current_win()
local original_win_close = vim.api.nvim_win_close
vim.api.nvim_win_close = function(win, force)
    if win == suspend_window then
        error("injected sidebar close failure")
    end
    return original_win_close(win, force)
end
local suspend_path = vim.fn.tempname()
local suspended, suspend_err = editor.write_snapshot(suspend_path)
vim.api.nvim_win_close = original_win_close
assert(not suspended)
assert(suspend_err and suspend_err:find("suspend", 1, true))
assert(sidebar.is_open())
assert(sidebar.refresh())
vim.fn.delete(suspend_path)

-- A failed transient resume must keep the logical sidebar open so a later
-- refresh can recreate its window instead of forcing a fresh sidebar state.
local failed_snapshot_path = vim.fn.tempname()
local original_open_win = vim.api.nvim_open_win
vim.api.nvim_open_win = function()
    error("injected sidebar split failure")
end
local resumed, resume_err = editor.write_snapshot(failed_snapshot_path)
vim.api.nvim_open_win = original_open_win
assert(not resumed)
assert(resume_err and resume_err:find("transient UI resume failed", 1, true))
local retried, retry_err = sidebar.refresh()
assert(retried, retry_err)
vim.fn.delete(failed_snapshot_path)

local snapshot_path = vim.fn.tempname()
local snapshot_ok, snapshot_err = require("sess.editor").write_snapshot(snapshot_path)
assert(snapshot_ok, snapshot_err)
assert(sidebar.is_open())
local snapshot = table.concat(vim.fn.readfile(snapshot_path), "\n")
assert(not snapshot:find("ACTIVE SESSIONS", 1, true))
vim.fn.delete(snapshot_path)

vim.cmd("tabnew")
assert(sidebar.is_open())
local has_tab_sidebar = false
local tab_sidebar_win
for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.b[buf].sess_transient_ui then
        has_tab_sidebar = true
        tab_sidebar_win = win
    end
end
assert(has_tab_sidebar)
-- Following a tab must not move focus away from the new tab's content window.
assert(not vim.b[vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win())].sess_transient_ui)
-- Restore the attachment if another plugin replaced the sidebar buffer.
local replacement_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(tab_sidebar_win, replacement_buf)
assert(sidebar.refresh())
assert(vim.api.nvim_win_get_buf(tab_sidebar_win) == sidebar_buf)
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
vim.cmd("tabclose")
assert(sidebar.is_open())
fixture.equal(55, vim.api.nvim_win_get_width(vim.fn.bufwinid("Sess Sidebar")))

local original_tab = vim.api.nvim_get_current_tabpage()
local original_content = vim.api.nvim_get_current_win()
local file = fixture.root .. "/sidebar-file.txt"
vim.fn.writefile({ "file window" }, file)
vim.cmd.tabedit(file)
local closing_tab = vim.api.nvim_get_current_tabpage()
vim.cmd("split")
vim.cmd("close")
vim.wait(20)
assert(vim.api.nvim_tabpage_is_valid(closing_tab))
vim.api.nvim_win_set_width(vim.fn.bufwinid("Sess Sidebar"), 44)
vim.cmd("quit")
assert(
    vim.wait(1000, function()
        return not vim.api.nvim_tabpage_is_valid(closing_tab)
    end),
    "closing the last editing window should close its tab"
)
assert(sidebar.is_open())
fixture.equal(original_tab, vim.api.nvim_get_current_tabpage())
fixture.equal(original_content, vim.api.nvim_get_current_win())
fixture.equal(44, vim.api.nvim_win_get_width(vim.fn.bufwinid("Sess Sidebar")))

vim.cmd.tabedit(file)
local overlay_tab = vim.api.nvim_get_current_tabpage()
local overlay_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(overlay_buf, 0, -1, false, { "overlay" })
vim.api.nvim_open_win(overlay_buf, false, {
    relative = "editor",
    row = 0,
    col = 0,
    width = 8,
    height = 1,
    focusable = false,
})
vim.cmd("quit")
assert(
    vim.wait(1000, function()
        return not vim.api.nvim_tabpage_is_valid(overlay_tab)
    end),
    "closing the last editing window should close its tab even with a display overlay"
)
assert(vim.api.nvim_buf_is_loaded(overlay_buf))
fixture.equal({ "overlay" }, vim.api.nvim_buf_get_lines(overlay_buf, 0, -1, false))
assert(sidebar.is_open())
fixture.equal(original_content, vim.api.nvim_get_current_win())
fixture.equal(44, vim.api.nvim_win_get_width(vim.fn.bufwinid("Sess Sidebar")))

vim.api.nvim_win_close(original_content, false)
assert(
    vim.wait(1000, function()
        return #vim.api.nvim_tabpage_list_wins(original_tab) == 2
    end),
    "the last tab should have a new editing window"
)
assert(sidebar.is_open())
local new_content = vim.api.nvim_get_current_buf()
assert(new_content ~= sidebar_buf and vim.api.nvim_buf_get_name(new_content) == "")
fixture.equal(44, vim.api.nvim_win_get_width(vim.fn.bufwinid("Sess Sidebar")))

assert(sidebar.close())
assert(not sidebar.is_open())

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

-- Wiping the sidebar buffer must close its owned window without leaving an
-- orphan split. A failed cleanup keeps ownership and reports the diagnostic.
assert(sidebar.open())
local wiped_win = vim.api.nvim_get_current_win()
local wiped_buf = vim.api.nvim_win_get_buf(wiped_win)
local original_win_close = vim.api.nvim_win_close
local replacement_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(wiped_win, replacement_buf)
vim.api.nvim_win_close = function(win, force)
    if win == wiped_win then
        error("injected buffer-wipe close failure")
    end
    return original_win_close(win, force)
end
local notifications = {}
local original_notify = vim.notify
vim.notify = function(message, level)
    notifications[#notifications + 1] = { message = message, level = level }
end
local wiped, wipe_err = pcall(vim.api.nvim_buf_delete, wiped_buf, { force = true })
vim.notify = original_notify
vim.api.nvim_win_close = original_win_close
assert(wiped, wipe_err)
assert(sidebar.is_open())
assert(vim.api.nvim_win_is_valid(wiped_win))
local wipe_diagnostic = false
for _, notification in ipairs(notifications) do
    if notification.message:find("after buffer wipe", 1, true) then
        wipe_diagnostic = true
    end
end
assert(wipe_diagnostic, "buffer-wipe close failure should be reported")
assert(sidebar.refresh())
assert(sidebar.close())

assert(sidebar.open())
local orphan_check_win = vim.api.nvim_get_current_win()
local orphan_check_buf = vim.api.nvim_win_get_buf(orphan_check_win)
local orphan_replacement_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(orphan_check_win, orphan_replacement_buf)
local reentry_attempted = false
local reentry_opened = false
local reentry_autocmd = vim.api.nvim_create_autocmd("WinClosed", {
    callback = function(args)
        if tonumber(args.match) == orphan_check_win then
            reentry_attempted = true
            reentry_opened = sidebar.open() == true
        end
    end,
})
vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = orphan_check_buf,
    callback = function()
        vim.api.nvim_exec_autocmds("WinClosed", { pattern = tostring(orphan_check_win) })
    end,
})
vim.api.nvim_buf_delete(orphan_check_buf, { force = true })
vim.api.nvim_del_autocmd(reentry_autocmd)
assert(reentry_attempted, "WinClosed re-entry callback should run")
assert(not reentry_opened, "sidebar cleanup must reject nested open")
assert(not vim.api.nvim_win_is_valid(orphan_check_win))
assert(not sidebar.is_open())
local transient_windows = {}
for _, tabpage in ipairs(vim.api.nvim_list_tabpages()) do
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
        local buf = vim.api.nvim_win_get_buf(win)
        if vim.b[buf].sess_transient_ui then
            transient_windows[#transient_windows + 1] = win
        end
    end
end
assert(#transient_windows == 0, "buffer wipe must not leave an orphan sidebar window")
