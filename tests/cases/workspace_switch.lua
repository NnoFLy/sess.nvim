local root = fixture.root
local alpha = fixture.directory("alpha workspace")
local beta = fixture.directory("beta")
local other = fixture.directory("other")
local empty = fixture.directory("empty")
local bad = fixture.directory("bad")
vim.fn.writefile({ "original" }, alpha .. "/file.txt")

local veto, corrupt_during_switch
assert(require("sess").setup({
    store_path = root .. "/store",
    auto_resume = true,
    auto_save = false,
    hooks = {
        before_transition = function(event)
            if event.operation == "workspace" and event.anchor == veto then
                error("workspace veto")
            end
            if event.operation == "workspace" and event.anchor == corrupt_during_switch then
                vim.fn.writefile({ "replaced during switch" }, fixture.workspace_path(event.anchor))
            end
        end,
    },
}))
local api = require("sess.api")
local storage = require("sess.storage")
local state = require("sess.state")
local function ids()
    return vim.tbl_map(function(item)
        return item.id
    end, api.state.active())
end

require("sess.ui.command").setup()
assert(storage.write_workspace(empty, { version = 1, anchor = empty, active_ids = {} }))
vim.cmd.vsplit()
local unmanaged_windows = vim.api.nvim_list_wins()
local refused, unmanaged_err = api.resume.switch(empty)
assert(not refused and unmanaged_err:find("unmanaged", 1, true))
fixture.equal(unmanaged_windows, vim.api.nvim_list_wins())
assert(not state.get_workspace_anchor())
vim.cmd.only()

vim.cmd("Sess workspace " .. vim.fn.fnameescape(alpha))
local a = api.state.current().id
fixture.equal(alpha, state.get_workspace_anchor())
vim.cmd.edit(alpha .. "/file.txt")
local file = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(file, 0, -1, false, { "unsaved" })
vim.bo[file].bufhidden = "wipe"
vim.cmd.vsplit()
vim.cmd.enew()
local terminal = vim.api.nvim_get_current_buf()
local job = vim.fn.jobstart({ "sh", "-c", "read -r line" }, { term = true })
assert(job > 0)

assert(api.resume.switch(beta))
local b = api.state.current().id
fixture.equal({ b }, ids())
local ok, _, old = storage.read_workspace(alpha)
assert(ok)
fixture.equal({ a }, old.active_ids)
fixture.equal({ "unsaved" }, vim.api.nvim_buf_get_lines(file, 0, -1, false))
assert(vim.bo[file].modified and vim.bo[file].bufhidden == "wipe")
fixture.equal({ -1 }, vim.fn.jobwait({ job }, 0))

-- Switch back through the explicit directory command, without Telescope.
vim.cmd("Sess workspace " .. vim.fn.fnameescape(alpha))
fixture.equal({ a }, ids())
fixture.equal(2, #vim.fn.win_findbuf(file) + #vim.fn.win_findbuf(terminal))
fixture.equal({ -1 }, vim.fn.jobwait({ job }, 0))
vim.fn.jobstop(job)

-- Add a second session to alpha and verify replay preserves membership,
-- recorded order, and the previous selection rather than inheriting beta.
assert(api.session.create(other, { id = "other" }))
assert(api.resume.switch(beta))
assert(api.resume.switch(alpha))
fixture.equal({ a, "other" }, ids())
fixture.equal("other", api.state.current().id)
assert(api.session.last())
fixture.equal(a, api.state.current().id)

-- Validate the destination before saving, preserve corrupt records, and let
-- the workspace hook veto even an intentionally empty restore.
local corrupt_path = fixture.workspace_path(bad)
vim.fn.writefile({ "not JSON" }, corrupt_path)
local switched, err = api.resume.switch(bad)
assert(not switched and err:find("JSON", 1, true))
fixture.equal({ "not JSON" }, vim.fn.readfile(corrupt_path))
local listed, _, anchors, warnings = api.resume.list()
assert(listed and #warnings == 1)
fixture.equal({ alpha, beta, empty }, anchors)
corrupt_during_switch = empty
local source_win = vim.api.nvim_get_current_win()
switched, err = api.resume.switch(empty)
assert(not switched and err:find("JSON", 1, true))
fixture.equal({ "replaced during switch" }, vim.fn.readfile(fixture.workspace_path(empty)))
fixture.equal(alpha, state.get_workspace_anchor())
fixture.equal(source_win, vim.api.nvim_get_current_win())
corrupt_during_switch = nil
vim.fn.writefile(
    { vim.json.encode({ version = 1, anchor = empty, active_ids = {} }) },
    fixture.workspace_path(empty)
)
veto = empty
switched, err = api.resume.switch(empty)
assert(not switched and err:find("workspace veto", 1, true))
fixture.equal(alpha, state.get_workspace_anchor())
fixture.equal(a, api.state.current().id)
veto = nil

local snapshot = storage.replace_snapshot
storage.replace_snapshot = function()
    return false, "simulated snapshot failure"
end
switched, err = api.resume.switch(empty)
storage.replace_snapshot = snapshot
assert(not switched and err:find("simulated snapshot failure", 1, true))
fixture.equal(alpha, state.get_workspace_anchor())
fixture.equal(a, api.state.current().id)

local publish = storage.write_workspace
storage.write_workspace = function()
    return false, "simulated write failure"
end
switched, err = api.resume.switch(empty)
storage.write_workspace = publish
assert(not switched and err:find("simulated write failure", 1, true))
fixture.equal({ a, "other" }, ids())
fixture.equal(alpha, state.get_workspace_anchor())
fixture.equal(a, api.state.current().id)

local seen
vim.api.nvim_create_autocmd("User", {
    pattern = "SessWorkspaceSwitched",
    once = true,
    callback = function(event)
        fixture.equal(empty, event.data.anchor)
        fixture.equal(alpha, event.data.previous_anchor)
        fixture.equal(true, event.data.complete)
        fixture.equal({}, ids())
        local nested, nested_err = api.resume.switch(beta)
        assert(not nested and nested_err:find("already in progress", 1, true))
        seen = true
    end,
})
assert(api.resume.switch(empty))
assert(seen and not api.state.current())
fixture.equal(empty, vim.fn.getcwd())
assert(api.resume.switch(alpha))
fixture.equal({ a, "other" }, ids())
fixture.equal(a, api.state.current().id)
fixture.equal({ "unsaved" }, vim.api.nvim_buf_get_lines(file, 0, -1, false))

-- A shared current session can commit the new binding without reloading its
-- live view. A missing member makes that binding ineligible for publication.
local partial = fixture.directory("partial")
assert(storage.write_workspace(partial, {
    version = 1,
    anchor = partial,
    active_ids = { "missing", a },
    current_id = a,
}))
local result, diagnostics
switched, err, result, diagnostics = api.resume.switch(partial)
assert(not switched and err:find("will not be remembered", 1, true))
assert(#diagnostics > 0)
fixture.equal({ a }, result.restored_ids)
fixture.equal(partial, state.get_workspace_anchor())
fixture.equal(nil, state.get_writable_workspace_anchor())
assert(api.resume.switch(alpha))
local read, _, saved_partial = storage.read_workspace(partial)
assert(read)
fixture.equal({ "missing", a }, saved_partial.active_ids)
