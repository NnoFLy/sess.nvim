-- Two genuine managed instances, coordinated so the earlier-started instance
-- exits last. Readers must observe whole selections, never merged memberships.
local root = fixture.root
fixture.startup([[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/store", smart_auto_load = "none", auto_save = false }))
vim.api.nvim_create_autocmd("VimEnter", { callback = function() vim.schedule(function() check(function()
local api = require("sess.api")
for _, id in ipairs({ "a", "b" }) do
    vim.fn.mkdir(root .. "/" .. id, "p")
    assert(api.session.create(root .. "/" .. id, { id = id }))
end
end) end) end })
]])
local path = root .. "/store/resume.json"
local function spawn(id, policy)
    policy = policy or "none"
    local config = root .. "/concurrent-" .. id .. ".lua"
    vim.fn.writefile(
        vim.split(
            string.format(
                [[
vim.opt.runtimepath:prepend(vim.env.SESS_TEST_REPO)
vim.opt.shadafile = "NONE"
vim.opt.swapfile = false
vim.opt.sessionoptions = { "buffers", "curdir", "tabpages", "winsize" }
local root = vim.env.SESS_TEST_ROOT
local id, policy = %q, %q
assert(require("sess").setup({ store_path = root .. "/store",
    smart_auto_load = policy == "none" and "none" or "auto", auto_save = false }))
vim.api.nvim_create_autocmd("VimEnter", { callback = function() vim.defer_fn(function()
    local api = require("sess.api")
    if policy == "directory" then
        local item = api.state.current()
        if not item or item.id ~= id then
            io.stderr:write("directory session not loaded")
            vim.cmd("cquit 1")
            return
        end
    else
        local ok, err = api.session.load(id)
        if not ok then
            io.stderr:write(err)
            vim.cmd("cquit 1")
            return
        end
    end
    vim.fn.writefile({ "ready" }, root .. "/ready-" .. id)
    local deadline = vim.uv.hrtime() + 8e9
    local function exit_when_released()
        if vim.fn.filereadable(root .. "/exit-" .. id) == 1 then
            vim.cmd("qa!")
        elseif vim.uv.hrtime() >= deadline then
            io.stderr:write("timed out waiting for exit release"); vim.cmd("cquit 1")
        else
            vim.defer_fn(exit_when_released, 5)
        end
    end
    exit_when_released()
end, 40) end })
]],
                id,
                policy
            ),
            "\n",
            { plain = true }
        ),
        config
    )
    local command = { vim.v.progpath, "--headless", "-u", config, "-i", "NONE", "--noplugin", "-n" }
    if policy == "directory" then
        command[#command + 1] = root .. "/" .. id
    end
    return vim.system(command, { text = true })
end
local a = spawn("a")
assert(vim.wait(5000, function()
    return vim.fn.filereadable(root .. "/ready-a") == 1
end))
local b = spawn("b")
assert(vim.wait(5000, function()
    return vim.fn.filereadable(root .. "/ready-b") == 1
end))
local allowed = { '["a","b"]', '["a"]', '["b"]' }
local function read_complete()
    local record = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
    assert(record.version == 1)
    assert(vim.tbl_contains(allowed, vim.json.encode(record.active_ids)))
    assert(vim.tbl_contains(record.active_ids, record.current_id))
    return record
end
for _, id in ipairs({ "b", "a" }) do
    local job = id == "b" and b or a
    vim.fn.writefile({ "exit" }, root .. "/exit-" .. id)
    for _ = 1, 100 do
        read_complete()
    end
    local result = job:wait(5000)
    assert(result.code == 0, result.stderr)
    fixture.equal({ id }, read_complete().active_ids)
end
fixture.equal("a", read_complete().current_id)

-- A bare owner and an isolated directory instance share the same catalog.
-- Starting without a record, test each order, with auto_save disabled in both.
for _, order in ipairs({ { "b", "a" }, { "a", "b" } }) do
    assert(vim.uv.fs_unlink(path))
    for _, id in ipairs({ "a", "b" }) do
        vim.fn.delete(root .. "/ready-" .. id)
        vim.fn.delete(root .. "/exit-" .. id)
    end
    local jobs = { a = spawn("a", "global"), b = spawn("b", "directory") }
    for _, id in ipairs(order) do
        assert(
            vim.wait(5000, function()
                return vim.fn.filereadable(root .. "/ready-" .. id) == 1
            end),
            id .. " did not start"
        )
    end
    local published
    for _, id in ipairs(order) do
        vim.fn.writefile({ "exit" }, root .. "/exit-" .. id)
        local result = jobs[id]:wait(5000)
        assert(result.code == 0, result.stderr)
        if id == "a" then
            fixture.equal({ "a" }, read_complete().active_ids)
            published = vim.fn.readfile(path, "b")
        elseif published then
            fixture.equal(published, vim.fn.readfile(path, "b"))
        else
            assert(vim.fn.filereadable(path) == 0)
        end
    end
end
