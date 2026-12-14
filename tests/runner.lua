vim.opt.runtimepath:prepend(vim.env.SESS_TEST_REPO)
vim.opt.shadafile = "NONE"
vim.opt.swapfile = false
vim.opt.sessionoptions = { "buffers", "curdir", "tabpages", "winsize" }

local root = vim.env.SESS_TEST_ROOT
vim.fn.chdir(root)
vim.env.TMUX_TMPDIR = vim.fn.getcwd()
local process_id = 0
_G.fixture = {
    root = root,
    setup = function(store_name)
        assert(require("sess").setup({
            store_path = root .. "/" .. (store_name or "store"),
            auto_resume = false,
            auto_save = false,
        }))
    end,
    -- Run a genuine startup, without the harness's disqualifying -c launcher.
    startup = function(code, args, stdin, opts)
        opts = opts or {}
        process_id = process_id + 1
        local config = root .. "/startup-" .. process_id .. ".lua"
        local prelude = [[
vim.opt.runtimepath:prepend(vim.env.SESS_TEST_REPO)
vim.opt.shadafile = "NONE"
vim.opt.swapfile = false
vim.opt.sessionoptions = { "buffers", "curdir", "tabpages", "winsize" }
_G.check = function(fn)
    local ok, err = xpcall(fn, debug.traceback)
    if not ok then
        io.stderr:write(err .. "\n")
        vim.cmd("cquit 1")
    else
        vim.cmd("qa!")
    end
end
_G.after_startup = function(fn)
    local function ready()
        if require("sess.lifecycle.operation_scope").is_busy() then
            vim.defer_fn(ready, 10)
        else
            check(fn)
        end
    end
    vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = function()
        vim.defer_fn(ready, 40)
    end })
end
]]
        vim.fn.writefile(vim.split(prelude .. code, "\n", { plain = true }), config)
        local command = { vim.v.progpath, "--headless", "-u", config, "-i", "NONE", "-n" }
        if not opts.plugins then
            command[#command + 1] = "--noplugin"
        end
        vim.list_extend(command, args or {})
        local result = vim.system(command, { cwd = opts.cwd or root, stdin = stdin, text = true })
            :wait(10000)
        assert(
            result.code == 0,
            "startup failed: " .. (result.stderr or "") .. (result.stdout or "")
        )
        return result
    end,
    workspace_path = function(anchor, store_name)
        local identity = assert(require("sess.path").identity(anchor or root))
        return root
            .. "/"
            .. (store_name or "store")
            .. "/workspaces/"
            .. vim.fn.sha256(identity)
            .. ".json"
    end,
    directory = function(name)
        local path = root .. "/" .. name
        vim.fn.mkdir(path, "p")

        return path
    end,
    equal = function(expected, actual)
        assert(
            vim.deep_equal(expected, actual),
            "expected " .. vim.inspect(expected) .. ", got " .. vim.inspect(actual)
        )
    end,
}

local ok, err = xpcall(function()
    dofile(vim.env.SESS_TEST_CASE)
end, debug.traceback)
if not ok then
    io.stderr:write(err .. "\n")
    vim.cmd("cquit 1")
else
    vim.cmd("qa!")
end
