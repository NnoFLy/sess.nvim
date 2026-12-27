assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    sidebar = { active_expand = "current", refresh_interval = 60000 },
    tabline = { enabled = false },
}))
assert(require("sess.api").session.create(fixture.directory("project"), { name = "project" }))
vim.cmd.file("example.lua")
local file = vim.api.nvim_get_current_win()
vim.cmd.vnew()
local terminal = vim.api.nvim_get_current_win()
local job = vim.fn.jobstart({ "/bin/sh", "-c", "read -r" }, { term = true })
assert(job > 0)
vim.api.nvim_set_current_win(file)
assert(require("sess.ui.sidebar").open(false))
local buf = vim.fn.bufnr("Sess Sidebar")
local ns = vim.api.nvim_get_namespaces()["sess-sidebar"]
local function contains(text)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find(text, 1, true)
end
assert(vim.wait(1000, function()
    return contains(" sh  ●")
end))
assert(contains("1: example.lua"))
assert(not contains("attached"))

-- A terminal split shares its tab row with the file split. On focus the
-- standalone terminal row disappears without repainting the heading or separator.
local heading = vim.api.nvim_buf_get_extmarks(buf, ns, { 0, 0 }, { 0, -1 }, {})[1]
assert(heading)
local bottom = vim.api.nvim_buf_line_count(buf) - 1
local anchor = vim.api.nvim_buf_get_extmarks(buf, ns, { bottom, 0 }, -1, {})[1]
assert(anchor)
local edits = {}
assert(vim.api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, first)
        edits[#edits + 1] = first
    end,
}))
local function assert_local_update()
    assert(#edits > 0, "expected the terminal rows to change")
    for _, first in ipairs(edits) do
        assert(first > 0, "terminal focus rewrote the sidebar heading")
    end
    edits = {}
    fixture.equal({ 0, heading[3] }, vim.api.nvim_buf_get_extmark_by_id(buf, ns, heading[1], {}))
    fixture.equal(
        { vim.api.nvim_buf_line_count(buf) - 1, 0 },
        vim.api.nvim_buf_get_extmark_by_id(buf, ns, anchor[1], {})
    )
end
vim.api.nvim_set_current_win(terminal)
assert(vim.wait(1000, function()
    return contains("1:  sh  ●")
end))
assert(not contains("attached"))
assert_local_update()
vim.api.nvim_set_current_win(file)
assert(vim.wait(1000, function()
    return contains("1: example.lua") and contains(" sh  ●")
end))
assert_local_update()
vim.fn.jobstop(job)
