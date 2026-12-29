fixture.setup()
local editor = require("sess.editor")
local sidebar = require("sess.ui.sidebar")
local rollback = require("sess.lifecycle.editor_rollback")
local api = vim.api

local shared = api.nvim_get_current_buf()
local lines = {}
for i = 1, 200 do
    lines[i] = tostring(i)
end
api.nvim_buf_set_lines(shared, 0, -1, false, lines)
vim.cmd("rightbelow vsplit")
api.nvim_win_set_width(0, 27)
vim.cmd("rightbelow split")
api.nvim_win_set_cursor(0, { 80, 0 })
vim.cmd.lcd(fixture.directory("window"))
local selected = api.nvim_get_current_tabpage()
vim.cmd("0tabnew")
local first = api.nvim_get_current_buf()
local tab_cwd = fixture.directory("tab")
vim.cmd.tcd(tab_cwd)
api.nvim_set_current_tabpage(selected)
vim.wo.winfixbuf = true
local captured = editor.capture()

vim.cmd.tabfirst()
vim.wo.winfixbuf = true
local host = api.nvim_get_current_tabpage()
assert(sidebar.open(false))
local panel = assert(editor.sidebar_window(host))
local panel_buf = api.nvim_win_get_buf(panel)
api.nvim_win_set_width(panel, 17)
local panel_width = api.nvim_win_get_width(panel)
local closes = 0
api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(panel),
    callback = function()
        closes = closes + 1
    end,
})

local function check()
    fixture.equal(2, #api.nvim_list_tabpages())
    fixture.equal(host, api.nvim_get_current_tabpage())
    fixture.equal(2, vim.fn.tabpagenr())
    fixture.equal(shared, api.nvim_get_current_buf())
    assert(vim.wo.winfixbuf)
    fixture.equal({ 80, 0 }, api.nvim_win_get_cursor(0))
    local restored = api.nvim_list_tabpages()[1]
    local restored_panel = assert(editor.sidebar_window(restored))
    assert(restored_panel ~= panel and editor.is_sidebar_window(restored_panel))
    fixture.equal(panel_buf, api.nvim_win_get_buf(restored_panel))
    fixture.equal(2, #api.nvim_tabpage_list_wins(restored))
    fixture.equal(first, api.nvim_win_get_buf(assert(editor.editing_window(restored))))
    fixture.equal(panel_buf, api.nvim_win_get_buf(panel))
    fixture.equal(host, api.nvim_win_get_tabpage(panel))
    fixture.equal(panel_width, api.nvim_win_get_width(panel))
    fixture.equal(0, closes)
    fixture.equal(lines, api.nvim_buf_get_lines(shared, 0, -1, false))
    assert(vim.bo[shared].modified)
    local view = editor.capture()
    assert(not view.buffers[panel_buf])
    local tab = view.tabs[2]
    local left, right = unpack(tab.layout[2])
    assert(left[1] == "leaf" and right[1] == "col")
    local left_width = tab.windows[left[2]].width
    local right_width = tab.windows[right[2][1][2]].width
    -- Keep the 27-column split in proportion after adding the panel.
    assert(math.abs(right_width / (left_width + right_width) - 27 / (vim.o.columns - 1)) < 0.02)
    fixture.equal(fixture.directory("window"), tab.windows[tab.current].cwd)
end

local restored_panel_before_layout
local observe_restore = api.nvim_create_autocmd("DirChanged", {
    pattern = "tabpage",
    callback = function()
        if
            not restored_panel_before_layout
            and vim.v.event.cwd == tab_cwd
            and api.nvim_get_current_tabpage() ~= host
        then
            restored_panel_before_layout = assert(editor.sidebar_window())
            assert(api.nvim_get_current_buf() ~= first, "restored buffer was already placed")
        end
    end,
})
assert(editor.protected(function()
    return editor.restore(captured)
end))
api.nvim_del_autocmd(observe_restore)
fixture.equal(
    assert(restored_panel_before_layout),
    editor.sidebar_window(api.nvim_list_tabpages()[1])
)
check()

-- Invalid cwd in the second tab fails after the selected layout and first
-- tab have been replaced. Roll back around the very same panel.
local broken = vim.deepcopy(captured)
broken.tabs[1].cwd = fixture.root .. "/missing"
local ok, err = rollback.change(function()
    return editor.restore(broken)
end)
assert(not ok and err and not err:find("rollback failed", 1, true), tostring(err))
check()

-- DirChanged fires after the split's buffer was installed. A callback can
-- replace that buffer while local cwd and view state are still being applied.
local other = api.nvim_create_buf(false, false)
api.nvim_create_autocmd("DirChanged", {
    pattern = "window",
    callback = function()
        if api.nvim_get_current_buf() ~= shared then
            return
        end
        vim.wo.winfixbuf = false
        api.nvim_win_set_buf(0, other)
        return true
    end,
})
ok, err = rollback.change(function()
    return editor.restore(captured)
end)
assert(not ok and err:find("window buffer changed", 1, true), tostring(err))
assert(not err:find("rollback failed", 1, true), err)
check()

-- Empty-layout transitions must not replace a buffer installed by DirChanged.
local callback_buf
api.nvim_create_autocmd("DirChanged", {
    pattern = "global",
    once = true,
    callback = function()
        callback_buf = api.nvim_create_buf(false, true)
        vim.bo[callback_buf].bufhidden = "wipe"
        api.nvim_buf_set_lines(callback_buf, 0, -1, false, { "callback state" })
        api.nvim_win_set_buf(0, callback_buf)
    end,
})
ok, err = rollback.change(function()
    return editor.empty(fixture.directory("empty"))
end)
assert(not ok and err:find("editing root or sidebar changed", 1, true), tostring(err))
assert(not err:find("rollback failed", 1, true), err)
assert(api.nvim_buf_is_valid(callback_buf))
fixture.equal({ "callback state" }, api.nvim_buf_get_lines(callback_buf, 0, -1, false))
fixture.equal("wipe", vim.bo[callback_buf].bufhidden)
check()

-- A callback can irreversibly wipe a buffer. Rollback should restore what
-- remains but report the deleted leaf alongside the original error.
ok, err = rollback.change(function()
    api.nvim_buf_delete(first, { force = true })
    error("injected failure after buffer deletion")
end)
assert(not ok and err:find("injected failure after buffer deletion", 1, true), tostring(err))
assert(
    err:find("rollback failed:", 1, true) and err:find("could not restore deleted buffers", 1, true),
    err
)
fixture.equal(panel_buf, api.nvim_win_get_buf(panel))
fixture.equal(0, closes)
