-- Each startup is a fresh Neovim process sharing only the session store.
local root = fixture.root
local a = fixture.directory("project-1")
local b = fixture.directory("project-2")
local c = fixture.directory("project-3")
local child = fixture.directory("project-1/child")
local legacy = root .. "/store/resume.json"
local function launch(cwd, args, body)
    return fixture.startup(
        [[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/store", tabline = { enabled = false } }))
local api = require("sess.api")
local function ids()
    return vim.tbl_map(function(item) return item.id end, api.state.active())
end
]]
            .. "after_startup(function()\n"
            .. body
            .. "\nend)",
        args,
        nil,
        { cwd = cwd, plugins = true }
    )
end
-- Pre-existing saved session for project-2 and an unused legacy global record.
fixture.startup([[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/store", auto_resume = false }))
after_startup(function()
    local api = require("sess.api")
    assert(api.session.create(root .. "/project-2", { id = "b" }))
    assert(api.session.create(root .. "/project-3", { id = "c" }))
end)
]])
local legacy_bytes = '{"version":1,"active_ids":["c"],"current_id":"c"}'
assert(vim.fn.writefile({ legacy_bytes }, legacy, "b") == 0)

launch(
    root,
    { a },
    [[
assert(api.state.current().metadata.cwd == root .. "/project-1")
assert(#ids() == 1)
vim.fn.writefile({ api.state.current().id }, root .. "/a-id")
vim.cmd.Sess({ "load", root .. "/project-2" })
assert(api.state.current().id == "b")
vim.fn.writefile({ "project-2 context" }, root .. "/project-2/file.txt")
vim.cmd.edit(root .. "/project-2/file.txt")
vim.cmd.cd(root .. "/project-3")
vim.cmd.tcd(root .. "/project-3")
vim.cmd.lcd(root .. "/project-3")
]]
)
local function record(anchor)
    return vim.json.decode(table.concat(vim.fn.readfile(fixture.workspace_path(anchor)), "\n"))
end
local a_id = vim.fn.readfile(root .. "/a-id")[1]
fixture.equal({ a_id, "b" }, record(a).active_ids)
fixture.equal("b", record(a).current_id)
fixture.equal(a_id, record(a).previous_id)
assert(vim.fn.filereadable(fixture.workspace_path(b)) == 0)
assert(vim.fn.filereadable(fixture.workspace_path(c)) == 0)

local restored = [[
local a_id = vim.fn.readfile(root .. "/a-id")[1]
assert(vim.deep_equal({ a_id, "b" }, ids()))
assert(api.state.current().id == "b")
assert(vim.api.nvim_get_current_line() == "project-2 context")
]]
launch(a, {}, restored .. [[
vim.cmd.Sess({ "last" })
assert(api.state.current().id == a_id)
vim.cmd.Sess({ "last" })
assert(api.state.current().id == "b")
]])
launch(a, { "." }, restored)
launch(
    b,
    {},
    [[
assert(vim.deep_equal({ "b" }, ids()))
assert(api.session.load("c"))
assert(api.session.load("b"))
]]
)
launch(c, {}, [[assert(vim.deep_equal({ "c" }, ids()))]])
launch(
    child,
    {},
    [[
assert(#ids() == 1 and api.state.current().metadata.cwd == root .. "/project-1/child")
]]
)

launch(a, {}, restored .. [[
assert(api.session.unload("b"))
assert(api.session.load(root .. "/project-2"))
assert(vim.deep_equal({ a_id, "b" }, ids()), "manual load imported another workspace")
assert(api.session.unload(a_id))
]])
fixture.equal({ "b" }, record(a).active_ids)
launch(
    root,
    { a },
    [[
assert(vim.deep_equal({ "b" }, ids()))
assert(api.session.unload())
-- Unloading the current session can select its saved, inactive previous.
if api.state.current() then assert(api.session.unload()) end
]]
)
fixture.equal({}, record(a).active_ids)
launch(a, {}, [[assert(#ids() == 0 and api.state.current() == nil)]])
fixture.equal({}, record(a).active_ids)
fixture.equal({ "b", "c" }, record(b).active_ids)
fixture.equal({ "c" }, record(c).active_ids)
fixture.equal({ legacy_bytes }, vim.fn.readfile(legacy, "b"))
