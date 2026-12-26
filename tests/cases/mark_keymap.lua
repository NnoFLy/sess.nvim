local api = require("sess.api")
local messages = {}
vim.notify = function(message)
    messages[#messages + 1] = message
end
vim.keymap.set("n", "<C-Q>z", "<Nop>")
vim.keymap.set("n", "<C-Q><C-B>z", "<Nop>")
fixture.setup()

assert(vim.fn.maparg("<C-q>", "n") == "")
assert(vim.fn.maparg("<C-q><C-e>", "n") == "")
assert(vim.fn.maparg("<C-q>z", "n") == "<Nop>")
assert(vim.fn.maparg("<C-q><C-b>z", "n") == "<Nop>")
assert(vim.fn.maparg("<C-q>a", "i") == "")
assert(vim.fn.maparg("<C-q><C-b>a", "i") == "")

local function feed(keys)
    vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

local function expect_message(message)
    assert(
        vim.wait(100, function()
            return vim.tbl_contains(messages, "[sess.nvim] " .. message)
        end),
        vim.inspect(messages)
    )
end

feed("<C-q>x")
expect_message("no current session")
assert(not api.session.get_by_mark("x"))

local first_ok, first_err, first = api.session.create(fixture.directory("first"))
assert(first_ok, first_err)
local second_ok, second_err, second = api.session.create(fixture.directory("second"))
assert(second_ok, second_err)
assert(api.session.set_mark(first, "a"))
assert(api.session.set_mark(second, "7"))
assert(api.session.load(second))

local function expect_owner(mark, session)
    local ok, err, owner = api.session.get_by_mark(mark)
    assert(ok, err)
    assert(owner.id == session.id)
end

feed("<C-q>a")
assert(api.state.current().id == first.id)
feed("<C-q>7")
assert(api.state.current().id == second.id)
feed("<C-q>x")
assert(api.state.current().id == second.id)
expect_owner("x", second)
assert(api.session.load(first))
feed("<C-q>x")
assert(api.state.current().id == second.id)

feed("<C-q><C-b>y")
expect_owner("y", second)
assert(api.session.load(first))
local confirms = 0
vim.fn.confirm = function(prompt)
    assert(prompt:find("Replace mark @y", 1, true))
    confirms = confirms + 1
    return confirms == 1 and 2 or 1
end
feed("<C-q><C-b>y")
expect_owner("y", second)
feed("<C-q><C-b>y")
expect_owner("y", first)
assert(confirms == 2)
assert(api.state.current().id == first.id)

local storage = require("sess.storage")
local registry = assert(storage.read_marks())
registry.s = "stale-session"
assert(storage.write_marks(registry))
local _, stale_err = api.session.get_by_mark("s")
feed("<C-q>s")
expect_message(stale_err)
fixture.equal(registry, assert(storage.read_marks()))
assert(api.state.current().id == first.id)

local mark_path = fixture.root .. "/store/marks.json"
local corrupt_contents = { "not JSON" }
assert(vim.fn.writefile(corrupt_contents, mark_path) == 0)
local _, corrupt_err = storage.read_marks()
feed("<C-q>c")
expect_message(corrupt_err)
fixture.equal(corrupt_contents, vim.fn.readfile(mark_path))

fixture.startup([[
check(function()
    local opts = require("sess.api").opts
    local ok, err = opts.setup({ marks = { keymaps = { prefix = "" } } })
    assert(not ok and err:find("marks.keymaps.prefix", 1, true))
    ok, err = opts.setup({ marks = { keymaps = { set_prefix = "" } } })
    assert(not ok and err:find("marks.keymaps.set_prefix", 1, true))
    assert(opts.setup({
        store_path = vim.fn.getcwd() .. "/custom",
        auto_resume = false,
        marks = { keymaps = { prefix = "gm", set_prefix = "gM" } },
    }))
    assert(vim.fn.maparg("<C-q>a", "n") == "")
    assert(vim.fn.maparg("<C-q><C-b>a", "n") == "")
    assert(vim.fn.maparg("gma", "n", false, true).desc == "Sess: jump to mark @a")
    assert(vim.fn.maparg("gMa", "n", false, true).desc == "Sess: set mark @a")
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
    assert(vim.fn.maparg("<C-q><C-b>a", "n") == "")
    local ok, err, session = api.session.create(vim.fn.getcwd())
    assert(ok, err)
    assert(api.session.set_mark(session, "a"))
    assert(api.session.load("@a"))
end)
]])
