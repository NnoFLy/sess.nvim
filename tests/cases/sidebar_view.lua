fixture.setup()
local api = require("sess.api")
local sessions = {
    { id = "a", metadata = { name = "Zulu", cwd = "/a", last_used_at = 1 } },
    { id = "b", metadata = { name = "Beta", cwd = "/b", last_used_at = 9, pinned = true } },
    { id = "c", metadata = { name = "Alpha", cwd = "/c", last_used_at = 3 } },
}
local snapshot = {
    sessions = sessions,
    current_id = "a",
    agents_by_id = {},
    marks_by_id = { a = "@z" },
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
local sidebar = require("sess.ui.sidebar")
local editor = require("sess.editor")
sidebar.configure({ mode = "agents", refresh_interval = 60000 })
assert(sidebar.open())
local win = vim.api.nvim_get_current_win()
local buf = vim.api.nvim_get_current_buf()
local function key(lhs)
    return vim.fn.maparg(lhs, "n", false, true).callback()
end
local function help_window()
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(win).relative ~= "" then
            return win, vim.api.nvim_win_get_buf(win)
        end
    end
    error("sidebar help window missing")
end
local function order(expected)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    fixture.equal(#expected * 2 + 3, #lines)
    for index, name in ipairs(expected) do
        local header = index * 2 + 1
        assert(lines[header]:find(name, 1, true), vim.inspect(lines))
        local session = vim.iter(sessions):find(function(item)
            return item.metadata.name == name
        end)
        local cwd = session.metadata.cwd
        assert(not lines[header]:find(cwd, 1, true), vim.inspect(lines))
        assert(lines[header + 1]:find(cwd, 1, true), vim.inspect(lines))
    end
    fixture.equal(lines[2], lines[#lines])
end
order({ "Zulu", "Beta", "Alpha" })
assert(sidebar.session_visible(sessions[1]))
assert(not sidebar.session_visible(sessions[2]))
assert(vim.api.nvim_buf_get_lines(buf, 2, 3, false)[1]:find("@z", 1, true))
for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    assert(mapping.lhs:lower() ~= "<c-s>", vim.inspect(mapping))
end

local rows = require("sess.ui.rows")

-- Pin display is opt-in for the sidebar; Telescope's shared default is unchanged.
local default_rows = rows.build_active(snapshot, {})
local pinned_rows = rows.build_active(snapshot, { show_pinned = true, show_metadata = false })
assert(not default_rows[2].display:find("★", 1, true))
assert(default_rows[2].display:find("/b", 1, true))
assert(pinned_rows[2].display:find("★", 1, true))
assert(pinned_rows[1].display:find("@z", 1, true))
local ascii =
    rows.build_active(snapshot, { show_pinned = true, show_metadata = false, icons = false })
assert(ascii[2].display:find("*", 1, true))
for width = 1, 24 do
    local width_rows = rows.build_active(snapshot, {
        show_pinned = true,
        available_width = width,
        path_on_second_line = true,
    })
    for _, row in ipairs(width_rows) do
        assert(vim.fn.strdisplaywidth(row.display) <= width)
        assert(vim.fn.strdisplaywidth(row.detail) <= width)
        assert(vim.trim(row.detail) ~= "")
        if width == 2 or width == 3 then
            fixture.equal(row.session.metadata.cwd, row.detail)
        end
    end
end

-- A failing native window creation cleans its scratch buffer without moving focus.
local before_buffers = vim.api.nvim_list_bufs()
local original_open_win = vim.api.nvim_open_win
vim.api.nvim_open_win = function()
    error("help open failure")
end
key("?")
vim.api.nvim_open_win = original_open_win
fixture.equal(win, vim.api.nvim_get_current_win())
for _, target in ipairs(vim.api.nvim_list_bufs()) do
    assert(vim.list_contains(before_buffers, target), "failed help left an orphan buffer")
end

-- Scrollable help includes every mapping and selection-specific restrictions,
-- excludes transient resources from captures, and leaves free cursor/view alone.
vim.api.nvim_win_set_cursor(win, { 1, 4 })
local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
key("?")
local help_win, help_buf = help_window()
fixture.equal(win, vim.api.nvim_get_current_win())
assert(vim.b[help_buf].sess_transient_ui)
assert(not sidebar.session_visible(sessions[1])) -- the float may obscure it
local text = table.concat(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false), "\n")
for _, lhs in ipairs({
    "<CR>",
    "<Tab>",
    "<S-Tab>",
    "<C-j>",
    "<C-k>",
    "<C-r>",
    "rr",
    "uu",
    "dd",
    "p",
    "yp",
    "<C-o>",
    "?",
    "q",
    "<Esc>",
    "<LeftMouse>",
    "<2-LeftMouse>",
}) do
    assert(text:find(lhs, 1, true), lhs)
end
assert(not text:find("<C-s>", 1, true))
assert(not text:find("Assign mark", 1, true))
assert(not text:find("Clear assigned mark", 1, true))
assert(text:find("cursor is not on a session, agent, or terminal row", 1, true))
local capture = require("sess.editor").capture()
assert(not capture.buffers[buf] and not capture.buffers[help_buf])
assert(vim.api.nvim_win_get_height(help_win) < vim.api.nvim_buf_line_count(help_buf))
local top = vim.fn.line("w0", help_win)
assert(key("<C-j>"))
assert(vim.fn.line("w0", help_win) > top)
assert(key("<C-k>"))
fixture.equal(top, vim.fn.line("w0", help_win))
fixture.equal(view, vim.api.nvim_win_call(win, vim.fn.winsaveview))
key("q")
assert(not vim.api.nvim_win_is_valid(help_win))
assert(not vim.api.nvim_buf_is_valid(help_buf))
fixture.equal(win, vim.api.nvim_get_current_win())
fixture.equal(view, vim.api.nvim_win_call(win, vim.fn.winsaveview))
vim.api.nvim_win_set_cursor(win, { 3, 0 })
key("?")
_, help_buf = help_window()
text = table.concat(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false), "\n")
assert(text:find("select an agent row", 1, true))
key("?") -- the same mapping toggles help off
assert(not vim.api.nvim_buf_is_valid(help_buf))
key("?")
help_win, help_buf = help_window()
vim.api.nvim_win_close(help_win, true)
assert(not vim.api.nvim_buf_is_valid(help_buf))
key("?")
help_win, help_buf = help_window()
vim.api.nvim_win_set_cursor(win, { 1, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
assert(not vim.api.nvim_win_is_valid(help_win))
fixture.equal(win, vim.api.nvim_get_current_win())
key("?")
help_win, help_buf = help_window()
local origin = vim.api.nvim_get_current_tabpage()
vim.cmd("tabnew")
assert(not vim.api.nvim_win_is_valid(help_win) and not vim.api.nvim_buf_is_valid(help_buf))
assert(sidebar.is_open())
local new_view = assert(editor.sidebar_window())
assert(new_view ~= win)
fixture.equal(buf, vim.api.nvim_win_get_buf(new_view))
fixture.equal(win, editor.sidebar_window(origin))
vim.cmd("tabprevious")
vim.cmd("2tabclose")
assert(not vim.api.nvim_win_is_valid(new_view))
fixture.equal(win, editor.sidebar_window())
vim.api.nvim_set_current_win(win)
key("?")
help_win, help_buf = help_window()
assert(sidebar.close())
assert(not vim.api.nvim_win_is_valid(help_win) and not vim.api.nvim_buf_is_valid(help_buf))
assert(sidebar.open())
win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
order({ "Zulu", "Beta", "Alpha" })
snapshot.sessions = { sessions[3], sessions[1], sessions[2] }
assert(sidebar.refresh())
order({ "Alpha", "Zulu", "Beta" })
assert(sidebar.close())
assert(sidebar.open())
win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
order({ "Alpha", "Zulu", "Beta" })
assert(sidebar.close())
