fixture.setup()

local editor = require("sess.editor")
vim.cmd("rightbelow vsplit")
local view = editor.capture()
view.tabs[1].layout[3] = { 1, 3 }
local move_separator = vim.fn.win_move_separator
vim.fn.win_move_separator = function()
    error("injected width failure")
end

local diagnostics = editor.restore(view)
vim.fn.win_move_separator = move_separator

assert(#diagnostics == 1, vim.inspect(diagnostics))
assert(diagnostics[1]:match("failed to restore window"), diagnostics[1])
assert(diagnostics[1]:match("injected width failure"), diagnostics[1])
