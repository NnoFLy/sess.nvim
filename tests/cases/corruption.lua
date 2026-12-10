fixture.setup()

local api = require("sess.api")
local storage = require("sess.storage")

local ok, err, item = api.session.create(fixture.directory("healthy"), { name = "healthy" })
assert(ok, err)
assert(storage.create("broken"))
local broken_metadata = storage.root() .. "/sessions/broken/metadata.json"
vim.fn.writefile({ "broken metadata" }, broken_metadata)

local found, lookup_err, healthy = api.session.get_by_name("healthy")
assert(found, lookup_err)
fixture.equal(item.id, healthy.id)

local listed, list_err, items, diagnostics = api.session.list()
assert(listed, list_err)
fixture.equal(1, #items)
fixture.equal(1, #diagnostics)
assert(diagnostics[1]:match("broken"))
assert(api.session.get_by_path(item.metadata.cwd))
assert(api.session.save())
assert(api.session.toggle_pin("healthy"))
assert(api.session.unload())
assert(api.session.load("healthy"))

local renamed, rename_err = api.session.rename(item, "renamed")
assert(not renamed and rename_err:match("cannot verify uniqueness"))

local picker_items, picker_err, picker_diagnostics = api.items.get_items()
assert(not picker_err)
fixture.equal(1, #picker_items)
fixture.equal(diagnostics, picker_diagnostics)

local created, create_err, new, create_diagnostics =
    api.session.create(fixture.directory("new"), { name = "new" })
assert(created, create_err)
fixture.equal(diagnostics, create_diagnostics)

local reused, reused_err = api.session.create(fixture.directory("reused"), { id = "broken" })
assert(not reused and reused_err:find("already exists: broken", 1, true), reused_err)

assert(api.session.set_mark(new.id, "n"))
assert(api.session.delete(new.id))
assert(not api.session.load("@n"))
local restored, restore_err, restored_item, restore_diagnostics = api.session.restore(new.id)
assert(restored, restore_err)
fixture.equal(new.id, restored_item.id)
fixture.equal(diagnostics, restore_diagnostics)
assert(api.session.load("@n"))

assert(storage.exists("broken"))
fixture.equal({ "broken metadata" }, vim.fn.readfile(broken_metadata))

-- A failed directory scan is fatal, not an empty or partially healthy store.
local readdir = vim.fn.readdir
vim.fn.readdir = function()
    error("injected read failure")
end

local success, read_err = api.session.list()
assert(not success and read_err:match("injected read failure"))

local saved, save_err = api.session.load("healthy")
assert(not saved and save_err:match("injected read failure"))
local failed_create, scan_err = api.session.create(fixture.directory("scan-failure"))
assert(not failed_create and scan_err:match("injected read failure"))
vim.fn.readdir = readdir
