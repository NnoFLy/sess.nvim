local function launch(body, sidebar_options, store, auto_resume, editor)
    editor = editor or {}
    local config = string.format(
        [[
local store = vim.env.SESS_TEST_ROOT .. %q
local auto_resume = %s
assert(require("sess").setup({
    store_path = store,
    auto_resume = auto_resume,
    auto_save = false,
    exclude_filetypes = %s,
    sidebar = %s,
}))
require("sess.ui.command").setup()
local sidebar = require("sess.ui.sidebar")
vim.api.nvim_create_autocmd("VimEnter", {
    once = true,
    callback = function()
        local deadline = vim.uv.hrtime() + 2e9
        local function run()
            if auto_resume ~= false and not sidebar.is_open() and vim.uv.hrtime() < deadline then
                vim.defer_fn(run, 10)
                return
            end
            check(function()
%s
            end)
        end
        vim.schedule(run)
    end,
})
]],
        store or "/store",
        tostring(auto_resume == true),
        vim.inspect(editor.exclude_filetypes),
        sidebar_options or "{}",
        body
    )
    return fixture.startup(config, editor.args)
end

local path = fixture.root .. "/store/sidebar.json"
local function contents()
    return table.concat(vim.fn.readfile(path), "\n")
end

launch([[
assert(not sidebar.is_open())
assert(require("sess.api").session.create(vim.fn.getcwd(), { name = "startup" }))
vim.cmd("Sess sidebar")
assert(sidebar.is_open())
]])
fixture.equal({ version = 1, open = true }, vim.json.decode(contents()))

launch([[assert(not sidebar.is_open())]], "{ enabled = false }")
launch([[assert(not sidebar.is_open())]], nil, "/other-store")
launch(
    [[
assert(sidebar.is_open())
assert(require("sess.api").state.current().metadata.name == "startup")
local win = vim.fn.bufwinid("Sess Sidebar")
assert(win ~= vim.api.nvim_get_current_win())
local line = vim.api.nvim_win_get_cursor(win)[1]
local row = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), line - 1, line, false)[1]
assert(row:find("> 1:", 1, true))
]],
    nil,
    nil,
    true
)
launch([[
assert(sidebar.is_open())
vim.cmd("Sess sidebar")
assert(not sidebar.is_open())
]])
fixture.equal({ version = 1, open = false }, vim.json.decode(contents()))
launch([[assert(not sidebar.is_open())]])

-- A native close can immediately precede quit, before WinClosed settles.
launch([[assert(sidebar.open())]])
launch([[vim.api.nvim_win_close(vim.fn.bufwinid("Sess Sidebar"), false)]])
launch([[assert(not sidebar.is_open())]])

-- Preserve the prior preference if the store cannot publish the new one.
local failure = launch([[
assert(not sidebar.is_open())
assert(sidebar.open())
local rename = vim.uv.fs_rename
vim.uv.fs_rename = function(src, dst)
    if vim.fs.basename(dst) == "sidebar.json" then
        return nil, "injected sidebar write failure"
    end
    return rename(src, dst)
end
]])
assert(failure.stderr:find("injected sidebar write failure", 1, true), failure.stderr)
fixture.equal({ version = 1, open = false }, vim.json.decode(contents()))

-- A malformed record is skipped and reported without replacing it on exit.
assert(vim.fn.writefile({ '{"version":1,"open":"yes"}' }, path) == 0)
local malformed = contents()
local invalid = launch([[
assert(not sidebar.is_open())
assert(sidebar.open())
]])
assert(invalid.stderr:find("invalid sidebar state", 1, true), invalid.stderr)
fixture.equal(malformed, contents())

-- An older visibility-only record gains a width, even if the sidebar was
-- closed before exit. A narrower viewport does not replace the chosen width.
assert(vim.fn.writefile({ '{"version":1,"open":true}' }, path) == 0)
launch([[
local win = vim.fn.bufwinid("Sess Sidebar")
assert(vim.api.nvim_win_get_width(win) == 32)
vim.api.nvim_win_set_width(win, 55)
assert(sidebar.close())
]])
fixture.equal({ version = 1, open = false, width = 55 }, vim.json.decode(contents()))

launch(
    [[
assert(sidebar.open())
local win = vim.fn.bufwinid("Sess Sidebar")
assert(vim.api.nvim_win_get_width(win) == 55)
vim.o.columns = 40
assert(vim.api.nvim_win_get_width(win) < 55)
]],
    "{ width = 20 }"
)
fixture.equal({ version = 1, open = true, width = 55 }, vim.json.decode(contents()))

assert(vim.fn.writefile({ "Existing file" }, fixture.root .. "/notes.txt") == 0)
local saved_before_files = contents()
for _, file in ipairs({ "notes.txt", "new.txt" }) do
    launch(
        ([[
assert(vim.fn.expand("%%:t") == %q)
assert(not sidebar.is_open())
]]):format(file),
        nil,
        nil,
        nil,
        { args = { file } }
    )
    fixture.equal(saved_before_files, contents())
end
launch([[assert(sidebar.is_open())]], nil, nil, nil, { args = { fixture.directory("project") } })

local commit_message = fixture.root .. "/COMMIT_EDITMSG"
assert(vim.fn.writefile({ "Commit message" }, commit_message) == 0)
local commit_editor = { args = { commit_message } }
local stays_closed = [[
assert(vim.bo.filetype == "gitcommit")
assert(not sidebar.is_open())
]]

local saved_open = contents()
launch(stays_closed, nil, nil, nil, commit_editor)
fixture.equal(saved_open, contents())

launch([[
assert(sidebar.is_open())
assert(sidebar.close())
]])
local saved_closed = contents()
launch(stays_closed, nil, nil, nil, commit_editor)
fixture.equal(saved_closed, contents())

launch(stays_closed .. [[
vim.cmd("Sess sidebar")
assert(sidebar.is_open())
]], nil, nil, nil, commit_editor)
fixture.equal({ version = 1, open = true, width = 55 }, vim.json.decode(contents()))

local lua_file = fixture.root .. "/startup.lua"
assert(vim.fn.writefile({ "return true" }, lua_file) == 0)
local custom_editor = { args = { lua_file }, exclude_filetypes = { "lua" } }
local saved_before_custom = contents()
launch(
    [[
assert(vim.bo.filetype == "lua")
assert(not sidebar.is_open())
]],
    nil,
    nil,
    nil,
    custom_editor
)
fixture.equal(saved_before_custom, contents())
