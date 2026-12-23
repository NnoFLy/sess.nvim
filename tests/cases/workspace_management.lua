assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = true,
    auto_save = false,
}))
local api = require("sess.api")
local state = require("sess.state")
local storage = require("sess.storage")
local alpha = fixture.directory("alpha")
local beta = fixture.directory("beta")
local legacy = fixture.directory("legacy")

assert(api.workspace.switch(alpha))
local current = api.state.current()
local function save(anchor, used, id)
    assert(storage.write_workspace(anchor, {
        version = 1,
        anchor = anchor,
        active_ids = id and { id } or {},
        current_id = id,
        created_at = 10,
        last_used_at = used,
    }))
end
save(alpha, 20, current.id)
save(beta, 30)
vim.fn.writefile(
    { vim.json.encode({ version = 1, anchor = legacy, active_ids = {} }) },
    fixture.workspace_path(legacy)
)

local _, _, original, identity = storage.read_workspace(alpha)
assert(api.workspace.toggle_pin(alpha, identity))
assert(not api.workspace.toggle_pin(alpha, identity))
assert(not api.workspace.delete(alpha, identity))
local _, _, pinned = storage.read_workspace(alpha)
fixture.equal(vim.tbl_extend("force", original, { pinned = true }), pinned)
assert(api.resume.exit()) -- Publication must preserve pin and timestamps.
local _, _, published = storage.read_workspace(alpha)
fixture.equal(pinned, published)

package.loaded["telescope.finders"] = {
    new_table = function(spec)
        return spec
    end,
}
local providers = require("telescope._extensions.sess.providers")
local function order(mode)
    local finder = providers.finder("ws", { available_width = 100 }, { sort = mode })
    return vim.tbl_map(function(entry)
        return entry.record.anchor
    end, finder.results),
        finder
end
local default, finder = order("default")
fixture.equal({ alpha, beta, legacy }, default)
local pinned_row = finder.entry_maker(finder.results[1])
local unpinned_row = finder.entry_maker(finder.results[2])
assert(pinned_row.display:find("★ ● alpha", 1, true) == 1)
assert(unpinned_row.display:find("  · beta", 1, true) == 1)
assert(pinned_row.display:find("last used", 1, true))
fixture.equal({ beta, alpha, legacy }, (order("recent")))
fixture.equal({ alpha, beta, legacy }, (order("pinned")))
fixture.equal({ alpha, beta, legacy }, (order("activity")))
assert(api.workspace.toggle_pin(alpha))
fixture.equal({ beta, alpha, legacy }, (order("default")))
fixture.equal({ alpha, beta, legacy }, (order("name")))

assert(api.resume.switch(legacy))
local _, _, used = storage.read_workspace(legacy)
assert(used.last_used_at > 30 and used.created_at == nil)
assert(api.workspace.switch(alpha))
local buffer = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "keep my edits" })
local unlink = vim.uv.fs_unlink
vim.uv.fs_unlink = function()
    return nil, "injected unlink failure"
end
local deleted, err = api.workspace.delete(alpha)
vim.uv.fs_unlink = unlink
assert(not deleted and err:find("injected unlink failure", 1, true))
assert(state.get_writable_workspace_anchor() == alpha)
assert(api.workspace.delete(alpha))
assert(api.state.current().id == current.id and vim.bo[buffer].modified)
assert(api.session.get(current.id))
assert(not state.get_writable_workspace_anchor())
assert(api.resume.exit())
assert(not vim.uv.fs_stat(fixture.workspace_path(alpha)))
assert(vim.fn.isdirectory(alpha) == 1)

vim.fn.writefile({ "broken" }, fixture.workspace_path(beta))
assert(not api.workspace.toggle_pin(beta))
assert(not api.workspace.delete(beta))
fixture.equal({ "broken" }, vim.fn.readfile(fixture.workspace_path(beta)))
