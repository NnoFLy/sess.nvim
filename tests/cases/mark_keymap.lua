local api = require("sess.api")
local sess = require("sess")

assert(sess.setup({
    store_path = fixture.root .. "/store",
    smart_auto_load = "none",
    auto_save = false,
    keymap = { edit_marks = "<C-e>" },
    marks = { keymaps = { prefix = "gm", set_mark = "s", edit_marks = "e" } },
}))

local first_ok, first_err, first =
    api.session.create(fixture.directory("first"), { name = "first" })
assert(first_ok, first_err)
local second_ok, second_err, second =
    api.session.create(fixture.directory("second"), { name = "second" })
assert(second_ok, second_err)
assert(api.session.set_mark(first, "a"))
assert(api.session.load(second))

local function feed(keys)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "xt", false)
    vim.wait(10)
end

local getcharstr = vim.fn.getcharstr
local function input(value)
    vim.fn.getcharstr = function()
        return value
    end
end

input("a")
feed("gm")
assert(api.state.current().id == first.id)

input("b")
feed("gms")
local marked_ok, marked_err, marked = api.session.get_by_mark("b")
assert(marked_ok, marked_err)
assert(marked.id == first.id)

vim.fn.getcharstr = function()
    error("edit mapping should not read another key")
end
feed("gme")
assert(vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).relative ~= "")
feed("<Esc>")

input("e")
feed("gm")
assert(vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).relative ~= "")
feed("<Esc>")

vim.fn.getcharstr = getcharstr

fixture.startup([[
check(function()
    local api = require("sess.api")
    vim.keymap.set("n", "<C-q>", "<Nop>")
    assert(api.opts.setup({
        store_path = vim.fn.getcwd() .. "/disabled",
        smart_auto_load = "none",
        marks = { enabled = false },
    }))
    assert(api.opts.get().marks.enabled == false)
    assert(vim.fn.maparg("<C-q>", "n") == "<Nop>")
    assert(vim.fn.maparg("<C-q><C-q>", "n") == "")
    assert(vim.fn.maparg("<C-q><C-e>", "n") == "")
    local ok, err, session = api.session.create(vim.fn.getcwd())
    assert(ok, err)
    assert(api.session.set_mark(session, "a"))
end)
]])
