fixture.setup()
local api = vim.api
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")

-- Exercise real editor windows and terminal buffers without a tmux server.
local record = { owner = "owner", id = "terminal-id", session = "s1", running = true }
tmux.discover = function()
    return { record }, nil, {}
end
tmux.resolve = function(expected)
    fixture.equal(record, expected)
    return record
end
tmux.attach = function()
    return { "cat" }
end
tmux.attached = function()
    return true
end
tmux.same = function(a, b)
    return a == b
end

local other = api.nvim_get_current_win()
vim.cmd.vnew()
local slot = api.nvim_get_current_win()
local function placeholder()
    local buf = api.nvim_create_buf(false, true)
    views.remember_layout_target(buf, record.owner, record.id)
    api.nvim_win_set_buf(slot, buf)
    return buf
end

local function reconcile()
    local diagnostics = {}
    views.reconcile(record.owner, diagnostics)
    return diagnostics
end

local untouched = placeholder()
-- Restoring a saved layout can list a slot before terminal reconciliation.
vim.bo[untouched].buflisted = true
fixture.equal({}, reconcile())
local live = api.nvim_win_get_buf(slot)
local job = vim.b[live].terminal_job_id
assert(job and job > 0)
fixture.equal(record.id, views.focus_identity(live, record.owner))
assert(not api.nvim_buf_is_valid(untouched), "left an untouched terminal placeholder")

local function check_preserved(change)
    local buf = placeholder()
    change(buf)
    local diagnostics = reconcile()
    fixture.equal(1, #diagnostics)
    assert(diagnostics[1]:find("placeholder is no longer available", 1, true), diagnostics[1])
    fixture.equal(buf, api.nvim_win_get_buf(slot))
    fixture.equal(nil, views.snapshot_identity(buf, record.owner))
end

check_preserved(function(buf)
    local tick = api.nvim_buf_get_changedtick(buf)
    api.nvim_buf_call(buf, function()
        api.nvim_buf_set_lines(buf, 0, -1, false, { "then undone" })
        vim.cmd.undo({ mods = { silent = true } })
    end)
    fixture.equal({ "" }, api.nvim_buf_get_lines(buf, 0, -1, false))
    fixture.equal(false, vim.bo[buf].modified)
    assert(api.nvim_buf_get_changedtick(buf) > tick)
end)
check_preserved(function(buf)
    api.nvim_buf_set_name(buf, fixture.root .. "/repurposed")
end)
check_preserved(function(buf)
    vim.bo[buf].bufhidden = ""
end)
check_preserved(function(buf)
    vim.bo[buf].buftype = ""
end)
check_preserved(function(buf)
    vim.bo[buf].filetype = "text"
end)
check_preserved(function(buf)
    api.nvim_buf_set_lines(buf, 0, -1, false, { "keep this content" })
end)

local visible = placeholder()
api.nvim_create_autocmd("BufEnter", {
    buffer = live,
    once = true,
    callback = function()
        api.nvim_win_set_buf(other, visible)
    end,
})
fixture.equal({}, reconcile())
fixture.equal(live, api.nvim_win_get_buf(slot))
fixture.equal(visible, api.nvim_win_get_buf(other))
api.nvim_win_set_buf(other, api.nvim_create_buf(false, false))

local refused = placeholder()
local delete = api.nvim_buf_delete
api.nvim_buf_delete = function(buf, opts)
    if buf == refused then
        fixture.equal({}, opts)
        error("injected terminal placeholder deletion failure", 0)
    end
    return delete(buf, opts)
end
local ok, diagnostics = pcall(reconcile)
api.nvim_buf_delete = delete
assert(ok, diagnostics)
fixture.equal(live, api.nvim_win_get_buf(slot))
fixture.equal(job, vim.b[live].terminal_job_id)
assert(api.nvim_buf_is_valid(refused))
fixture.equal({
    "failed to remove terminal layout placeholder "
        .. record.id
        .. ": injected terminal placeholder deletion failure",
}, diagnostics)
