assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    terminal_icons = false,
}))
local api = require("sess.api")
local git = require("sess.git")
local sidebar = require("sess.ui.sidebar")
local editor = require("sess.editor")

local prefix, suffix = string.rep("prefix", 6), string.rep("suffix", 6)
local sessions = {
    { id = "a", metadata = { name = prefix .. "A" .. suffix, cwd = fixture.root .. "/a" } },
    { id = "b", metadata = { name = prefix .. "B" .. suffix, cwd = fixture.root .. "/b" } },
}
for index = 3, 35 do
    sessions[index] = {
        id = "filler-" .. index,
        metadata = { name = "filler-" .. index, cwd = fixture.root },
    }
end
local snapshot = {
    sessions = sessions,
    current_id = "a",
    agents_by_id = { a = { { id = "worker", name = "wrk", status = "blocked" } } },
}
api.state.active = function()
    return sessions
end
api.state.current = function()
    return sessions[1]
end
api.active.initial_snapshot = function()
    return snapshot
end
api.active.snapshot_async = function(done)
    done(snapshot)
end
local status
local branch = "worktree/" .. string.rep("feature-", 8)
git.saved = function(session)
    return session.id == "a" and status or nil
end
git.refresh = function() end

local function key(lhs)
    return vim.fn.maparg(lhs, "n", false, true).callback()
end

for _, mode in ipairs({ "tabs", "agents" }) do
    sidebar.configure({ mode = mode, active_expand = "current", refresh_interval = 60000 }, true)
    assert(sidebar.open())
    local win = assert(editor.sidebar_window())
    local buf = vim.api.nvim_win_get_buf(win)
    local function find(fragment)
        for index, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
            if line:find(fragment, 1, true) then
                return index, line
            end
        end
    end
    fixture.equal(mode == "tabs", find("1: ") ~= nil)
    for _, width in ipairs({ 20, 25, 40 }) do
        vim.api.nvim_win_set_width(win, width)
        status = { branch = branch, ahead = 3, staged = 12, unstaged = 23, untracked = 34 }
        snapshot.agents_by_id.a[1].status = "blocked"
        assert(sidebar.refresh(false))
        local header, current = find("#1")
        assert(header and current:find("v * ", 1, true), current)
        local _, other = find("#2")
        assert(other and other:find("> o ", 1, true), other)
        assert(not sidebar.session_visible(sessions[1])) -- the displayed name is abbreviated
        local detail = vim.api.nvim_buf_get_lines(buf, header, header + 1, false)[1]
        assert(detail:find("! 1", 1, true), detail)
        assert(vim.fn.strdisplaywidth(current) <= width)
        assert(vim.fn.strdisplaywidth(other) <= width)
        assert(vim.fn.strdisplaywidth(detail) <= width)

        -- Navigate from the current header into its child, then refresh both
        -- agent and Git data without losing selection, viewport, or expansion.
        vim.api.nvim_win_set_cursor(win, { header, 0 })
        assert(key("<C-j>"))
        fixture.equal(find("#2"), vim.api.nvim_win_get_cursor(win)[1])
        assert(key("<C-k>"))
        fixture.equal(header, vim.api.nvim_win_get_cursor(win)[1])
        local child =
            assert(find("@ wrk"), vim.inspect(vim.api.nvim_buf_get_lines(buf, 0, 10, false)))
        vim.api.nvim_win_set_cursor(win, { child, 0 })
        vim.cmd.normal({ args = { "zt" }, bang = true })
        local view = vim.fn.winsaveview()
        status = { branch = "new-git", ahead = 1 }
        snapshot.agents_by_id.a[1].status = "working"
        assert(sidebar.refresh(false))
        assert(find("new-git"))
        assert(find("* 1"))
        fixture.equal(view, vim.fn.winsaveview())
        fixture.equal(child, find("@ wrk"))
        local _, refreshed = find("#1")
        fixture.equal(current, refreshed)
    end
    assert(sidebar.close())
end
