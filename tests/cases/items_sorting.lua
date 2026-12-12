local api = require("sess.api")
local alpha = fixture.directory("Alpha")
local beta = fixture.directory("beta")
local same_a = fixture.directory("a/Same")
local same_b = fixture.directory("b/same")
local zulu = fixture.directory("zulu")
assert(api.opts.setup({
    store_path = fixture.root .. "/store",
    smart_auto_load = "none",
    auto_save = false,
    paths = { zulu, same_b, beta, same_a, alpha },
}))

local ok, err, session = api.session.create(fixture.directory("saved"), { name = "zzz" })
assert(ok, err)

local items, items_err, diagnostics = api.items.get_items()
assert(items_err == nil, items_err)
fixture.equal({}, diagnostics)
fixture.equal(6, #items)
fixture.equal(session.id, items[1].id)
local paths = {}
for i = 2, #items do
    assert(items[i].metadata == nil)
    paths[#paths + 1] = items[i].path
end
fixture.equal({ alpha, beta, same_a, same_b, zulu }, paths)
