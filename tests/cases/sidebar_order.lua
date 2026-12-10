local sess = require("sess")
assert(sess.setup({
    store_path = fixture.root .. "/store",
    smart_auto_load = "none",
    auto_save = false,
    sidebar = { active_expand = "current", refresh_interval = 60000 },
    tabline = { enabled = false },
}))

local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
local storage = require("sess.storage")
require("sess.ui.command").setup()

assert(sess.next_session())
local moved, move_err = sess.move_session("up")
fixture.equal(false, moved)
fixture.equal("no current session", move_err)
fixture.equal({ "down", "up" }, vim.fn.getcompletion("Sess move ", "cmdline"))
fixture.equal({ "down" }, vim.fn.getcompletion("Sess move d", "cmdline"))

local function key(lhs)
    vim.api.nvim_feedkeys(vim.keycode(lhs), "mx", false)
end

local function order(expected)
    fixture.equal(
        expected,
        vim.tbl_map(function(session)
            return session.id
        end, api.state.active())
    )
end

for _, id in ipairs({ "alpha", "bravo", "charlie" }) do
    assert(api.session.create(fixture.directory(id), { id = id, name = id }))
end
assert(sidebar.open())
local buf = vim.api.nvim_get_current_buf()
for _, lhs in ipairs({ "<C-M-j>", "<C-M-k>", "<C-M-S-j>", "<C-M-S-k>" }) do
    fixture.equal("", vim.fn.maparg(lhs, "n"))
end
vim.keymap.set("n", "<C-M-j>", "<Cmd>Sess next<CR>")
vim.keymap.set("n", "<C-M-k>", function()
    assert(sess.prev_session())
end)
vim.keymap.set("n", "<C-M-S-j>", "<Cmd>Sess move down<CR>")
vim.keymap.set("n", "<C-M-S-k>", function()
    assert(sess.move_session("up"))
end)

local function header(id)
    for index, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find(id, 1, true) then
            return index
        end
    end
    error("missing session header: " .. id)
end

vim.api.nvim_win_set_cursor(0, { header("charlie"), 0 })
key("<C-M-j>")
fixture.equal({ header("alpha"), 0 }, vim.api.nvim_win_get_cursor(0))
fixture.equal("charlie", api.state.current().id)
key("<C-M-k>")
fixture.equal({ header("charlie"), 0 }, vim.api.nvim_win_get_cursor(0))

-- A tab row moves its parent and stays selected after the group moves.
vim.api.nvim_win_set_cursor(0, { header("charlie") + 1, 0 })
key("<C-M-S-k>")
order({ "alpha", "charlie", "bravo" })
assert(header("charlie") < header("bravo"))
fixture.equal({ header("charlie") + 1, 0 }, vim.api.nvim_win_get_cursor(0))
key("<C-M-S-j>")
key("<C-M-S-j>")
order({ "alpha", "bravo", "charlie" })
key("<C-M-S-k>")
order({ "alpha", "charlie", "bravo" })
fixture.equal("charlie", api.state.current().id)

local sidebar_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_cursor(sidebar_win, { header("alpha"), 0 })
vim.cmd.wincmd("p")
local editing_win = vim.api.nvim_get_current_win()
assert(editing_win ~= sidebar_win)
key("<C-M-S-k>")
order({ "charlie", "alpha", "bravo" })
assert(header("charlie") < header("alpha"))
fixture.equal({ header("alpha"), 0 }, vim.api.nvim_win_get_cursor(sidebar_win))
fixture.equal(editing_win, vim.api.nvim_get_current_win())
fixture.equal("charlie", api.state.current().id)
key("<C-M-S-j>")
order({ "alpha", "charlie", "bravo" })
key("<C-M-j>")
fixture.equal("bravo", api.state.current().id)
key("<C-M-j>")
fixture.equal("alpha", api.state.current().id)
key("<C-M-k>")
fixture.equal("bravo", api.state.current().id)
assert(sidebar.is_open())
assert(vim.api.nvim_get_current_buf() ~= buf)
assert(sidebar.close())
key("<C-M-S-k>")
order({ "alpha", "bravo", "charlie" })
fixture.equal("bravo", api.state.current().id)
assert(not sidebar.is_open())
key("<C-M-j>")
fixture.equal("charlie", api.state.current().id)

assert(api.resume.exit())
local ok, err, resume = storage.read_resume()
assert(ok, err)
fixture.equal({ "alpha", "bravo", "charlie" }, resume.active_ids)
fixture.equal("charlie", resume.current_id)
