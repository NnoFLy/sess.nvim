fixture.setup()

local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
local one = { id = "one", metadata = { name = "one", cwd = "/one" } }
local two = { id = "two", metadata = { name = "two", cwd = "/two" } }
local snapshot
api.active.initial_snapshot = function()
    return snapshot
end
api.active.snapshot_async = function(callback)
    callback(snapshot)
end

local stripe = "SessSidebarStripe"
local function background(group)
    return vim.api.nvim_get_hl(0, { name = group, link = false }).bg
end

vim.api.nvim_set_hl(0, "Normal", { bg = 0x000000, fg = 0xffffff })
vim.api.nvim_exec_autocmds("ColorScheme", {})
local dark_stripe = assert(background(stripe))
assert(dark_stripe > 0x141414 and dark_stripe < 0x333333)
vim.api.nvim_set_hl(0, "Normal", { bg = 0xffffff, fg = 0x000000 })
vim.api.nvim_exec_autocmds("ColorScheme", {})
local light_stripe = assert(background(stripe))
assert(light_stripe < 0xebebeb and light_stripe > 0xcccccc)
vim.o.background = "light"
vim.api.nvim_set_hl(0, "Normal", { fg = 0x000000 })
vim.api.nvim_exec_autocmds("ColorScheme", {})
fixture.equal(light_stripe, background(stripe))
vim.o.background = "dark"
vim.api.nvim_set_hl(0, "Normal", { fg = 0xffffff })
vim.api.nvim_exec_autocmds("ColorScheme", {})
fixture.equal(dark_stripe, background(stripe))

local namespace = vim.api.nvim_get_namespaces()["sess-sidebar"]
local function shaded_lines(buf)
    local lines = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, namespace, 0, -1, { details = true })) do
        if mark[4].line_hl_group then
            lines[mark[2] + 1] = mark[4].line_hl_group
        end
    end
    return lines
end

local function has_agent(buf, name)
    for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find(name, 1, true) then
            return true
        end
    end
    return false
end

-- New sessions follow the configured default without resetting manual choices.
for _, mode in ipairs({ "all", "none", "current" }) do
    snapshot = {
        sessions = { one },
        current_id = "one",
        agents_by_id = { one = { { id = "a", name = "agent-one", status = "idle" } } },
    }
    local options = { refresh_interval = 60000 }
    if mode ~= "all" then
        options.active_expand = mode
    end
    sidebar.configure(options)
    assert(sidebar.open())
    local win = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_win_get_buf(win)
    fixture.equal(mode ~= "none", has_agent(buf, "agent-one"))
    fixture.equal({ [3] = stripe, [4] = stripe }, shaded_lines(buf))
    if mode == "all" then
        vim.o.termguicolors = true
        local top, left = unpack(vim.api.nvim_win_get_position(win))
        local right = left + vim.api.nvim_win_get_width(win)
        vim.api.nvim_win_set_cursor(win, { 2, 0 })
        vim.cmd.redraw()
        local header = vim.fn.screenattr(top + 3, right)
        local detail = vim.fn.screenattr(top + 4, right)
        local child = vim.fn.screenattr(top + 5, right)
        fixture.equal(header, detail)
        assert(detail ~= child)
        vim.api.nvim_set_hl(0, stripe, { bg = 0x224466 })
        vim.api.nvim_exec_autocmds("ColorScheme", {})
        fixture.equal(0x224466, background(stripe))
        vim.cmd.redraw()
        local shaded = vim.fn.screenattr(top + 3, right)
        assert(shaded ~= header)
        fixture.equal(shaded, vim.fn.screenattr(top + 4, right))
        fixture.equal(child, vim.fn.screenattr(top + 5, right))
        vim.api.nvim_win_set_cursor(win, { 3, 0 })
        vim.cmd.redraw()
        assert(vim.fn.screenattr(top + 3, right) ~= shaded, "cursor line must show on shaded rows")
    end
    if mode ~= "none" then
        vim.api.nvim_win_set_cursor(win, { 3, 0 })
        vim.fn.maparg("<Tab>", "n", false, true).callback()
        assert(not has_agent(buf, "agent-one"))
    end

    -- The new session can arrive before its agents are hydrated.
    snapshot.sessions = { one, two }
    snapshot.current_id = "two"
    assert(sidebar.refresh())
    snapshot.agents_by_id.two = { { id = "b", name = "agent-two", status = "idle" } }
    assert(sidebar.refresh())
    assert(not has_agent(buf, "agent-one"), "refresh must preserve manual collapse")
    fixture.equal(mode ~= "none", has_agent(buf, "agent-two"))
    fixture.equal({ [3] = stripe, [4] = stripe, [5] = stripe, [6] = stripe }, shaded_lines(buf))
    assert(sidebar.refresh())
    fixture.equal(mode ~= "none", has_agent(buf, "agent-two"))

    -- Expanding and collapsing the first session shifts the next header.
    -- Navigation from a child uses its position in the committed rows.
    local toggle = vim.fn.maparg("<Tab>", "n", false, true).callback
    local next_header = vim.fn.maparg("<C-j>", "n", false, true).callback
    vim.api.nvim_win_set_cursor(win, { 3, 0 })
    assert(toggle())
    assert(has_agent(buf, "agent-one"))
    vim.api.nvim_win_set_cursor(win, { 5, 0 })
    assert(next_header())
    fixture.equal({ 6, 0 }, vim.api.nvim_win_get_cursor(win))
    vim.api.nvim_win_set_cursor(win, { 5, 0 })
    assert(toggle())
    assert(next_header())
    fixture.equal({ 5, 0 }, vim.api.nvim_win_get_cursor(win))
    fixture.equal({ [3] = stripe, [4] = stripe, [5] = stripe, [6] = stripe }, shaded_lines(buf))
    assert(sidebar.close())
    assert(sidebar.open())
    buf = vim.api.nvim_get_current_buf()
    assert(not has_agent(buf, "agent-one"), "reopen must preserve manual collapse")
    fixture.equal(mode ~= "none", has_agent(buf, "agent-two"))
    assert(sidebar.close())
end
