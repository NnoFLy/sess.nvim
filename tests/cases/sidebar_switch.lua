fixture.setup()
local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
local sess = require("sess")

for _, id in ipairs({ "alpha", "bravo", "charlie" }) do
    assert(api.session.create(fixture.directory(id), { id = id, name = id }))
end
local original_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(original_buf, 0, -1, false, { "unsaved work" })

local refreshes = {}
api.active.snapshot_async = function(done)
    local refresh = { done = done, snapshot = api.active.initial_snapshot() }
    refreshes[#refreshes + 1] = refresh
    return function()
        refresh.cancelled = true
        -- A provider can complete during cancellation.
        done(refresh.snapshot)
    end
end

sidebar.configure({ refresh_interval = 60000, cursor_follow = "tab" })
assert(sidebar.open())
local sidebar_buf = vim.api.nvim_get_current_buf()
local original_sidebar = vim.api.nvim_get_current_win()
local editor = require("sess.editor")
local function press(id)
    local win = vim.fn.bufwinid(sidebar_buf)
    assert(win > 0)
    vim.api.nvim_set_current_win(win)
    for line, text in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
        if text:find(id, 1, true) then
            vim.api.nvim_win_set_cursor(win, { line, 0 })
            local mapping = vim.fn.maparg("<CR>", "n", false, true)
            mapping.callback()
            return
        end
    end
    error("missing sidebar row for " .. id)
end

local function assert_current_tab()
    local win = vim.fn.bufwinid(sidebar_buf)
    fixture.equal(original_sidebar, win)
    fixture.equal(original_sidebar, editor.sidebar_window())
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local text = vim.api.nvim_buf_get_lines(sidebar_buf, row - 1, row, false)[1]
    assert(text:find("> 1:", 1, true), text)
end

local function wait_for_refresh(count)
    assert(vim.wait(1000, function()
        return #refreshes >= count
    end))
    fixture.equal(count, #refreshes)
end

-- A background probe neither consumes Enter nor gets to publish stale rows.
fixture.equal(1, #refreshes)
assert_current_tab()
local next_header = vim.fn.maparg("<C-j>", "n", false, true).callback
next_header()
local cursor = vim.api.nvim_win_get_cursor(0)[1]
local header = vim.api.nvim_buf_get_lines(sidebar_buf, cursor - 1, cursor, false)[1]
assert(header:find("alpha", 1, true), header)
fixture.equal("charlie", api.state.current().id)
press("alpha")
fixture.equal("alpha", api.state.current().id)
assert(refreshes[1].cancelled)
wait_for_refresh(2)
refreshes[1].done(refreshes[1].snapshot)
assert_current_tab()
assert(vim.api.nvim_get_current_buf() ~= sidebar_buf)

assert(sess.next_session())
assert(sess.next_session())
assert(sess.prev_session())
fixture.equal("bravo", api.state.current().id)
wait_for_refresh(3)
assert_current_tab()
assert(vim.api.nvim_get_current_buf() ~= sidebar_buf)

-- A failed load resumes the cancelled probe and preserves live edits.
local original_options = api.opts.get
api.opts.get = function()
    local options = original_options()
    options.hooks.before_transition = function()
        error("blocked switch")
    end
    return options
end
press("charlie")
fixture.equal("bravo", api.state.current().id)
assert(refreshes[3].cancelled)
wait_for_refresh(4)
assert(sidebar.is_open())
fixture.equal(original_sidebar, editor.sidebar_window())
assert(vim.bo[original_buf].modified)
fixture.equal({ "unsaved work" }, vim.api.nvim_buf_get_lines(original_buf, 0, -1, false))
assert(sidebar.close())
