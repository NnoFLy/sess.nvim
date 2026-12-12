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
