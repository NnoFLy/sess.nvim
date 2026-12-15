-- Run with :luafile in an isolated Neovim with Sess, Telescope and plenary on runtimepath.
local root = assert(vim.env.SESS_PROBE_ROOT)
vim.o.columns, vim.o.lines = 120, 35
assert(require("sess").setup({
    store_path = root .. "/store",
    auto_resume = false,
    auto_save = false,
}))
local api = require("sess.api")
local function create(name)
    local cwd = root .. "/" .. name
    vim.fn.mkdir(cwd, "p")
    local ok, err, session = api.session.create(cwd, { name = name })
    assert(ok, err)
    return session.id
end

local pinned = create("a-pinned-session-with-a-long-name")
local unpinned = create("short")
create("current") -- The unpinned current session is hidden.
assert(api.session.toggle_pin(pinned))

require("sess.ui.command").setup()
vim.cmd.Sess()
local prompt = vim.api.nvim_get_current_buf()
local picker = assert(require("telescope.actions.state").get_current_picker(prompt))
assert(
    vim.wait(3000, function()
        return picker.manager and picker.manager:num_results() == 2
    end),
    "expected both sessions in Telescope's results"
)
local first = picker.manager:get_entry(1).value.id
local second = picker.manager:get_entry(2).value.id
assert(first == pinned and second == unpinned, "Telescope reordered the pinned session")
require("telescope.actions").close(prompt)
