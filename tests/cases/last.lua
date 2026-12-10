fixture.setup()

local api = require("sess.api")
local storage = require("sess.storage")
local state = require("sess.state")

local _, _, a = api.session.create(fixture.directory("a"), { name = "a" })
local _, _, b = api.session.create(fixture.directory("b"), { name = "b" })
local _, _, c = api.session.create(fixture.directory("c"), { name = "c" })

-- Make the persisted ordering explicit, independent of wall-clock resolution.
for item, last_used_at in pairs({ [a.id] = 100, [b.id] = 200, [c.id] = 300 }) do
    local metadata = assert(storage.read_metadata(item))
    metadata.last_used_at = last_used_at
    assert(storage.write_metadata(item, metadata))
end

-- A fresh process has a current session after smart auto-load but no in-memory
-- previous session. :Sess last should use the persisted order in that case.
state.set_prev_session(nil)
vim.notify = function() end
require("sess.ui.command").setup()
vim.cmd("Sess last")
fixture.equal(b.id, api.state.current().id)
fixture.equal(c.id, api.state.prev().id)

-- Once a previous session exists, retain the original toggle behavior.
vim.cmd("Sess last")
fixture.equal(c.id, api.state.current().id)
fixture.equal(b.id, api.state.prev().id)

vim.cmd("Sess unload")
fixture.equal(b.id, api.state.current().id)
fixture.equal(nil, api.state.prev())
local ok, err = api.session.last()
fixture.equal(false, ok)
fixture.equal("no previous session", err)
vim.cmd("Sess last")
fixture.equal(b.id, api.state.current().id)
assert(api.resume.exit())
assert(api.resume.startup("all"))
fixture.equal(b.id, api.state.current().id)
fixture.equal(nil, api.state.prev())
ok, err = api.session.last()
fixture.equal(false, ok)
fixture.equal("no previous session", err)
assert(api.session.load(c))
vim.cmd("Sess last")
fixture.equal(b.id, api.state.current().id)

local setup = [[
assert(require("sess").setup({
    store_path = vim.env.SESS_TEST_ROOT .. "/restart-store",
    smart_auto_load = "all",
    auto_save = false,
}))
local api = require("sess.api")
]]
fixture.startup(setup .. [[
vim.api.nvim_create_autocmd("VimEnter", { callback = function() vim.schedule(function()
    check(function()
        for _, id in ipairs({ "a", "b", "c" }) do
            local path = vim.env.SESS_TEST_ROOT .. "/" .. id
            vim.fn.mkdir(path, "p")
            assert(api.session.create(path, { id = id }))
        end
        assert(api.session.load("b"))
        assert(api.session.load("a"))
        assert(api.state.prev().id == "b")
    end)
end) end })
]])

fixture.startup(setup .. [[
require("sess.ui.command").setup()
vim.api.nvim_create_autocmd("User", {
    pattern = "SessLoaded",
    callback = function(event)
        if event.data.current.id == "a" then
            local previous = api.state.prev()
            vim.schedule(function() check(function()
                assert(api.state.current().id == "a")
                vim.cmd("Sess last")
                assert(api.state.current().id == "b", "expected the previous session from before restart")
                assert(previous and previous.id == "b", "previous session should be visible to observers")
                vim.cmd("Sess last")
                assert(api.state.current().id == "a")
            end) end)
            return true
        end
    end,
})
]])

fixture.startup(setup .. [[
vim.api.nvim_create_autocmd("User", {
    pattern = "SessLoaded",
    callback = function(event)
        if event.data.current.id == "a" then
            vim.schedule(function() check(function()
                assert(api.session.unload())
                assert(api.state.current().id == "b")
                assert(api.state.prev() == nil)
                local ok, err, record = api.resume.exit()
                assert(ok, err)
                assert(record.current_id == "b" and record.previous_id == nil)
                assert(api.session.load("a"))
                assert(api.session.load("b"))
                local storage = require("sess.storage")
                assert(storage.write_session("a", "invalid snapshot"))
            end) end)
            return true
        end
    end,
})
]])

fixture.startup(setup .. [[
vim.api.nvim_create_autocmd("User", {
    pattern = "SessLoaded",
    callback = function(event)
        if event.data.current.id == "b" then
            local previous = api.state.prev()
            vim.schedule(function() check(function()
                assert(api.state.current().id == "b")
                assert(previous == nil, "malformed previous snapshot should be skipped")
                assert(api.state.prev() == nil)
            end) end)
            return true
        end
    end,
})
]])
