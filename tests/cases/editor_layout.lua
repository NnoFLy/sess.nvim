fixture.setup()

local editor = require("sess.editor")
local first = vim.api.nvim_get_current_win()
vim.cmd("vsplit")
local second = vim.api.nvim_get_current_win()

local view = editor.capture()
assert(#view.tabs == 1)
assert(view.tabs[1].layout[1] == "row")
assert(#view.tabs[1].layout[2] == 2)

vim.w[second].sess_transient_ui = true
view = editor.capture()
assert(#view.tabs == 1)
assert(vim.deep_equal(view.tabs[1].layout, { "leaf", first }))

vim.w[first].sess_transient_ui = true
view = editor.capture()
assert(#view.tabs == 0, "an entirely transient layout must be omitted")

vim.w[first].sess_transient_ui = nil
vim.api.nvim_set_current_win(first)
vim.cmd("only")
vim.o.columns = 100
vim.o.lines = 28
vim.o.laststatus = 0
vim.o.cmdheight = 1
vim.o.equalalways = false

vim.cmd("rightbelow vsplit")
local right = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_width(right, 30)
vim.api.nvim_set_current_win(first)
vim.cmd("rightbelow split")
local bottom = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_height(bottom, 9)
vim.api.nvim_set_current_win(first)
vim.cmd("rightbelow vsplit")
local top_right = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_width(top_right, 20)

-- The root's left child spans 69 columns, including the separator in its
-- nested row. Separators between siblings are not part of their weights.
fixture.equal({
    "row",
    {
        {
            "col",
            {
                { "row", { { "leaf", first }, { "leaf", top_right } }, { 48, 20 } },
                { "leaf", bottom },
            },
            { 17, 9 },
        },
        { "leaf", right },
    },
    { 69, 30 },
}, editor.capture().tabs[1].layout)
