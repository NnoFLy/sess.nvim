fixture.setup()
require("sess.ui.sidebar")

-- Neovim closes the buffer automatically when its default shell exits successfully.
vim.o.shell = "/bin/sh"
vim.cmd.terminal()
local buf = vim.api.nvim_get_current_buf()
vim.v.errmsg = ""
vim.api.nvim_chan_send(vim.b[buf].terminal_job_id, "exit\n")

assert(
    vim.wait(1000, function()
        return not vim.api.nvim_buf_is_valid(buf)
    end),
    "the terminal buffer did not close"
)
fixture.equal("", vim.v.errmsg)
