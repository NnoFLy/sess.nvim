-- A cold transition can be invoked directly from terminal mode. Restore the
-- target without replaying the outgoing job or stopping the live terminal.
fixture.startup([[
local root = vim.env.SESS_TEST_ROOT
assert(require("sess").setup({ store_path = root .. "/store", auto_resume = false, auto_save = false }))
local api = require("sess.api")
vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = function()
    vim.schedule(function()
        local target_dir = root .. "/target"
        local target_file = target_dir .. "/file.txt"
        vim.fn.mkdir(target_dir, "p")
        assert(api.session.create(target_dir, { id = "target" }))
        vim.fn.writefile({ "cold target" }, target_file)
        vim.cmd.edit(target_file)
        assert(api.session.create(root, { id = "terminal" }))
        require("sess.state").set_view("target", nil)

        local terminal = vim.api.nvim_get_current_buf()
        local job = vim.fn.jobstart({ "sh", "-c", "sleep 60" }, { term = true })
        assert(job > 0)
        vim.keymap.set("t", "<F5>", function()
            check(function()
                assert(vim.api.nvim_get_mode().mode == "t")
                assert(api.session.load("target"))
                assert(api.state.current().id == "target")
                assert(vim.api.nvim_get_current_line() == "cold target")
                assert(vim.api.nvim_buf_is_valid(terminal))
                assert(vim.fn.jobwait({ job }, 0)[1] == -1)
            end)
        end)
        vim.cmd.startinsert()
        vim.defer_fn(function() vim.api.nvim_input("<F5>") end, 20)
    end)
end })
]])
