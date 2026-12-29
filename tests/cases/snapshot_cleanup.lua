fixture.setup()
local api = require("sess.api")
local state = require("sess.state")
local storage = require("sess.storage")
local project = fixture.directory("target")
local external_session = fixture.root .. "/external.vim"
vim.v.this_session = external_session
local ok, err, target = api.session.create(project)
assert(ok, err)
local filename = project .. "/saved space | # %.txt"
assert(vim.fn.writefile({ "saved content" }, filename) == 0)
local saved_buffer = vim.fn.bufadd(filename)
vim.api.nvim_set_current_buf(saved_buffer)
assert(api.session.save())
local outgoing_cwd = fixture.directory("outgoing")
local outgoing
ok, err, outgoing = api.session.create(outgoing_cwd)
assert(ok, err)
local live_buffer = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(live_buffer, 0, -1, false, { "keep this edit" })
state.set_view(target.id, nil) -- exercise the persisted record, not the live view
if vim.api.nvim_buf_is_valid(saved_buffer) then
    vim.api.nvim_buf_delete(saved_buffer, {})
end
assert(not vim.api.nvim_buf_is_valid(saved_buffer))

local snapshot_path = assert(storage.get_session_path(target.id))
local snapshot = assert(storage.read_session(target.id))
local json = vim.fn.readfile(snapshot_path, "b")
local legacy_path = vim.fs.joinpath(vim.fs.dirname(snapshot_path), "session.vim")
local script = { "let g:sess_snapshot_sourced = 1" }
local source_count, load_post_count = 0, 0
vim.api.nvim_create_autocmd("SourcePre", {
    pattern = { "session.json", "session.vim" },
    callback = function()
        source_count = source_count + 1
    end,
})
vim.api.nvim_create_autocmd("SessionLoadPost", {
    callback = function()
        load_post_count = load_post_count + 1
    end,
})
local function assert_rejected(expected)
    local loaded, load_err = api.session.load(target)
    assert(not loaded and load_err:match(expected), tostring(load_err))
    fixture.equal(outgoing.id, api.state.current().id)
    fixture.equal(outgoing_cwd, vim.fn.getcwd())
    fixture.equal(live_buffer, vim.api.nvim_get_current_buf())
    fixture.equal({ "keep this edit" }, vim.api.nvim_buf_get_lines(live_buffer, 0, -1, false))
end

-- Neither malformed JSON, legacy Vimscript, nor a mixed directory can load.
assert(vim.fn.writefile(script, snapshot_path) == 0)
assert_rejected("invalid session snapshot")
fixture.equal(script, vim.fn.readfile(snapshot_path))
assert(vim.uv.fs_unlink(snapshot_path))
assert(vim.fn.writefile(script, legacy_path) == 0)
assert_rejected("unsupported legacy session snapshot")
assert(not vim.uv.fs_lstat(snapshot_path))
fixture.equal(script, vim.fn.readfile(legacy_path))
assert(vim.fn.writefile(json, snapshot_path, "b") == 0)
assert_rejected("ambiguous session snapshot")
fixture.equal(json, vim.fn.readfile(snapshot_path, "b"))
fixture.equal(script, vim.fn.readfile(legacy_path))
assert(vim.uv.fs_unlink(legacy_path))

ok, err = api.session.load(target)
assert(ok, err)
fixture.equal(target.id, api.state.current().id)
fixture.equal(outgoing.id, api.state.prev().id)
fixture.equal(filename, vim.api.nvim_buf_get_name(0))
fixture.equal({ "saved content" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
fixture.equal(project, vim.fn.getcwd())
fixture.equal(snapshot, storage.read_session(target.id))
assert(vim.api.nvim_buf_is_valid(live_buffer))
assert(vim.bo[live_buffer].modified)
fixture.equal({ "keep this edit" }, vim.api.nvim_buf_get_lines(live_buffer, 0, -1, false))
fixture.equal(nil, vim.g.sess_snapshot_sourced)
fixture.equal(0, source_count)
fixture.equal(0, load_post_count)
fixture.equal(external_session, vim.v.this_session)
