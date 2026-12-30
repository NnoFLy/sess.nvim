vim.o.showtabline = 2
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    terminal_icons = false,
    tabline = { show_agent_status = true, status_style = "auto" },
}))

local opts = require("sess.api.opts")
local sidebar = require("sess.ui.sidebar")
local tabline = require("sess.ui.tabline")
local tab_name = require("sess.tab_name")
local state = require("sess.state")
local session = { id = "project", metadata = { cwd = fixture.root } }
state.get_current_session = function()
    return session
end

local agents = {}
local seen
sidebar.tabline_agent = function(session_id, tab)
    fixture.equal(session.id, session_id)
    return "agent", agents[tab], seen
end
local states = { "blocked", "idle", "working", "unknown", "done" }
local names =
    { "x%界terminal", "idle-terminal", "working-terminal", "unknown-terminal", "done-terminal" }
for number, status in ipairs(states) do
    if number > 1 then
        vim.cmd.tabnew()
    end
    local tab = vim.api.nvim_get_current_tabpage()
    agents[tab] = status
    tab_name.set(tab, names[number])
end

local function render()
    local format = tabline.provider()
    local result = vim.api.nvim_eval_statusline(format, {
        use_tabline = true,
        maxwidth = vim.o.columns,
        highlights = true,
    })
    return result.str, format, result.highlights
end

local function expected(statuses)
    local labels = {}
    for number, name in ipairs(names) do
        local status = statuses[number]
        labels[number] = " " .. number .. ": " .. name .. (status and " " .. status or "") .. " "
    end
    return table.concat(labels)
end

local function has_highlight(text, highlights, label, group)
    local start = assert(text:find(label, 1, true)) - 1
    assert(
        vim.tbl_contains(highlights, function(highlight)
            return highlight.start == start and highlight.group == group
        end, { predicate = true }),
        label .. " should use " .. group
    )
end

fixture.equal("auto", opts.tabline_status_style())
vim.o.columns = 180
local text, format, highlights = render()
local full = expected({ "! needs input", "○ idle", "● working", "? unknown", "◇ finished" })
fixture.equal(full, text)
assert(format:find("x%%界terminal", 1, true))
for number = 1, #names do
    assert(format:find("%" .. number .. "T", 1, true), format)
end
has_highlight(text, highlights, "! needs input", "SessSidebarBlocked")
has_highlight(text, highlights, "◇ finished", "SessSidebarDone")

local compact = expected({ "!", "○", "●", "?", "◇" })
vim.o.columns = vim.fn.strdisplaywidth(compact)
fixture.equal(compact, render())

-- A sidebar heading reduces the available cells even when editor columns do not change.
local offset = 48
sidebar.tabline_geometry = function()
    return { col = 0, width = offset }
end
vim.o.columns = offset + 1 + 50
text, format, highlights = render()
assert(text:find("ACTIVE SESSIONS", 1, true), text)
assert(text:find("1: x%… !", 1, true), text)
for _, quiet in ipairs({ "○", "●", "?", "◇" }) do
    assert(not text:find(quiet, 1, true), text)
end
has_highlight(text, highlights, "!", "SessSidebarBlocked")
assert(format:find("%5T%#TabLineSel#", 1, true), format)
fixture.equal("x%%界terminal", tabline.label(vim.api.nvim_list_tabpages()[1]))
sidebar.tabline_geometry = function()
    return { col = 50, width = offset }
end
vim.o.columns = 50 + offset
text = render()
assert(text:find("5: don…", 1, true), text)
assert(text:find("ACTIVE SESSIONS", 1, true) > text:find("!", 1, true), text)

sidebar.tabline_geometry = function() end
vim.o.columns = 180
fixture.equal(full, render())
local style = "compact"
opts.tabline_status_style = function()
    return style
end
fixture.equal(compact, render())
style = "attention"
-- A done status with no attention metadata is not an unseen finish.
fixture.equal(expected({ "! needs input" }), render())
seen = false
fixture.equal(expected({ "! needs input", false, false, false, "◇ finished" }), render())
seen = true
fixture.equal(expected({ "! needs input" }), render())
style = "full"
text, format, highlights = render()
fixture.equal(full, text)
has_highlight(text, highlights, "◇ finished", "SessSidebarIdle")
opts.tabline_agent_status_enabled = function()
    return false
end
fixture.equal(expected({}), render())
