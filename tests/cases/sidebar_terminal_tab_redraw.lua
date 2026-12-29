fixture.setup()
local api = vim.api
local editor = require("sess.editor")
local sidebar = require("sess.ui.sidebar")

local tabs, terminals = {}, {}
for i = 1, 2 do
    if i == 2 then
        vim.cmd.tabnew()
    end
    tabs[i] = api.nvim_get_current_tabpage()
    terminals[i] = api.nvim_get_current_win()
    api.nvim_open_term(0, {})
end
assert(sidebar.open(false))
local panels, widths = {}, {}
for i, tab in ipairs(tabs) do
    panels[i] = assert(editor.sidebar_window(tab))
    widths[i] = api.nvim_win_get_width(terminals[i])
end
assert(panels[1] ~= panels[2])

-- A terminal WinEnter callback can draw before TabEnter runs. Both layouts
-- should already be prepared, including the tab that was inactive at open.
local frames = {}
api.nvim_create_autocmd("WinEnter", {
    callback = function()
        vim.cmd.redraw()
        frames[#frames + 1] = {
            tab = api.nvim_get_current_tabpage(),
            panel = editor.sidebar_window(),
            focus = api.nvim_get_current_win(),
            width = api.nvim_win_get_width(0),
        }
    end,
})

for _, i in ipairs({ 1, 2 }) do
    api.nvim_set_current_tabpage(tabs[i])
    fixture.equal(panels[i], editor.sidebar_window())
end
fixture.equal({
    { tab = tabs[1], panel = panels[1], focus = terminals[1], width = widths[1] },
    { tab = tabs[2], panel = panels[2], focus = terminals[2], width = widths[2] },
}, frames)
