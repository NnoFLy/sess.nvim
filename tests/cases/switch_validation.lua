fixture.setup()
local api = require("sess.api")
local storage = require("sess.storage")

for _, id in ipairs({ "alpha", "bravo" }) do
    assert(api.session.create(fixture.directory(id), { id = id, name = id }))
end

local validate = storage.validate_snapshot
local checks = {}
storage.validate_snapshot = function(id)
    checks[#checks + 1] = id
    return validate(id)
end
assert(require("sess").next_session())
fixture.equal({ "alpha", "alpha" }, checks)

local path = assert(storage.get_session_path("bravo"))
local snapshot = assert(storage.read_session("bravo"))
local function remove_snapshot()
    fixture.equal(0, vim.fn.delete(path))
end
local saves = 0
vim.api.nvim_create_autocmd("User", {
    pattern = "SessSaved",
    callback = function()
        saves = saves + 1
    end,
})

checks = {}
local ok, err = api.session.load("bravo", {
    hooks = { before_transition = remove_snapshot },
})
assert(not ok and err:find("session file is not readable", 1, true), err)
fixture.equal(0, saves)
fixture.equal({ "bravo", "bravo" }, checks)
fixture.equal("alpha", api.state.current().id)
assert(storage.write_session("bravo", snapshot))

vim.api.nvim_create_autocmd("User", {
    pattern = "SessSaved",
    once = true,
    callback = remove_snapshot,
})
checks = {}
ok, err = api.session.load("bravo")
assert(not ok and err:find("session file is not readable", 1, true), err)
fixture.equal(1, saves)
fixture.equal({ "bravo", "bravo" }, checks)
fixture.equal("alpha", api.state.current().id)
