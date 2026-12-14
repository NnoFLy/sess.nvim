-- Startup buffers are recoverable editor objects, not an outgoing session.
local function setup(enabled)
    return ([[
assert(require("sess").setup({
    store_path = vim.env.SESS_TEST_ROOT .. "/store", auto_resume = %s,
    auto_save = false, tabline = { enabled = false },
}))
]]):format(tostring(enabled ~= false))
end
local function observe(assertions)
    return [[
vim.api.nvim_create_autocmd("VimEnter", { callback = function()
    vim.defer_fn(function() check(function()
]] .. assertions .. [[
    end) end, 40)
end })
]]
end

fixture.startup(setup(false) .. observe([[
local root = vim.env.SESS_TEST_ROOT
local api = require("sess.api")
vim.fn.mkdir(root .. "/other", "p")
assert(api.session.create(root .. "/other", { id = "other" }))
vim.fn.writefile({ "other context" }, root .. "/other/saved.txt")
vim.cmd.edit(root .. "/other/saved.txt")
assert(api.session.save())
assert(api.session.create(root, { id = "startup" }))
vim.fn.writefile({ "restored context" }, root .. "/saved.txt")
vim.cmd.edit(root .. "/saved.txt")
assert(api.session.save())
]]))

local preparation = [[
local root = vim.env.SESS_TEST_ROOT
local original = {}
local function remember(buf, text)
    original[buf] = { text = text, hidden = vim.bo[buf].bufhidden }
    return buf
end
vim.o.hidden = true
vim.o.autowrite = true
vim.o.autowriteall = true
vim.fn.writefile({ "on disk" }, root .. "/unsaved.txt")
local named = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_name(named, root .. "/unsaved.txt")
vim.api.nvim_buf_set_lines(named, 0, -1, false, { "unsaved named" })
vim.bo[named].bufhidden = "wipe"
remember(named, "unsaved named")
local unnamed = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_lines(unnamed, 0, -1, false, { "unsaved unnamed" })
vim.bo[unnamed].bufhidden = "wipe"
remember(unnamed, "unsaved unnamed")
remember(vim.api.nvim_create_buf(false, true), "")
vim.cmd("split")
local plugin = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(0, plugin)
vim.bo[plugin].bufhidden = "wipe"
vim.api.nvim_buf_set_lines(plugin, 0, -1, false, { "plugin UI" })
remember(plugin, "plugin UI")
vim.cmd("new")
local terminal = vim.api.nvim_get_current_buf()
local job = vim.fn.jobstart({ "sh", "-c", "printf ready; sleep 60" }, { term = true })
assert(job > 0)
remember(terminal)
local floating = vim.api.nvim_create_buf(false, true)
vim.bo[floating].bufhidden = "wipe"
remember(floating, "")
vim.api.nvim_open_win(floating, true, {
    relative = "editor", row = 1, col = 1, width = 12, height = 3,
})
vim.cmd("tabnew")
vim.o.hidden = false
]]

local preserved = [[
for buf, saved in pairs(original) do
    assert(vim.api.nvim_buf_is_valid(buf), "startup buffer deleted: " .. buf)
    assert(vim.api.nvim_buf_is_loaded(buf), "startup buffer unloaded: " .. buf)
    assert(vim.bo[buf].bufhidden == saved.hidden)
    if saved.text then
        assert(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == saved.text)
    end
end
assert(vim.bo[named].modified and vim.bo[unnamed].modified)
assert(vim.fn.jobwait({ job }, 0)[1] == -1)
assert(vim.fn.readfile(root .. "/unsaved.txt")[1] == "on disk")
assert(not vim.o.hidden and vim.o.autowrite and vim.o.autowriteall)
]]

local path = fixture.workspace_path()
assert(vim.fn.mkdir(vim.fs.dirname(path), "p") == 1)
local bytes = vim.json.encode({
    version = 1,
    anchor = fixture.root,
    active_ids = { "startup", "other" },
    current_id = "startup",
})
-- Unsafe startup is a no-op regardless of missing, valid or corrupt history.
for _, history in ipairs({ false, bytes, "broken" }) do
    vim.fn.delete(path)
    if history then
        vim.fn.writefile({ history }, path)
    end
    fixture.startup(preparation .. setup() .. [[
local transient_calls = 0
assert(require("sess.editor").register_transient_owner({
    suspend = function() transient_calls = transient_calls + 1 end,
    resume = function() transient_calls = transient_calls + 1 end,
}))
]] .. observe(preserved .. [[
assert(require("sess.api").state.current() == nil)
assert(vim.bo[named].buflisted)
assert(#vim.api.nvim_list_tabpages() == 2)
assert(transient_calls == 0, "no-op startup recreated plugin UI")
assert(vim.fn.jobstop(job) == 1)
]]))
    if history then
        fixture.equal({ history }, vim.fn.readfile(path))
    else
        assert(vim.fn.filereadable(path) == 0)
    end
end
vim.fn.writefile({ bytes }, path)

-- Auto directory launches must leave an unsafe layout alone even if a saved
-- match exists. Simulate a browser that finishes after early VimEnter and
-- places its prompt over the original argument window.
for _, target in ipairs({ ".", fixture.directory("fresh-project") }) do
    fixture.startup(setup() .. [[
local browser, prompt
vim.api.nvim_create_autocmd("VimEnter", { callback = function()
    vim.schedule(function()
        browser = vim.api.nvim_create_buf(false, true)
        vim.bo[browser].bufhidden = "wipe"
        vim.api.nvim_buf_set_lines(browser, 0, -1, false, { "explorer state" })
        prompt = vim.api.nvim_open_win(browser, true, {
            relative = "editor", row = 1, col = 1, width = 16, height = 3,
        })
    end)
end })
]] .. observe([[
local api = require("sess.api")
assert(api.state.current() == nil)
assert(#select(3, api.session.list()) == 2)
assert(vim.api.nvim_win_is_valid(prompt))
assert(vim.api.nvim_get_current_buf() == browser)
assert(vim.api.nvim_get_current_line() == "explorer state")
]]), { target })
end

-- A directory-looking buffer with unrelated non-file state isn't a stock
-- placeholder. In particular, leave a running terminal job untouched.
fixture.startup(setup() .. [[
local terminal, job
vim.api.nvim_create_autocmd("VimEnter", { callback = function()
    vim.cmd("new")
    terminal = vim.api.nvim_get_current_buf()
    job = vim.fn.jobstart({ "sh", "-c", "sleep 60" }, { term = true })
    assert(job > 0)
end })
]] .. observe([[
assert(require("sess.api").state.current() == nil)
assert(#vim.api.nvim_list_wins() == 2)
assert(vim.api.nvim_get_current_buf() == terminal)
assert(vim.fn.jobwait({ job }, 0)[1] == -1)
assert(vim.fn.jobstop(job) == 1)
]]), { "." })
fixture.startup(setup() .. [[
vim.api.nvim_create_autocmd("VimEnter", { callback = function()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "modified directory" })
end })
]] .. observe([[
assert(require("sess.api").state.current() == nil)
assert(vim.bo.modified and vim.api.nvim_get_current_line() == "modified directory")
]]), { "." })

-- A before hook can introduce an unsafe layout after startup preflight. Leave
-- it alone for both first-launch creation and replay, and never publish later.
local fresh = fixture.root .. "/fresh-project"
for _, launch in ipairs({ { ".", fixture.root }, { fresh, fresh } }) do
    local target, anchor = unpack(launch)
    local hooked = fixture.startup([[
local root = vim.env.SESS_TEST_ROOT
local split
assert(require("sess").setup({
    store_path = root .. "/store", auto_save = false, tabline = { enabled = false },
    hooks = { before_transition = function()
        if split then return end
        vim.cmd("new")
        split = vim.api.nvim_get_current_win()
        vim.bo.buftype = "nofile"
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { "hook explorer" })
        vim.bo.modified = false
    end },
}))
]] .. observe([[
local api = require("sess.api")
assert(split and vim.api.nvim_win_is_valid(split))
assert(vim.api.nvim_get_current_line() == "hook explorer")
assert(not api.state.current())
assert(#select(3, api.session.list()) == 2)
vim.api.nvim_win_close(split, false)
assert(api.session.load("other"))
]]), { target })
    assert(hooked.stderr:find("workspace changes will not be remembered", 1, true))
    if anchor == fixture.root then
        fixture.equal({ bytes }, vim.fn.readfile(path))
    else
        assert(vim.fn.filereadable(fixture.workspace_path(anchor)) == 0)
    end
end

-- Harmless typed input before the deferred transition vetoes restoration even
-- when it leaves the original placeholder's contents and cursor unchanged.
fixture.startup(setup() .. [[
vim.api.nvim_create_autocmd("VimEnter", { callback = function()
    vim.schedule(function() vim.api.nvim_feedkeys("l", "ntx", false) end)
end })
]] .. observe([[
assert(require("sess.api").state.current() == nil)
assert(vim.bo.filetype == "directory" and not vim.bo.modified)
]]), { "." })
