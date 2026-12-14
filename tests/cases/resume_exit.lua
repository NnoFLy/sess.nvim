local function launch(options, body)
    return fixture.startup([[
local root = vim.env.SESS_TEST_ROOT
local messages = {}
assert(require("sess").setup({
    store_path = root .. "/store", smart_auto_load = "none", tabline = { enabled = false },
]] .. options .. [[
}))
local api = require("sess.api")
vim.api.nvim_create_autocmd("VimEnter", { callback = function() vim.schedule(function()
    check(function()
]] .. body .. [[
    end)
end) end })
]])
end

local path = fixture.root .. "/store/resume.json"
local function bytes()
    return table.concat(vim.fn.readfile(path), "\n")
end
local function record()
    return vim.json.decode(bytes())
end
launch(
    "auto_save = true,",
    [[
local dir = root .. "/a"
vim.fn.mkdir(dir, "p")
assert(api.session.create(dir, { id = "a" }))
vim.fn.writefile({ "saved contents" }, dir .. "/file.txt")
vim.cmd.edit(dir .. "/file.txt")
]]
)
fixture.equal({ "a" }, record().active_ids)
local previous = bytes()

-- Required save failure preserves history and must be visible during real exit.
local failure = launch(
    "auto_save = true,",
    [[
assert(api.session.load("a"))
local rename = vim.uv.fs_rename
vim.uv.fs_rename = function(from, to)
    if to:match("session.vim$") then return nil, "injected exit save failure" end
    return rename(from, to)
end
]]
)
fixture.equal(previous, bytes())
assert(failure.stderr:find("injected exit save failure", 1, true), failure.stderr)

local write_failure = launch(
    "auto_save = false,",
    [[
assert(api.session.load("a"))
local rename = vim.uv.fs_rename
vim.uv.fs_rename = function(from, to)
    if to:match("resume.json$") then return nil, "injected resume write failure" end
    return rename(from, to)
end
]]
)
fixture.equal(previous, bytes())
assert(write_failure.stderr:find("injected resume write failure", 1, true), write_failure.stderr)

-- A never-managed one-off edit leaves the record byte-for-byte untouched.
launch(
    "auto_save = true,",
    [[
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unrelated" })
]]
)
fixture.equal(previous, bytes())

-- Bookkeeping does not force snapshots when autosave is disabled or excluded.
for _, options in ipairs({
    "auto_save = false,",
    'auto_save = true, exclude_filetypes = { "skip" },',
}) do
    launch(
        options,
        [[
assert(api.session.load("a"))
local dir = root .. "/unsaved"
vim.fn.mkdir(dir, "p")
vim.fn.writefile({ "unsaved editor context" }, dir .. "/other.txt")
vim.cmd.edit(dir .. "/other.txt")
vim.bo.filetype = "skip"
]]
    )
    fixture.equal({ "a" }, record().active_ids)
    launch(
        "auto_save = false,",
        [[
assert(api.session.load("a"))
assert(vim.api.nvim_buf_get_name(0):match("/a/file.txt$"))
]]
    )
end

-- Intentionally unloading the last session publishes an empty set.
launch(
    "auto_save = false,",
    [[
assert(api.session.load("a"))
assert(api.session.unload())
]]
)
fixture.equal({}, record().active_ids)
assert(record().current_id == nil)

-- A committed snapshot with a metadata warning still publishes and exposes the
-- warning on real exit. UI observers must not run for a successful code-0 exit.
local warning = launch(
    "auto_save = true, hooks = { after_operation = function(event) if event.operation == 'save' then error('exit observer must not run') end end },",
    [[
assert(api.session.load("a"))
local rename = vim.uv.fs_rename
vim.uv.fs_rename = function(from, to)
    if to:match("metadata.json$") then return nil, "exit metadata warning" end
    return rename(from, to)
end
]]
)
fixture.equal({ "a" }, record().active_ids)
assert(warning.stderr:find("exit metadata warning", 1, true), warning.stderr)
assert(not warning.stderr:find("exit observer must not run", 1, true), warning.stderr)

local before_warning_failure = bytes()
local warning_failure = launch(
    "auto_save = true,",
    [[
assert(api.session.load("a"))
local rename = vim.uv.fs_rename
vim.uv.fs_rename = function(from, to)
    if to:match("metadata.json$") then return nil, "retained exit warning" end
    if to:match("resume.json$") then return nil, "publication failed after save" end
    return rename(from, to)
end
]]
)
fixture.equal(before_warning_failure, bytes())
assert(warning_failure.stderr:find("retained exit warning", 1, true), warning_failure.stderr)
assert(
    warning_failure.stderr:find("publication failed after save", 1, true),
    warning_failure.stderr
)

-- Default-policy acceptance scenario. These launches intentionally share only
-- the store; directory/file sessions must never take ownership of history.
local function auto_launch(config, body, args, neovide)
    local before = neovide and "vim.g.neovide = true\n" or ""
    -- Keep stdin open for --embed's RPC channel until the child exits.
    local stdin = vim.tbl_contains(args or {}, "--embed") or nil
    return fixture.startup(before .. [[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/auto", tabline = { enabled = false },
]] .. config .. [[
}))
local api = require("sess.api")
vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = function() vim.defer_fn(function()
    check(function()
]] .. body .. [[
    end)
end, 40) end })
]], args, stdin, { cwd = fixture.directory("launch") })
end
local history_path = fixture.root .. "/auto/resume.json"
local function read_bytes(file)
    return table.concat(vim.fn.readfile(file, "b"), "\n")
end
local function active_ids()
    return vim.json.decode(read_bytes(history_path)).active_ids
end
local front = fixture.directory("frontend")
local dot = fixture.directory("dotfiles")
fixture.directory("backend")
fixture.directory("manual")
vim.fn.writefile({ "frontend" }, front .. "/project.txt")
auto_launch(
    "auto_save = false,",
    [[
assert(api.state.current() == nil and #api.state.active() == 0)
assert(api.session.create(root .. "/frontend", { id = "frontend" }))
vim.cmd.edit(root .. "/frontend/project.txt")
assert(api.session.create(root .. "/backend", { id = "backend" }))
assert(api.state.prev().id == "frontend")
]]
)
fixture.equal({ "frontend", "backend" }, active_ids())
local workspace = read_bytes(history_path)
local snapshot = fixture.root .. "/auto/sessions/frontend/session.vim"
local original_snapshot = read_bytes(snapshot)
auto_launch(
    "auto_save = false,",
    [[
assert(api.state.current().metadata.cwd == root .. "/dotfiles")
assert(#api.state.active() == 1)
local ok, err = require("sess").setup({ smart_auto_load = "all" })
assert(not ok and err:find("already loaded", 1, true))
-- Even an internal event-adapter reinstall cannot change launch ownership or
-- replay loading. Only the original directory context was restored.
local opts = api.opts.get()
opts.smart_auto_load = "all"
require("sess.autocmd").setup(opts)
vim.api.nvim_exec_autocmds("VimEnter", {})
assert(#api.state.active() == 1)
assert(api.session.create(root .. "/manual", { id = "manual" }))
assert(api.session.load("frontend"))
assert(api.session.unload())
local exited, exit_err, published = api.resume.exit(opts)
assert(exited, exit_err)
assert(published == nil)
]],
    { dot }
)
fixture.equal(workspace, read_bytes(history_path))
auto_launch(
    "",
    [[
assert(api.state.current().id == "frontend" and #api.state.active() == 1)
assert(#vim.api.nvim_list_wins() == 1)
vim.cmd("vsplit")
]],
    { front }
)
assert(original_snapshot ~= read_bytes(snapshot))
fixture.equal(workspace, read_bytes(history_path))

local file = fixture.root .. "/one-off.lua"
vim.fn.writefile({ "one-off file" }, file)
auto_launch(
    "auto_save = false,",
    [[
assert(api.state.current() == nil and #api.state.active() == 0)
assert(vim.api.nvim_get_current_line() == "one-off file")
assert(api.session.load("manual"))
]],
    { file }
)
fixture.equal(workspace, read_bytes(history_path))

-- A required non-owner save is still attempted and returned by the direct
-- exit API, and the real VimLeavePre adapter must still report the failure.
local before_failure = read_bytes(snapshot)
local local_failure = auto_launch(
    "",
    [[
assert(api.state.current().id == "frontend")
local rename = vim.uv.fs_rename
vim.uv.fs_rename = function(from, to)
    if to:match("session.vim$") then return nil, "directory snapshot failure" end
    return rename(from, to)
end
local ok, err, published = api.resume.exit()
assert(not ok and err:find("directory snapshot failure", 1, true) and published == nil)
]],
    { front }
)
assert(local_failure.stderr:find("directory snapshot failure", 1, true), local_failure.stderr)
fixture.equal(before_failure, read_bytes(snapshot))
fixture.equal(workspace, read_bytes(history_path))

-- Neovide appends a bare -p to its embedded Neovim command by default.
-- It must not turn a plain GUI launch into a one-off edit, or let a GUI file
-- launch or another embedded client take ownership of the workspace.
for _, launch_case in ipairs({
    { { "--embed" }, false },
    { { "--embed", "-p" }, false },
    { { "--embed", "-p", file }, true },
}) do
    auto_launch(
        "auto_save = false,",
        [[
assert(api.state.current() == nil and #api.state.active() == 0)
assert(api.session.load("manual"))
]],
        launch_case[1],
        launch_case[2]
    )
    fixture.equal(workspace, read_bytes(history_path))
end

auto_launch(
    "auto_save = false,",
    [[
assert(#api.state.active() == 2)
assert(api.state.current().id == "backend" and api.state.prev().id == "frontend")
assert(api.session.load("frontend"))
]],
    { "--embed", "-p" },
    true
)
assert(vim.json.decode(read_bytes(history_path)).current_id == "frontend")

auto_launch(
    "auto_save = false,",
    [[
assert(vim.deep_equal({ "frontend", "backend" }, vim.tbl_map(function(s) return s.id end, api.state.active())))
assert(api.state.current().id == "frontend" and api.state.prev().id == "backend")
assert(#vim.api.nvim_list_wins() == 2)
assert(api.session.unload())
assert(api.state.current().id == "backend")
assert(api.session.unload())
assert(#api.state.active() == 0)
]]
)
fixture.equal({}, active_ids())
