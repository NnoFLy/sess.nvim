assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    notifications = { enabled = false },
    tabline = { enabled = false },
    sidebar = { active_expand = "all", refresh_interval = 60000, width = 60 },
}))

local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
local state = require("sess.state")
local tab_name = require("sess.tab_name")

local snapshot = {
    current_id = "current",
    sessions = {
        { id = "current", metadata = { name = "current session", cwd = fixture.root } },
        { id = "inactive", metadata = { name = "inactive session", cwd = fixture.root } },
    },
    agents_by_id = {},
}
api.active.initial_snapshot = function()
    return snapshot
end
api.active.snapshot_async = function(callback)
    callback(snapshot)
end

local function buffer(name)
    local buf = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(buf, fixture.root .. "/" .. name)
    return buf
end

local first, selected, replacement = buffer("first.lua"), buffer("selected.lua"), buffer("new.lua")
local view = {
    tabs = {
        {
            id = 100,
            current = 12,
            name = "saved title",
            windows = { [11] = { buf = first }, [12] = { buf = selected } },
            layout = { "row", { { "leaf", 11 }, { "leaf", 12 } } },
        },
        {
            id = 200,
            current = 21,
            windows = { [22] = { buf = first }, [23] = { buf = selected } },
            layout = { "row", { { "col", { { "leaf", 22 } } }, { "leaf", 23 } } },
        },
    },
    buffers = { [first] = true, [selected] = true },
}
state.set_view("inactive", view)
state.set_view("current", view)

local live_tab = vim.api.nvim_get_current_tabpage()
tab_name.set(live_tab, "live title")
assert(sidebar.open())
local buf = vim.api.nvim_get_current_buf()
local function has_row(text)
    for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find(text, 1, true) then
            return true
        end
    end
    return false
end
assert(has_row("> 1: live title"))
assert(has_row("1: saved title"))
assert(has_row("2: first.lua"))

local copies = 0
local deepcopy = vim.deepcopy
vim.deepcopy = function(value, ...)
    if type(value) == "table" and value.tabs and value.tabs[1] and value.tabs[1].id == 100 then
        copies = copies + 1
    end
    return deepcopy(value, ...)
end
local tick = vim.api.nvim_buf_get_changedtick(buf)
for _ = 1, 3 do
    assert(sidebar.refresh(false))
end
vim.deepcopy = deepcopy
fixture.equal(0, copies)
fixture.equal(tick, vim.api.nvim_buf_get_changedtick(buf))

local expected = {
    { id = 100, name = "saved title", winid = 12, bufnr = selected },
    { id = 200, winid = 22, bufnr = first },
}
local summaries = state.get_view_tab_summaries("inactive")
fixture.equal(expected, summaries)
summaries[1].name = "changed outside state"
summaries[2].bufnr = replacement
summaries[3] = { id = 300 }
fixture.equal(expected, state.get_view_tab_summaries("inactive"))
fixture.equal({}, state.get_view_tab_summaries("missing"))

view.tabs[1].name = nil
view.tabs[2].windows[22].buf = replacement
state.set_view("inactive", view)
tab_name.set(live_tab, "new live title")
assert(sidebar.refresh(false))
assert(has_row("> 1: new live title"))
assert(has_row("1: selected.lua"))
assert(has_row("2: new.lua"))
assert(not has_row("saved title"))
assert(not has_row("first.lua"))
