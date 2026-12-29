fixture.setup()
local api = vim.api
local sidebar = require("sess.ui.sidebar")
local editor = require("sess.editor")
local sessions = require("sess.api").session
assert(sessions.create(fixture.directory("project"), { name = "project" }))
local file_tab = api.nvim_get_current_tabpage()
local file = api.nvim_get_current_win()
assert(sidebar.open(false))
local file_sidebar = vim.fn.bufwinid("Sess Sidebar")

vim.cmd.tabnew()
local terminal_tab = api.nvim_get_current_tabpage()
local terminal = api.nvim_get_current_win()
local terminal_sidebar = assert(editor.sidebar_window(terminal_tab))
local width = api.nvim_win_get_width(terminal)
local job = vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true })
assert(job > 0)
assert(terminal_sidebar ~= terminal)
fixture.equal(width, api.nvim_win_get_width(terminal))

-- Switching tabs does not move either sidebar view or resize the terminal.
assert(file_sidebar ~= terminal_sidebar)
fixture.equal(file_sidebar, editor.sidebar_window(file_tab))
fixture.equal(terminal_sidebar, editor.sidebar_window(terminal_tab))
fixture.equal(terminal_sidebar, editor.sidebar_window())
local panel_width = api.nvim_win_get_width(terminal_sidebar)
api.nvim_set_current_tabpage(file_tab)
fixture.equal(file, api.nvim_get_current_win())
fixture.equal(file_sidebar, editor.sidebar_window())
fixture.equal(terminal_sidebar, editor.sidebar_window(terminal_tab))
fixture.equal(2, #api.nvim_tabpage_list_wins(terminal_tab))
fixture.equal(width, api.nvim_win_get_width(terminal))

-- A WinEnter handler can redraw before TabEnter runs. The destination
-- must already have the sidebar in that first frame.
local entering
local observer = api.nvim_create_autocmd("WinEnter", {
    callback = function()
        if api.nvim_get_current_win() == terminal then
            entering = { vim.fn.bufwinid("Sess Sidebar"), api.nvim_win_get_width(terminal) }
        end
    end,
})
api.nvim_set_current_tabpage(terminal_tab)
api.nvim_del_autocmd(observer)
fixture.equal({ terminal_sidebar, width }, entering)
fixture.equal(terminal, api.nvim_get_current_win())
fixture.equal(terminal_sidebar, vim.fn.bufwinid("Sess Sidebar"))
fixture.equal(panel_width, api.nvim_win_get_width(terminal_sidebar))
fixture.equal(width, api.nvim_win_get_width(terminal))

-- Saving captures neither the active nor the inactive sidebar view.
local closes = 0
api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(terminal_sidebar),
    callback = function()
        closes = closes + 1
    end,
})
local sidebar_buf = api.nvim_win_get_buf(terminal_sidebar)
local captured = editor.capture()
assert(not captured.buffers[sidebar_buf])
for _, tab in ipairs(captured.tabs) do
    fixture.equal(1, vim.tbl_count(tab.windows))
end
local saved, err = sessions.save()
assert(saved, err)
fixture.equal(terminal_sidebar, editor.sidebar_window())
fixture.equal(0, closes)
fixture.equal(4, #api.nvim_list_wins())
-- A terminal integration can close its view on exit. The sidebar must not
-- keep the now-empty terminal tab open.
api.nvim_create_autocmd("TermClose", {
    buffer = api.nvim_win_get_buf(terminal),
    once = true,
    callback = function()
        vim.schedule(function()
            if api.nvim_win_is_valid(terminal) then
                api.nvim_win_close(terminal, false)
            end
        end)
    end,
})
assert(vim.fn.jobstop(job) == 1)
assert(
    vim.wait(1000, function()
        return not api.nvim_tabpage_is_valid(terminal_tab) and sidebar.is_open()
    end),
    "closing the killed terminal's last split should close the terminal tab"
)
fixture.equal(1, closes)
fixture.equal(file_tab, api.nvim_get_current_tabpage())
fixture.equal(file, api.nvim_get_current_win())
fixture.equal(file_sidebar, editor.sidebar_window())
fixture.equal(sidebar_buf, api.nvim_win_get_buf(file_sidebar))
assert(sidebar.close())
