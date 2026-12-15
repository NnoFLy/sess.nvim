-- Add Sess, Telescope and plenary to runtimepath and run with nvim -l.
local api = vim.api
vim.o.columns, vim.o.lines = 160, 40
assert(require("sess").setup({
    store_path = assert(vim.env.SESS_PROBE_ROOT) .. "/store",
    auto_resume = false,
    auto_save = false,
}))

require("telescope._extensions.sess.pickers").sess({
    layout_strategy = "horizontal",
    layout_config = { preview_cutoff = 100 },
    previewer = require("telescope.previewers").new_buffer_previewer({
        define_preview = function() end,
    }),
})

local prompt = api.nvim_get_current_buf()
local picker = require("telescope.actions.state").get_current_picker(prompt)
local preview = assert(picker.preview_win, "expected a preview at wide layout")
assert(api.nvim_win_is_valid(preview))

picker.previewer = nil
picker:full_layout_update()
assert(
    vim.wait(1000, function()
        return not api.nvim_win_is_valid(preview)
    end),
    "expected the layout update to close the preview"
)

local mapping = vim.fn.maparg("<C-/>", "i", false, true)
assert(mapping.callback, "missing Telescope insert-mode help mapping")()
assert(vim.fn.bufwinid("_TelescopeWhichKey") ~= -1, "Telescope keymap help did not open")
assert(api.nvim_get_current_buf() == prompt, "keymap help changed picker focus")
print("PASS Telescope keymap help after preview closes")
