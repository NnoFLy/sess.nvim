-- Disqualified launches can still manage and save sessions, but never publish.
local setup = [[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/store", auto_save = true, tabline = { enabled = false },
%s }))
local api = require("sess.api")
]]
fixture.startup(setup:format("auto_resume = false,") .. [[
after_startup(function()
    assert(api.session.create(root, { id = "a" }))
    assert(api.session.create(root .. "/directory target", { id = "other" }))
end)
]], nil, nil, { cwd = fixture.directory("directory target") })
local path = fixture.workspace_path()
assert(vim.fn.mkdir(vim.fs.dirname(path), "p") == 1)
local bytes =
    vim.json.encode({ version = 1, anchor = fixture.root, active_ids = { "a" }, current_id = "a" })
vim.fn.writefile({ bytes }, path, "b")
vim.fn.writefile({ "explicit content" }, fixture.root .. "/explicit.txt")
vim.fn.writefile({ "let g:script = 1" }, fixture.root .. "/explicit.vim")
fixture.startup([[
check(function()
    vim.cmd.edit("explicit.txt")
    vim.cmd.mksession("native.vim")
end)
]])
local directory = fixture.root .. "/directory target"
for _, case in ipairs({
    { { "explicit.txt" }, 'assert(vim.api.nvim_get_current_line() == "explicit content")' },
    { { "new-file.txt" }, 'assert(vim.api.nvim_buf_get_name(0):match("new%-file.txt$"))' },
    { { directory, "explicit.txt" }, "assert(vim.fn.argc() == 2)" },
    { { directory, "+let g:explicit = 1" }, "assert(vim.g.explicit == 1)" },
    { { "--", "explicit.txt" }, 'assert(vim.api.nvim_buf_get_name(0):match("explicit.txt$"))' },
    { { "-c", "let g:explicit = 1" }, "assert(vim.g.explicit == 1)" },
    { { "+let g:explicit = 1" }, "assert(vim.g.explicit == 1)" },
    { { "--cmd", "let g:explicit = 1" }, "assert(vim.g.explicit == 1)" },
    { { "-S", "explicit.vim" }, "assert(vim.g.script == 1)" },
    {
        { "-S", "native.vim" },
        [[
assert(vim.api.nvim_get_current_line() == "explicit content")
assert(vim.v.this_session == root .. "/native.vim")
]],
    },
    { { "-" }, 'assert(vim.api.nvim_get_current_line() == "stdin content")', "stdin content\n" },
    { {}, "", nil, 'vim.cmd("split")\n' },
    { {}, "", nil, nil, "auto_resume = false," },
    { {}, "", nil, nil, nil, true },
}) do
    local config = (case[4] or "") .. setup:format(case[5] or "")
    local assertions = case[2]
        .. [[
assert(api.state.current() == nil)
assert(#api.state.active() == 0)
local native_session = vim.v.this_session
assert(api.session.load("other"))
assert(vim.v.this_session == native_session)
vim.fn.writefile({ "manually managed" }, root .. "/saved-at-exit.txt")
vim.cmd.edit(root .. "/saved-at-exit.txt")
]]
    local code = config .. "after_startup(function()\n" .. assertions .. "\nend)"
    if case[6] then
        code = "after_startup(function()\n" .. config .. assertions .. "\nend)"
    end
    fixture.startup(code, case[1], case[3])
    fixture.equal({ bytes }, vim.fn.readfile(path, "b"))
    fixture.equal(1, #vim.fn.readdir(vim.fs.dirname(path)))
    local snapshot = vim.json.decode(
        table.concat(vim.fn.readfile(fixture.root .. "/store/sessions/other/session.json"), "\n")
    )
    assert(vim.iter(snapshot.buffers):any(function(buffer)
        return buffer.kind == "file" and buffer.path == fixture.root .. "/saved-at-exit.txt"
    end))
end
