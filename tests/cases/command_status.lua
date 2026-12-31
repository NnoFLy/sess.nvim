local alpha = fixture.directory("alpha")
fixture.directory("beta with space")
fixture.directory("empty")

for _, auto_resume in ipairs({ true, false }) do
    fixture.startup(
        ([[
local root = vim.env.SESS_TEST_ROOT
local alpha, beta, empty = root .. "/alpha", root .. "/beta with space", root .. "/empty"
local auto_resume = %s
assert(require("sess").setup({
    store_path = root .. "/store-" .. tostring(auto_resume),
    auto_resume = auto_resume,
    auto_save = false,
    log_level = "warn",
}))
require("sess.ui.command").setup()

after_startup(function()
    local scope = require("sess.lifecycle.operation_scope")
    local api = require("sess.api")
    local telescope_attempts = 0
    package.preload["telescope"] = function()
        telescope_attempts = telescope_attempts + 1
        error("Telescope unavailable")
    end
    assert(require("sess.storage").write_workspace(empty, {
        version = 1,
        anchor = empty,
        active_ids = {},
    }))

    local function expect(anchor, current, directory, count)
        local messages = {}
        local echo = vim.api.nvim_echo
        vim.api.nvim_echo = function(chunks, history)
            assert(history)
            messages[#messages + 1] = chunks[1][1]
        end
        local revision = scope.revision()
        local generation = api.state.active_generation()
        local cwd, win, buf = vim.fn.getcwd(), vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
        vim.cmd("Sess status")
        vim.api.nvim_echo = echo
        assert(#messages == 1)
        assert(messages[1] == table.concat({
            "Workspace anchor: " .. anchor,
            "Current session: " .. current,
            "Session directory: " .. directory,
            "Active sessions: " .. count,
            "Auto-resume: " .. (auto_resume and "enabled" or "disabled"),
        }, "\n"), messages[1])
        assert(scope.revision() == revision and api.state.active_generation() == generation)
        assert(vim.fn.getcwd() == cwd and vim.api.nvim_get_current_win() == win)
        assert(vim.api.nvim_get_current_buf() == buf and telescope_attempts == 0)
    end

    local unset = "none (no workspace is bound)"
    if auto_resume then
        expect(alpha, "alpha", alpha, 1)
    else
        expect(unset, "none", "none", 0)
    end
    vim.cmd("Sess load " .. vim.fn.fnameescape(beta))
    vim.cmd.lcd(root)
    assert(vim.fn.getcwd() == root)
    expect(auto_resume and alpha or unset, "beta with space", beta, auto_resume and 2 or 1)
    vim.cmd("Sess workspace " .. vim.fn.fnameescape(beta))
    expect(beta, "beta with space", beta, 1)
    vim.cmd("Sess workspace " .. vim.fn.fnameescape(empty))
    expect(empty .. " (empty workspace)", "none", "none", 0)
end)
]]):format(tostring(auto_resume)),
        nil,
        nil,
        { cwd = alpha }
    )
end
