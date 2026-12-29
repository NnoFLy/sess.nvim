local root = fixture.root
local path = fixture.workspace_path()
local function launch(options, body, args, prelude)
    return fixture.startup((prelude or "") .. [[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/store", tabline = { enabled = false },
]] .. options .. [[
}))
local api = require("sess.api")
after_startup(function()
]] .. body .. [[
end)
]], args)
end
local function bytes()
    return table.concat(vim.fn.readfile(path, "b"), "\n")
end
local function record()
    return vim.json.decode(bytes())
end
launch(
    "auto_resume = false,",
    [[
assert(api.session.create(root, { id = "a" }))
vim.fn.mkdir(root .. "/other", "p")
assert(api.session.create(root .. "/other", { id = "b" }))
]]
)
launch(
    "",
    [[
assert(api.state.current().id == "a")
vim.fn.writefile({ "saved contents" }, root .. "/file.txt")
vim.cmd.edit(root .. "/file.txt")
]]
)
fixture.equal({ "a" }, record().active_ids)
local prior = bytes()
-- Keep startup's last-use update from changing the baseline for exit faults.
local fixed_clock = ("os.time = function() return %d end\n"):format(record().last_used_at)
local function inject(pattern, err)
    return ([=[
local rename = vim.uv.fs_rename
vim.uv.fs_rename = function(from, to)
    if to:match(%q) then return nil, %q end
    return rename(from, to)
end
]=]):format(pattern, err)
end

-- A required save and a workspace write fail at different stages, both leaving
-- the old record in place. A failed workspace write does not undo the snapshot.
local saved_path = root .. "/store/sessions/b/session.json"
local function contains_saved(name)
    local snapshot = vim.json.decode(table.concat(vim.fn.readfile(saved_path), "\n"))
    return vim.iter(snapshot.buffers):any(function(buffer)
        return buffer.kind == "file" and buffer.path == root .. "/" .. name
    end)
end
local prepare = [[
assert(api.session.load("b"))
vim.fn.writefile({ "new context" }, root .. "/changed.txt")
vim.cmd.edit(root .. "/changed.txt")
]]
local failed_save =
    launch("", prepare .. inject("session%.json$", "injected exit save failure"), nil, fixed_clock)
fixture.equal(prior, bytes())
assert(failed_save.stderr:find("injected exit save failure", 1, true))
assert(not contains_saved("changed.txt"))
local failed_write = launch(
    "",
    prepare .. inject(vim.fn.sha256(root) .. "%.json$", "injected workspace write failure"),
    nil,
    fixed_clock
)
fixture.equal(prior, bytes())
assert(failed_write.stderr:find("injected workspace write failure", 1, true))
assert(contains_saved("changed.txt"))

-- Disabled/filtered autosave still publishes membership but not a snapshot.
for _, options in ipairs({ "auto_save = false,", 'exclude_filetypes = { "skip" },' }) do
    vim.fn.writefile({ prior }, path, "b")
    launch(
        options,
        [[
assert(api.session.load("b"))
vim.fn.writefile({ "not saved" }, root .. "/not-saved.txt")
vim.cmd.edit(root .. "/not-saved.txt")
vim.bo.filetype = "skip"
]]
    )
    fixture.equal({ "a", "b" }, record().active_ids)
    assert(contains_saved("changed.txt"))
    assert(not contains_saved("not-saved.txt"))
end

-- A committed snapshot's metadata warning still publishes; UI observers are
-- suppressed during exit even though manual and startup observers still run.
vim.fn.writefile({ prior }, path, "b")
local warning = launch(
    [[hooks = { after_operation = function(event)
    if event.operation == "save" and vim.v.exiting ~= vim.NIL then error("exit observer must not run") end
end },]],
    prepare .. inject("metadata%.json$", "exit metadata warning")
)
fixture.equal({ "a", "b" }, record().active_ids)
assert(warning.stderr:find("exit metadata warning", 1, true), warning.stderr)
assert(not warning.stderr:find("exit observer must not run", 1, true), warning.stderr)

-- With last use already recorded, exit doesn't replace an empty record with
-- no managed commits. A later manual session is remembered normally.
local empty = vim.json.encode({
    version = 1,
    anchor = root,
    active_ids = {},
    last_used_at = vim.json.decode(prior).last_used_at,
}) .. " "
vim.fn.writefile({ empty }, path, "b")
launch("", [[assert(api.state.current() == nil)]], nil, fixed_clock)
fixture.equal(empty, bytes())
launch("auto_save = false,", [[assert(api.session.load("b"))]])
fixture.equal({ "b" }, record().active_ids)
