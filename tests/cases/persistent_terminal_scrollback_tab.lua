-- Switching tabs from Terminal mode must not send input to the scrollback renderer.
fixture.startup([[
local api = vim.api
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")
local record = { id = "terminal", running = true }
-- Use a real terminal job and renderer without connecting to any tmux server.
tmux.resolve = function() return record end
tmux.attach = function() return { "cat" } end
tmux.attached = function() return true end
tmux.same = function(a, b) return a == b end
tmux.check_completion = function() end
tmux.capture_scrollback_async = function(_, done) done("scrollback") end

vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = function()
    vim.schedule(function()
        assert(views.open(record))
        local live = api.nvim_get_current_buf()
        local tab = api.nvim_get_current_tabpage()
        local history
        vim.keymap.set("t", "<F5>", "<cmd>tabprevious<cr>")
        api.nvim_create_autocmd("TermEnter", { buffer = live, callback = function()
            if not history then
                vim.schedule(function() api.nvim_input("<C-\\><C-N>") end)
                return
            end
            vim.schedule(function()
                check(function()
                    assert(api.nvim_get_current_tabpage() == tab)
                    assert(api.nvim_get_current_buf() == live)
                    assert(not api.nvim_buf_is_valid(history))
                end)
            end)
        end })
        api.nvim_create_autocmd("BufEnter", { callback = function(event)
            if history or event.buf == live or views.live_buffer(event.buf) ~= live then
                return
            end
            history = event.buf
            vim.schedule(function()
                vim.cmd("tab terminal cat")
                api.nvim_create_autocmd("TermEnter", {
                    buffer = api.nvim_get_current_buf(),
                    once = true,
                    callback = function()
                        vim.schedule(function() api.nvim_input("<F5>i") end)
                    end,
                })
                vim.cmd.startinsert()
            end)
        end })
        vim.defer_fn(function()
            check(function()
                assert(history, "scrollback did not open")
                assert(api.nvim_tabpage_is_valid(tab), "terminal input closed the scrollback tab")
                error("terminal input did not resume the live view")
            end)
        end, 2000)
        vim.cmd.startinsert()
    end)
end })
]])
