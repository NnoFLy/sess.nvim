local function start(store, before, assertions)
    return fixture.startup(string.format(
        [[
local root = vim.env.SESS_TEST_ROOT
%s
assert(require("sess").setup({ store_path = root .. "/%s", auto_save = false,
    tabline = { enabled = false } }))
local api = require("sess.api")
vim.api.nvim_create_autocmd("VimEnter", { callback = function() vim.defer_fn(function()
    check(function()
%s
    end)
end, 30) end })
]],
        before or "",
        store,
        assertions
    ))
end

-- Unmatched exact cwd creates; a child does not select a parent's session.
start(
    "store",
    "",
    [[
assert(api.state.current().metadata.cwd == root)
assert(#api.state.active() == 1)
]]
)
start(
    "store",
    [[vim.fn.mkdir(root .. "/child", "p"); vim.cmd.cd(root .. "/child")]],
    [[
assert(api.state.current().metadata.cwd == root .. "/child")
assert(#select(3, api.session.list()) == 2)
]]
)
-- Canonical path identity loads the saved root context, not a new session.
start(
    "store",
    [[
vim.g.native_loads = 0
vim.api.nvim_create_autocmd("SessionLoadPost", { callback = function()
    vim.g.native_loads = vim.g.native_loads + 1
end })
assert(vim.uv.fs_symlink(root, root .. "/alias"))
vim.cmd.cd(root .. "/alias/child/..")
]],
    [[
assert(api.state.current().metadata.cwd == root)
assert(#select(3, api.session.list()) == 2)
assert(vim.v.this_session == "")
assert(vim.g.native_loads == 0)
]]
)

-- No creation after a failed lookup.
local failed = start(
    "failed",
    [[
vim.fn.readdir = function() error("injected catalog failure") end
]],
    [[assert(api.state.current() == nil)]]
)
assert(failed.stderr:find("injected catalog failure", 1, true))

-- Prepare ambiguous metadata on disk, then let genuine startup resolve it.
fixture.startup([[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/ambiguous", auto_resume = false, auto_save = false }))
local api = require("sess.api")
vim.api.nvim_create_autocmd("VimEnter", { callback = function() vim.schedule(function() check(function()
assert(api.session.create(root, { id = "a" }))
vim.fn.mkdir(root .. "/other", "p")
assert(api.session.create(root .. "/other", { id = "b" }))
local storage = require("sess.storage")
local metadata = assert(storage.read_metadata("b"))
metadata.cwd = root
assert(storage.write_metadata("b", metadata))
end) end) end })
]])
local ambiguous = start(
    "ambiguous",
    "",
    [[
assert(api.state.current() == nil)
assert(#select(3, api.session.list()) == 2)
]]
)
assert(ambiguous.stderr:find("ambiguous", 1, true))

-- A matched session with a missing snapshot is an error, never a replacement.
local record = vim.json.decode(table.concat(vim.fn.readfile(fixture.workspace_path()), "\n"))
local id = record.current_id
assert(vim.uv.fs_unlink(fixture.root .. "/store/sessions/" .. id .. "/session.json"))
local unavailable = start(
    "store",
    "",
    [[
assert(api.state.current() == nil)
assert(#select(3, api.session.list()) == 2)
]]
)
assert(unavailable.stderr:find("session.json", 1, true), unavailable.stderr)

local launch = fixture.directory("launch")
local target = fixture.directory("target space")
local dash = fixture.directory("launch/-dash")
local alias = launch .. "/target-alias"
assert(vim.uv.fs_symlink(target, alias))
local function auto_start(args, before, assertions, opts)
    opts = opts or { cwd = launch }
    local observer
    if opts.expect_no_session then
        observer = [[
vim.api.nvim_create_autocmd("VimEnter", { callback = function() vim.defer_fn(observe, 40) end })
]]
    else
        observer = [[
vim.api.nvim_create_autocmd("User", { pattern = { "SessCreated", "SessLoaded" },
    once = true, callback = function() vim.schedule(observe) end })
]]
    end
    return fixture.startup(
        string.format(
            [[
local root = vim.env.SESS_TEST_ROOT
%s
assert(require("sess").setup({ store_path = root .. "/auto", auto_save = false,
    tabline = { enabled = false } }))
local api = require("sess.api")
local function observe()
    check(function()
%s
    end)
end
%s
]],
            before or "",
            assertions,
            observer
        ),
        args,
        nil,
        opts
    )
end
local function assert_directory(path)
    return ("assert(api.state.current().metadata.cwd == %q)\n"):format(path)
        .. [[
assert(#api.state.active() == 1)
assert(vim.fn.getcwd() == api.state.current().metadata.cwd)
assert(vim.bo.buftype == "" and vim.bo.filetype ~= "netrw" and vim.bo.filetype ~= "directory")
assert(vim.fn.filereadable(root .. "/auto/resume.json") == 0)
]]
end

-- A directory relative to the original cwd is still the target after config
-- and a startup autocmd both change cwd, even when setup has not run yet.
auto_start(
    { "--startuptime", "+timing", "../target space" },
    [[
vim.cmd.cd(root)
vim.api.nvim_create_autocmd("VimEnter", { callback = function() vim.cmd.cd(root .. "/launch") end })
]],
    assert_directory(target)
        .. [[
vim.fn.writefile({ api.state.current().id }, root .. "/target-id")
]]
)
auto_start({ target }, nil, assert_directory(target) .. [[
assert(api.state.current().id == vim.fn.readfile(root .. "/target-id")[1])
assert(#select(3, api.session.list()) == 1)
]], { cwd = launch, plugins = true })
auto_start({ "target-alias" }, nil, assert_directory(target) .. [[
assert(api.state.current().id == vim.fn.readfile(root .. "/target-id")[1])
]])

-- Default browser for `nvim .`; then stock netrw (including its alternate
-- arg buffer and local cwd) on a separate, unmatched directory.
auto_start({ "." }, nil, assert_directory(launch), { cwd = launch, plugins = true })
auto_start({ "--", "-dash" }, nil, assert_directory(dash))
local netrw = fixture.directory("netrw target")
local netrw_init = "vim.g.loaded_nvim_dir_plugin = true"
auto_start(
    { "../netrw target" },
    netrw_init,
    assert_directory(netrw),
    { cwd = launch, plugins = true }
)
auto_start({ netrw }, netrw_init, assert_directory(netrw), { cwd = launch, plugins = true })

-- Netrw may be configured to wipe its transient listing instead of deleting it.
local customized = fixture.directory("customized netrw")
local netrw_wipe = netrw_init
    .. [[

vim.api.nvim_create_autocmd("FileType", { pattern = "netrw", callback = function()
    vim.opt_local.bufhidden = "wipe"
end })
]]
auto_start({ "." }, netrw_wipe, assert_directory(customized) .. [[
vim.fn.writefile({ api.state.current().id }, root .. "/customized-id")
]], { cwd = customized, plugins = true })
auto_start({ customized }, netrw_wipe, assert_directory(customized) .. [[
assert(api.state.current().id == vim.fn.readfile(root .. "/customized-id")[1])
]], { cwd = launch, plugins = true })

-- A corrupt catalog miss is not permission to create a replacement context.
local metadata = fixture.root
    .. "/auto/sessions/"
    .. vim.fn.readfile(fixture.root .. "/target-id")[1]
    .. "/metadata.json"
vim.fn.writefile({ "broken" }, metadata)
local corrupt = auto_start(
    { fixture.directory("unmatched") },
    nil,
    [[
assert(api.state.current() == nil)
assert(#select(3, api.session.list()) == 4)
]],
    { cwd = launch, expect_no_session = true }
)
assert(corrupt.stderr:find("catalog contains unusable records", 1, true), corrupt.stderr)
