if vim.fn.exists(":restart") ~= 2 then
    return
end

local config = fixture.root .. "/restart.lua"
vim.fn.writefile(
    vim.split(
        [[
vim.opt.runtimepath:prepend(vim.env.SESS_TEST_REPO)
local root = vim.env.SESS_TEST_ROOT
local api = require("sess.api")
local native_loads = 0
vim.api.nvim_create_autocmd("SessionLoadPost", { callback = function()
    native_loads = native_loads + 1
end })
assert(require("sess").setup({
    store_path = root .. "/store",
    sidebar = { enabled = false },
    tabline = { enabled = false },
}))

vim.api.nvim_create_autocmd("VimEnter", {
    callback = function()
        if vim.v.startreason == "normal" then
            vim.defer_fn(function()
                vim.fn.writefile({ assert(api.state.current()).id }, root .. "/first")
                vim.fn.mkdir(root .. "/second", "p")
                assert(api.session.create(root .. "/second", { id = "second" }))
                vim.fn.writefile({ "last session" }, root .. "/second/file.txt")
                vim.cmd.edit(root .. "/second/file.txt")
                if vim.env.SESS_TEST_EXTERNAL_SESSION == "1" then
                    vim.fn.mkdir(root .. "/external/second", "p")
                    vim.cmd.mksession(vim.fn.fnameescape(root .. "/external/second/session.vim"))
                end
                vim.cmd.restart()
            end, 100)
        else
            vim.defer_fn(function()
                local result = {
                    reason = vim.v.startreason,
                    session = vim.v.this_session,
                    native_loads = native_loads,
                    current = (api.state.current() or {}).id,
                    active = vim.tbl_map(function(item) return item.id end, api.state.active()),
                    line = vim.api.nvim_get_current_line(),
                }
                local first = vim.fn.readfile(root .. "/first")[1]
                local ok, err = api.session.load(first)
                if not ok then io.stderr:write(err); vim.cmd("cquit 1"); return end
                assert(vim.v.this_session == result.session)
                assert(native_loads == result.native_loads)
                vim.fn.writefile({ vim.json.encode(result) }, root .. "/result")
                vim.cmd.qa()
            end, 100)
        end
    end,
})
]],
        "\n",
        { plain = true }
    ),
    config
)

local function restart(name, external)
    local root = fixture.directory(name)
    local address = root .. "/restart.sock"
    local result = root .. "/result"
    local attach = vim.mpack.encode({ 0, 1, "nvim_ui_attach", { 80, 24, { ext_linegrid = true } } })
    local child = vim.fn.jobstart({
        vim.v.progpath,
        "--embed",
        "--listen",
        address,
        "-u",
        config,
        "-i",
        "NONE",
        "-n",
    }, {
        cwd = root,
        env = {
            SESS_TEST_ROOT = root,
            SESS_TEST_EXTERNAL_SESSION = external and "1" or "",
        },
    })
    assert(child > 0)
    vim.fn.chansend(child, attach)
    local exit = vim.fn.jobwait({ child }, 5000)[1]
    if exit == -1 then
        vim.fn.jobstop(child)
        vim.fn.jobwait({ child }, 5000)
    end
    fixture.equal(0, exit)

    -- Reattach after the old editor has published its exit state.
    local ui = vim.fn.sockconnect("pipe", address)
    assert(ui > 0)
    vim.fn.chansend(ui, attach)
    assert(
        vim.wait(5000, function()
            return vim.fn.filereadable(result) == 1 and not vim.uv.fs_stat(address)
        end),
        "restarted editor did not report its session and exit"
    )
    local restored = vim.json.decode(vim.fn.readfile(result)[1])
    fixture.equal("restart", restored.reason)
    fixture.equal("last session", restored.line)
    fixture.equal(1, restored.native_loads)
    return restored
end

for _, external in ipairs({ false, true }) do
    local name = external and "external" or "native"
    local native = restart(name, external)
    fixture.equal({}, native.active)
    fixture.equal(nil, native.current)
    local root = fixture.root .. "/" .. name
    if external then
        fixture.equal(root .. "/external/second/session.vim", native.session)
    else
        fixture.equal("", native.session)
    end
    local history =
        vim.json.decode(vim.fn.readfile(fixture.workspace_path(root, name .. "/store"))[1])
    fixture.equal({ vim.fn.readfile(root .. "/first")[1], "second" }, history.active_ids)
    fixture.equal("second", history.current_id)
    fixture.equal(1, #vim.fn.readdir(root .. "/store/workspaces"))
end
