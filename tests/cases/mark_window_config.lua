local opts = require("sess.api.opts")
local storage_path = fixture.root .. "/should-not-exist"

local ok, err = opts.setup({
    store_path = storage_path,
    mark_window = { win_options = { unknown = true } },
})
assert(not ok and err:match("unknown"))
assert(vim.fn.isdirectory(storage_path) == 0)

local invalid_keymap, invalid_keymap_err = opts.setup({
    store_path = fixture.root .. "/invalid-keymap",
    mark_window = { keymap = { delete = "" } },
})
assert(not invalid_keymap and invalid_keymap_err:match("keymap"))
assert(vim.fn.isdirectory(fixture.root .. "/invalid-keymap") == 0)

local conflicting, conflicting_err = opts.setup({
    store_path = fixture.root .. "/conflicting-keymap",
    mark_window = { keymap = { delete = "u" } },
})
assert(not conflicting and conflicting_err:match("conflict"))
assert(vim.fn.isdirectory(fixture.root .. "/conflicting-keymap") == 0)

local global_conflicting, global_conflicting_err = opts.setup({
    store_path = fixture.root .. "/global-conflicting-keymap",
    keymap = { set_mark = "x", edit_marks = "x" },
})
assert(not global_conflicting and global_conflicting_err:match("conflict"))
assert(vim.fn.isdirectory(fixture.root .. "/global-conflicting-keymap") == 0)

for _, case in ipairs({
    { marks = false, err = "marks must be a table" },
    { marks = { enabled = "false" }, err = "marks.enabled must be boolean" },
    { marks = { keymaps = false }, err = "marks.keymaps must be a table" },
    { marks = { keymaps = { edit_marks = "" } }, err = "marks.keymaps.edit_marks" },
    { marks = { keymaps = { set_mark = "x", edit_marks = "x" } }, err = "conflict" },
}) do
    local valid, marks_err = opts.setup({ store_path = storage_path, marks = case.marks })
    assert(not valid and marks_err:find(case.err, 1, true), marks_err)
    assert(vim.fn.isdirectory(storage_path) == 0)
end

local defaults = opts.get().marks
assert(defaults.enabled)
fixture.equal({ prefix = "<C-q>", set_mark = "<C-q>", edit_marks = "<C-e>" }, defaults.keymaps)

assert(opts.setup({
    store_path = fixture.root .. "/store",
    smart_auto_load = "none",
    auto_save = false,
    keymap = { prefix = "gm" },
    mark_window = {
        position = "left_top",
        win_options = { cursorline = false },
        keymap = { open = "<C-y>" },
    },
}))
local configured = opts.get()
assert(configured.marks.enabled)
assert(configured.marks.keymaps.prefix == "gm")
assert(configured.marks.keymaps.set_mark == "<C-q>")
assert(configured.marks.keymaps.edit_marks == "<C-y>")
assert(configured.mark_window.position == "left_top")
assert(configured.mark_window.width == 48)
assert(configured.mark_window.win_options.cursorline == false)
assert(configured.mark_window.keymap.open == "<C-y>")
assert(configured.mark_window.keymap.delete == "d")
configured.mark_window.win_options.cursorline = true
assert(opts.get().mark_window.win_options.cursorline == false)
