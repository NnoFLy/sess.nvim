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
assert(require("sess").setup({
    store_path = root .. "/store",
    smart_auto_load = "all",
    sidebar = { enabled = false },
    tabline = { enabled = false },
}))

vim.api.nvim_create_autocmd("VimEnter", {
    callback = function()
        if vim.v.startreason == "normal" then
            vim.schedule(function()
                assert(api.session.create(root, { id = "first" }))
                vim.fn.mkdir(root .. "/second", "p")
                assert(api.session.create(root .. "/second", { id = "second" }))
                vim.fn.writefile({ "last session" }, root .. "/second/file.txt")
                vim.cmd.edit(root .. "/second/file.txt")
                if vim.env.SESS_TEST_EXTERNAL_SESSION == "1" then
                    vim.fn.mkdir(root .. "/external/second", "p")
                    vim.cmd.mksession(vim.fn.fnameescape(root .. "/external/second/session.vim"))
                end
                vim.cmd.restart()
            end)
        else
            vim.defer_fn(function()
                vim.fn.writefile({ vim.json.encode({
                    reason = vim.v.startreason,
                    session = vim.v.this_session,
                    current = (api.state.current() or {}).id,
                    active = vim.tbl_map(function(item) return item.id end, api.state.active()),
                    line = vim.api.nvim_get_current_line(),
                }) }, root .. "/result")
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
    return restored
end

local restored = restart("managed")
fixture.equal({ "first", "second" }, restored.active)
fixture.equal("second", restored.current)

local native = restart("native", true)
fixture.equal({}, native.active)
fixture.equal(nil, native.current)
fixture.equal(fixture.root .. "/native/external/second/session.vim", native.session)
