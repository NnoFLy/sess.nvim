local api = require("sess.api")
local messages = {}
vim.notify = function(message)
    messages[#messages + 1] = message
end
vim.keymap.set("n", "<C-Q>z", "<Nop>")
fixture.setup()

assert(vim.fn.maparg("<C-q>", "n") == "")
assert(vim.fn.maparg("<C-q><C-e>", "n") == "")
assert(vim.fn.maparg("<C-q>z", "n") == "<Nop>")
assert(vim.fn.maparg("<C-q>a", "i") == "")

local first_ok, first_err, first = api.session.create(fixture.directory("first"))
assert(first_ok, first_err)
local second_ok, second_err, second = api.session.create(fixture.directory("second"))
assert(second_ok, second_err)
assert(api.session.set_mark(first, "a"))
assert(api.session.set_mark(second, "7"))
assert(api.session.load(second))

local function feed(keys)
    vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

feed("<C-q>a")
assert(api.state.current().id == first.id)
feed("<C-q>7")
assert(api.state.current().id == second.id)
feed("<C-q>x")
assert(api.state.current().id == second.id)
assert(not api.session.get_by_mark("x"))
assert(
    vim.wait(100, function()
        return vim.tbl_contains(messages, "[sess.nvim] mark not found: @x")
    end),
    vim.inspect(messages)
)

fixture.startup([[
check(function()
    local opts = require("sess.api").opts
    local ok, err = opts.setup({ marks = { keymaps = { prefix = "" } } })
    assert(not ok and err:find("marks.keymaps.prefix", 1, true))
    assert(opts.setup({
        store_path = vim.fn.getcwd() .. "/custom",
        auto_resume = false,
        marks = { keymaps = { prefix = "gm" } },
    }))
    assert(vim.fn.maparg("<C-q>a", "n") == "")
    assert(vim.fn.maparg("gma", "n", false, true).desc == "Sess: jump to mark @a")
end)
]])

fixture.startup([[
check(function()
    local api = require("sess.api")
    assert(api.opts.setup({
        store_path = vim.fn.getcwd() .. "/disabled",
        auto_resume = false,
        marks = { enabled = false },
    }))
    assert(vim.fn.maparg("<C-q>a", "n") == "")
    local ok, err, session = api.session.create(vim.fn.getcwd())
    assert(ok, err)
    assert(api.session.set_mark(session, "a"))
    assert(api.session.load("@a"))
end)
]])
