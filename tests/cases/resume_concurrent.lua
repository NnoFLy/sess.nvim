-- Different anchors are independent even with simultaneous editors. The same
-- anchor instead uses whole-record replacement in successful exit order.
local root = fixture.root
local a = fixture.directory("a")
local b = fixture.directory("b")
fixture.startup([[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/store", auto_resume = false, auto_save = false }))
after_startup(function()
    local api = require("sess.api")
    assert(api.session.create(root .. "/a", { id = "a" }))
    assert(api.session.create(root .. "/b", { id = "b" }))
end)
]])
local function record(anchor)
    return vim.json.decode(vim.fn.readfile(fixture.workspace_path(anchor))[1])
end
local children = {}
local function spawn(token, cwd, empty)
    local config = root .. "/" .. token .. ".lua"
    local ready, release = root .. "/ready-" .. token, root .. "/release-" .. token
    local code = ([[
vim.opt.runtimepath:prepend(vim.env.SESS_TEST_REPO)
assert(require("sess").setup({ store_path = vim.env.SESS_TEST_ROOT .. "/store", auto_save = false }))
vim.api.nvim_create_autocmd("User", { pattern = "SessLoaded", once = true, callback = function()
    vim.schedule(function()
        local api = require("sess.api")
        if %s then assert(api.session.unload()) end
        vim.fn.writefile({ "ready" }, %q)
        local function wait_for_exit()
            if vim.fn.filereadable(%q) == 1 then
                vim.cmd("qa!")
            else
                vim.defer_fn(wait_for_exit, 10)
            end
        end
        wait_for_exit()
    end)
end })
]]):format(tostring(empty), ready, release)
    vim.fn.writefile(vim.split(code, "\n"), config)
    local proc = vim.system(
        { vim.v.progpath, "--headless", "-u", config, "-i", "NONE", "--noplugin", "-n" },
        { cwd = cwd, text = true, timeout = 10000 }
    )
    children[#children + 1] = proc
    assert(
        vim.wait(4000, function()
            return vim.fn.filereadable(ready) == 1
        end),
        token .. " never became ready"
    )
    return function()
        vim.fn.writefile({ "exit" }, release)
        local result = proc:wait(5000)
        assert(result.code == 0, result.stderr)
    end
end

local ok, err = xpcall(function()
    for i = 1, 2 do
        vim.fn.delete(fixture.workspace_path(a))
        vim.fn.delete(fixture.workspace_path(b))
        local closers = { spawn("a" .. i, a), spawn("b" .. i, b) }
        closers[i]()
        closers[3 - i]()
        fixture.equal({ "a" }, record(a).active_ids)
        fixture.equal({ "b" }, record(b).active_ids)
    end
    local populated = spawn("same-populated", a)
    local emptied = spawn("same-empty", a, true)
    populated()
    fixture.equal({ "a" }, record(a).active_ids)
    emptied()
    fixture.equal({}, record(a).active_ids)
    fixture.equal({ "b" }, record(b).active_ids)
end, debug.traceback)
for _, proc in ipairs(children) do
    if not proc:is_closing() then
        proc:kill(15)
        proc:wait(5000)
    end
end
assert(ok, err)
