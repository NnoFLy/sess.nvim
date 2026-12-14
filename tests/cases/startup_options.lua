-- Defaults and validation are observed through the public configuration seam.
local api = require("sess.api")
assert(api.opts.get().auto_resume == true)
for _, value in ipairs({ true, false, "auto", "none", "current", "all" }) do
    local ok, err = require("sess").setup({ smart_auto_load = value })
    assert(not ok and err:find("smart_auto_load was removed", 1, true), tostring(err))
    assert(err:find("auto_resume = false", 1, true), tostring(err))
end
for _, value in ipairs({ "false", 0, {}, function() end }) do
    local ok, err = require("sess").setup({ auto_resume = value })
    assert(not ok and err:find("auto_resume must be boolean", 1, true), tostring(err))
end
assert(require("sess").setup({ store_path = fixture.root .. "/store", auto_resume = false }))
assert(api.opts.get().auto_resume == false)
