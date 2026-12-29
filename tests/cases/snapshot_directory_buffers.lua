fixture.setup()
local api = require("sess.api")
local storage = require("sess.storage")
local dir = fixture.directory("project")
local visible_dir = fixture.directory("visible directory") .. "/"
local hidden_dir = fixture.directory("hidden directory") .. "/"
local file = dir .. "/file.txt"
assert(vim.fn.writefile({ "keep this file" }, file) == 0)
assert(api.session.create(dir, { id = "project" }))
vim.cmd.edit(file)
vim.cmd("rightbelow split")
vim.cmd.edit(visible_dir)
vim.cmd.wincmd("p")
vim.bo[vim.fn.bufadd(hidden_dir)].buflisted = true
assert(api.session.save())
local record = assert(storage.read_session("project"))
local first, second = unpack(record.tabs[1].windows)
fixture.equal(file, record.buffers[first.buffer].path)
fixture.equal("empty", record.buffers[second.buffer].kind)
fixture.equal(2, #record.buffers)

-- Reproduce snapshots already on disk: one displayed directory, one listed only.
record.buffers[second.buffer] = { kind = "file", path = visible_dir, listed = true }
record.buffers[3] = { kind = "file", path = hidden_dir, listed = true }
assert(storage.replace_snapshot("project", record))
local snapshot_path = fixture.root .. "/store/sessions/project/session.json"
local bytes = vim.fn.readfile(snapshot_path, "b")
local workspace = fixture.workspace_path(dir)
vim.fn.mkdir(vim.fs.dirname(workspace), "p")
assert(vim.fn.writefile({
    vim.json.encode({
        version = 1,
        anchor = dir,
        active_ids = { "project" },
        current_id = "project",
    }),
}, workspace) == 0)

fixture.startup(
    [[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/store", auto_save = false }))
after_startup(function()
    assert(require("sess.api").state.current().id == "project")
    assert(vim.api.nvim_get_current_line() == "keep this file")
    local wins = vim.api.nvim_tabpage_list_wins(0)
    assert(#wins == 2)
    assert(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(wins[2])) == "")
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        assert(not vim.api.nvim_buf_get_name(buf):find(" directory", 1, true))
    end
end)
]],
    { dir }
)
fixture.equal(bytes, vim.fn.readfile(snapshot_path, "b"))

-- A path can become a hard-link alias or a special file after the buffer
-- was created. Saving must not produce a snapshot cold restore rejects.
local alias = dir .. "/alias.txt"
vim.bo[vim.fn.bufadd(alias)].buflisted = true
assert(vim.uv.fs_link(file, alias))
local fifo = dir .. "/fifo"
vim.bo[vim.fn.bufadd(fifo)].buflisted = true
assert(vim.system({ "mkfifo", fifo }):wait().code == 0)
assert(api.session.save())
local projected = assert(storage.read_session("project"))
local snapshot = require("sess.snapshot")
assert(snapshot.check_restore(projected))
fixture.equal(2, #projected.buffers)
fixture.equal(file, projected.buffers[1].path)

-- Reject unsafe descriptors already on disk rather than opening a FIFO.
projected.buffers[3] = { kind = "file", path = fifo, listed = true }
local ok, err = snapshot.check_restore(projected)
assert(not ok and err:find("not a regular file for buffer 3", 1, true), err)

-- A temporary stat failure must not overwrite the saved file with an empty slot.
local saved_bytes = vim.fn.readfile(snapshot_path, "b")
local fs_stat = vim.uv.fs_stat
vim.uv.fs_stat = function(path, ...)
    if path == file then
        return nil, "EACCES: permission denied", "EACCES"
    end
    return fs_stat(path, ...)
end
local called, saved, save_err = pcall(api.session.save)
vim.uv.fs_stat = fs_stat
assert(called, saved)
assert(not saved, "save succeeded despite a file status error")
assert(save_err:find(file, 1, true) and save_err:find("EACCES", 1, true), save_err)
fixture.equal(saved_bytes, vim.fn.readfile(snapshot_path, "b"))
