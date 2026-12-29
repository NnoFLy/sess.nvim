local setup = [[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/store", auto_resume = false,
    auto_save = false, tabline = { enabled = false } }))
local api = require("sess.api")
]]
local function after(code)
    return "after_startup(function()\n" .. code .. "\nend)"
end
fixture.startup(setup .. after([[
for _, id in ipairs({ "a", "b", "c" }) do
    local dir = root .. "/" .. id
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ "context " .. id }, dir .. "/file.txt")
    assert(api.session.create(dir, { id = id }))
    vim.cmd.edit(dir .. "/file.txt")
    assert(api.session.save())
end
]]))
local path = fixture.workspace_path()
assert(vim.fn.mkdir(vim.fs.dirname(path), "p") == 1)
local function publish(ids, current)
    vim.fn.writefile({
        vim.json.encode({
            version = 1,
            anchor = fixture.root,
            active_ids = ids,
            current_id = current,
        }),
    }, path)
end
local function resume(before, assertion, current)
    local completion = after(assertion)
    if current then
        -- Timers can run in an earlier transition's callback drain. Observe the
        -- final selected session's commit before checking the complete active set.
        completion = string.format(
            [[
vim.api.nvim_create_autocmd("User", { pattern = "SessLoaded", callback = function(event)
    if event.data.current.id == %q then vim.schedule(function() check(function()
]],
            current
        ) .. assertion .. [[
    end) end) end
end })
]]
    end
    return fixture.startup(setup:gsub("auto_resume = false,", "") .. (before or "") .. completion)
end
local function assert_order(ids, current)
    return string.format(
        [[
assert(vim.deep_equal(%s, vim.tbl_map(function(s) return s.id end, api.state.active())))
assert(api.state.current().id == %q)
assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == %q)
]],
        vim.inspect(ids),
        current,
        "context " .. current
    )
end
-- Selection loaded last must not reorder active membership, even if first recorded.
publish({ "a", "b", "c" }, "a")
resume(nil, assert_order({ "a", "b", "c" }, "a"), "a")
-- Missing current: skip it, select first survivor deterministically, no creation.
publish({ "a", "missing", "b" }, "missing")
local skipped = resume(nil, assert_order({ "a", "b" }, "a"), "a")
assert(skipped.stderr:find("cannot resume missing", 1, true))
assert(skipped.stderr:find("workspace changes will not be remembered", 1, true))
fixture.equal({ "a", "missing", "b" }, vim.json.decode(vim.fn.readfile(path)[1]).active_ids)

-- Empty, wholly unusable, corrupt, incompatible and unsafe history never
-- falls back to cwd loading and is not repaired by a never-managed exit.
for _, document in ipairs({
    '{"version":1,"active_ids":[]}',
    '{"version":1,"active_ids":["missing"]}',
    '{"version":99,"active_ids":[]}',
    '{"version":1,"active_ids":["../escape"]}',
    '{"version":1,"active_ids":[],"snapshot":"evil.vim"}',
    "not JSON",
}) do
    local empty = document == '{"version":1,"active_ids":[]}'
    document =
        document:gsub('^({"version":%d+,)', '%1"anchor":' .. vim.json.encode(fixture.root) .. ",")
    vim.fn.writefile({ document }, path)
    local output = resume(nil, [[
assert(api.state.current() == nil)
assert(#api.state.active() == 0)
assert(vim.api.nvim_buf_get_name(0) == "")
assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "")
assert(#select(3, api.session.list()) == 3)
]] .. ([[
if not %s then assert(api.session.load("a")) end
]]):format(tostring(empty)))
    if empty then
        local used = vim.json.decode(vim.fn.readfile(path)[1])
        assert(used.last_used_at > 0)
        used.last_used_at = nil
        fixture.equal(vim.json.decode(document), used)
    else
        fixture.equal({ document }, vim.fn.readfile(path))
        assert(
            output.stderr:find("workspace changes will not be remembered", 1, true),
            output.stderr
        )
    end
end

-- An individual lookup exception is reported and does not stop the replay.
publish({ "a", "b", "c" }, "b")
local exceptional = resume(
    [[
local storage = require("sess.storage")
local inspect = storage.inspect_snapshot
storage.inspect_snapshot = function(id)
    if id == "b" then error("injected inspection exception") end
    return inspect(id)
end
]],
    assert_order({ "a", "c" }, "a"),
    "a"
)
assert(exceptional.stderr:find("injected inspection exception", 1, true))
assert(exceptional.stderr:find("workspace changes will not be remembered", 1, true))
fixture.equal("b", vim.json.decode(vim.fn.readfile(path)[1]).current_id)

-- Preflight skips invalid metadata, missing cwd and unavailable snapshots.
local metadata = fixture.root .. "/store/sessions/b/metadata.json"
local old_metadata = vim.fn.readfile(metadata)
vim.fn.writefile({ "broken" }, metadata)
publish({ "a", "b", "c" }, "b")
local broken = resume(nil, assert_order({ "a", "c" }, "a"), "a")
assert(broken.stderr:find("cannot resume b", 1, true))
fixture.equal({ "broken" }, vim.fn.readfile(metadata))
vim.fn.writefile(old_metadata, metadata)
assert(vim.uv.fs_rename(fixture.root .. "/b", fixture.root .. "/b-away"))
publish({ "a", "b", "c" }, "b")
local missing_cwd = resume(nil, assert_order({ "a", "c" }, "a"), "a")
assert(missing_cwd.stderr:find("directory does not exist", 1, true))
assert(vim.uv.fs_rename(fixture.root .. "/b-away", fixture.root .. "/b"))
local snapshot_path = fixture.root .. "/store/sessions/b/session.json"
local original = vim.fn.readfile(snapshot_path)
assert(vim.uv.fs_unlink(snapshot_path))
publish({ "a", "b", "c" }, "b")
local missing_snapshot = resume(nil, assert_order({ "a", "c" }, "a"), "a")
assert(missing_snapshot.stderr:find("cannot resume b", 1, true))

-- A JSON document with an invalid cross-reference is skipped in preflight.
local corrupt_record = vim.json.decode(table.concat(original, "\n"))
corrupt_record.tabs[1].windows[1].buffer = #corrupt_record.buffers + 1
local corrupt_bytes = { vim.json.encode(corrupt_record) }
vim.fn.writefile(corrupt_bytes, snapshot_path)
publish({ "a", "b", "c" }, "b")
local corrupt_snapshot = resume(nil, assert_order({ "a", "c" }, "a"), "a")
assert(corrupt_snapshot.stderr:find("cannot resume b", 1, true))
assert(corrupt_snapshot.stderr:find("invalid session snapshot", 1, true))
fixture.equal(corrupt_bytes, vim.fn.readfile(snapshot_path))

-- Unsafe resume paths and snapshot symlinks never read records outside the store.
local outside = fixture.root .. "/outside.json"
vim.fn.writefile({ '{"version":1,"active_ids":["a"],"current_id":"a"}' }, outside)
assert(vim.uv.fs_unlink(path))
assert(vim.uv.fs_symlink(outside, path))
local unsafe = resume(nil, [[assert(api.state.current() == nil)]])
assert(unsafe.stderr:find("failed to read workspace record", 1, true))
assert(vim.uv.fs_lstat(path).type == "link")
assert(vim.uv.fs_unlink(path))
assert(vim.uv.fs_unlink(snapshot_path))
local outside_snapshot = fixture.root .. "/outside-session.json"
vim.fn.writefile(original, outside_snapshot)
assert(vim.uv.fs_symlink(outside_snapshot, snapshot_path))
publish({ "a", "b", "c" }, "b")
local unsafe_snapshot = resume(nil, assert_order({ "a", "c" }, "a"), "a")
assert(unsafe_snapshot.stderr:find("cannot resume b", 1, true))
assert(vim.uv.fs_lstat(snapshot_path).type == "link")
