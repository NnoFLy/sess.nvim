-- Eligibility is exercised with a real saved session at genuine startup.
local function setup(enabled)
    return string.format(
        [[
assert(require("sess").setup({
    store_path = vim.env.SESS_TEST_ROOT .. "/store",
    auto_resume = %s,
    auto_save = false,
    tabline = { enabled = false },
}))
]],
        tostring(enabled ~= false)
    )
end

local function observe(assertions)
    return [[
vim.api.nvim_create_autocmd("VimEnter", {
    callback = function()
        vim.defer_fn(function()
            check(function()
]] .. assertions .. [[
            end)
        end, 20)
    end,
})
]]
end

local function untouched(assertions)
    return observe((assertions or "") .. [[
        assert(require("sess.api").state.current() == nil)
        assert(#require("sess.api").state.active() == 0)
    ]])
end

local function restored(assertions)
    -- Observe committed loading instead of racing a timer against snapshot work.
    return [[
vim.api.nvim_create_autocmd("User", {
    pattern = "SessLoaded", once = true,
    callback = function() vim.schedule(function() check(function()
        local api = require("sess.api")
        assert(api.state.current().id == "startup")
        assert(#api.state.active() == 1 and api.state.active()[1].id == "startup")
        assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "restored context")
]] .. (assertions or "") .. [[
    end) end) end,
})
]]
end

fixture.startup(setup(false) .. observe([[
    local root = vim.env.SESS_TEST_ROOT
    local api = require("sess.api")
    assert(api.session.create(root, { id = "startup" }))
    vim.fn.writefile({ "restored context" }, root .. "/saved.txt")
    vim.cmd.edit(root .. "/saved.txt")
    assert(api.session.save())
]]))

local path = fixture.workspace_path()
assert(vim.fn.mkdir(vim.fs.dirname(path), "p") == 1)
local record =
    { version = 1, anchor = fixture.root, active_ids = { "startup" }, current_id = "startup" }
local function startup(code, args, stdin)
    vim.fn.writefile({ vim.json.encode(record) }, path)
    return fixture.startup(code, args, stdin)
end

startup(setup() .. restored())

startup(setup(false) .. untouched([[
    assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "")
]]))

for _, args in ipairs({
    { "-c", "let g:explicit = 1" },
    { "+let g:explicit = 1" },
    { "--cmd", "let g:explicit = 1" },
}) do
    startup(setup() .. untouched([[
        assert(vim.g.explicit == 1)
        assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "")
    ]]), args)
end

-- Ordinary option operands are not files or commands, even when prefixed '+'.
for _, args in ipairs({
    { "--startuptime", "+startup.log" },
    { "-W", "+keys" },
    { "-i", "+shada" },
    { "--" },
}) do
    startup(setup() .. restored(), args)
end

local original = fixture.root .. "/original.txt"
vim.fn.writefile({ "explicit file" }, original)
startup(setup() .. untouched([[
    assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "explicit file")
    assert(vim.api.nvim_buf_get_name(0):match("original.txt$"))
]]), { original })

startup(setup() .. restored(), { fixture.root })
startup(setup() .. untouched(), { "-o1", "-p1" })

vim.fn.writefile({ "separator file" }, fixture.root .. "/+literal")
startup(setup() .. untouched([[
    assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "separator file")
]]), { "--", "+literal" })

startup(setup() .. untouched([[
    assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "stdin content")
]]), { "-" }, "stdin content\n")

local script = fixture.root .. "/explicit.vim"
vim.fn.writefile({ "let g:explicit = 1" }, script)
startup(setup() .. untouched([[
    assert(vim.g.explicit == 1)
    assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "")
]]), { "-S", script })

-- Native session provenance still suppresses automatic loading.
startup(setup() .. [[
vim.v.this_session = "explicit-session.vim"
]] .. untouched([[
    assert(vim.v.this_session == "explicit-session.vim")
]]))

startup([[vim.v.this_session = "initial-native.vim"
]] .. setup() .. [[
vim.v.this_session = ""
]] .. untouched())

-- Meaningful editor layouts, cwd scopes and buffers veto restoration.
for _, preparation in ipairs({
    'vim.api.nvim_buf_set_lines(0, 0, -1, false, { "work" })',
    "vim.bo.modified = true",
    "vim.bo.readonly = true",
    'vim.bo.filetype = "explorer"',
    'vim.bo.buftype = "nofile"',
    'vim.cmd("split")',
    'vim.cmd("tabnew")',
    "vim.cmd.tcd(vim.fn.getcwd())",
    "vim.api.nvim_create_buf(true, false)",
    'local b = vim.api.nvim_create_buf(false, false); vim.api.nvim_buf_set_name(b, "hidden.txt")',
    'local b = vim.api.nvim_create_buf(false, false); vim.api.nvim_buf_set_lines(b, 0, -1, false, { "hidden work" })',
    'local b = vim.api.nvim_create_buf(false, true); vim.api.nvim_open_win(b, true, { relative = "editor", row = 0, col = 0, width = 8, height = 2 })',
}) do
    startup(
        'vim.api.nvim_create_autocmd("VimEnter", { callback = function()\n'
            .. preparation
            .. "\nend })\n"
            .. setup()
            .. untouched()
    )
end

-- Transient initialization is not an activity-history veto.
startup(setup() .. [[
vim.cmd("split")
vim.cmd("close")
]] .. restored())

-- A harmless extra unlisted empty normal buffer is not meaningful work.
startup(setup() .. [[
vim.api.nvim_create_buf(false, false)
]] .. restored())

-- Recheck the footprint after scheduled work, without treating every
-- programmatic editor action as typed input.
for _, case in ipairs({
    { 'vim.api.nvim_buf_set_lines(0, 0, -1, false, { "late work" })', untouched },
    { 'vim.cmd("split")', untouched },
    { "vim.cmd.lcd(vim.fn.getcwd())", untouched },
    { "vim.cmd.cd(vim.env.SESS_TEST_REPO)", restored },
}) do
    startup([[
vim.api.nvim_create_autocmd("VimEnter", {
    callback = function() vim.schedule(function()
]] .. case[1] .. [[
    end) end,
})
 ]] .. setup() .. case[2]())
end

-- Exercise real typed input, even when it leaves the editor empty and unchanged.
for _, typed in ipairs({ false, true }) do
    local input = [[
local listeners_before = vim.on_key()
vim.api.nvim_create_autocmd("VimEnter", { callback = function()
    vim.schedule(function()
        vim.api.nvim_feedkeys("l", ]] .. (typed and '"ntx"' or '"nx"') .. [[, false)
    end)
end })
]]
    local observe_input = typed and untouched or restored
    startup(input .. setup() .. observe_input([[assert(vim.on_key() == listeners_before)]]))
end

-- Internal managed reconfiguration invalidates old registrations and input
-- listeners. A deferred operation is one-shot, even with a synthetic VimEnter.
startup([[
local listeners_before = vim.on_key()
]] .. setup() .. [[
local group = vim.api.nvim_create_augroup("SessNvimInternal", { clear = true })
require("sess.startup").setup(group, true, function() error("stale registration") end)
vim.api.nvim_clear_autocmds({ group = group, event = "VimEnter" })
local calls = 0
require("sess.startup").setup(group, true, function(anchor)
    calls = calls + 1
    assert(anchor == vim.env.SESS_TEST_ROOT)
end)
]] .. untouched([[
assert(calls == 1)
assert(vim.on_key() == listeners_before)
vim.api.nvim_exec_autocmds("VimEnter", {})
assert(calls == 1)
]]))

-- Reconfiguration during the deferred gap cancels the older scheduled token;
-- late registration never performs catch-up loading.
startup([[
local listeners_before = vim.on_key()
vim.api.nvim_create_autocmd("VimEnter", { callback = function()
    vim.schedule(function()
        local group = vim.api.nvim_create_augroup("SessNvimInternal", { clear = true })
        require("sess.startup").setup(group, false, function() error("disabled") end)
    end)
end })
]] .. setup() .. untouched([[
assert(vim.on_key() == listeners_before)
]]))

startup(setup() .. [[
assert(require("sess.api").session.load("startup"))
local original_id = require("sess.api").state.current().id
]] .. observe([[
    assert(require("sess.api").state.current().id == original_id)
    assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "restored context")
]]))

-- A session started in the deferred gap still wins, even if then unloaded.
startup([[
vim.api.nvim_create_autocmd("VimEnter", { callback = function()
    vim.schedule(function()
        local api = require("sess.api")
        assert(api.session.load("startup"))
        assert(api.session.unload())
    end)
end })
]] .. setup() .. [[
vim.api.nvim_create_autocmd("User", { pattern = "SessUnloaded", once = true,
    callback = function() vim.schedule(function() check(function()
        assert(require("sess.state").has_managed_sessions())
        assert(require("sess.api").state.current() == nil)
        assert(#require("sess.api").state.active() == 0)
    end) end) end,
})
]])

startup([[
vim.api.nvim_create_autocmd("VimEnter", { callback = function()
    vim.schedule(function() vim.v.this_session = "late-native.vim" end)
end })
]] .. setup() .. untouched([[
assert(vim.v.this_session == "late-native.vim")
]]))

-- Active membership also disqualifies startup when no session is current.
startup(setup() .. [[
local api = require("sess.api")
local a = vim.fn.getcwd() .. "/active-a"
local b = vim.fn.getcwd() .. "/active-b"
vim.fn.mkdir(a, "p")
vim.fn.mkdir(b, "p")
assert(api.session.create(a))
local active_id = api.state.current().id
assert(api.session.create(b))
local c = vim.fn.getcwd() .. "/active-c"
vim.fn.mkdir(c, "p")
assert(api.session.create(c))
assert(api.session.load(b))
assert(api.session.delete(c))
assert(api.session.unload())
assert(api.state.current() == nil)
]] .. observe([[
    assert(require("sess.api").state.active()[1].id == active_id)
    assert(require("sess.api").state.current() == nil)
    assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "")
]]))

-- Late public setup does not install a catch-up mutation.
startup([[
vim.api.nvim_create_autocmd("VimEnter", {
    callback = function()
        vim.schedule(function()
            assert(require("sess").setup({
                store_path = vim.fn.getcwd() .. "/store",
                auto_save = false,
            }))
        end)
    end,
})
]] .. untouched([[
    assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "")
]]))

startup(setup() .. [[
local ok, err = require("sess").setup({ auto_resume = false })
assert(not ok and err:find("already loaded", 1, true))
]] .. restored())

-- Even an empty stdin read has explicit provenance. The actual '-' input path
-- above uses real stdin; this event covers Neovim's implicit-read notification.
startup(setup() .. [[
vim.api.nvim_exec_autocmds("StdinReadPre", {})
]] .. untouched([[
    assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "")
]]))
