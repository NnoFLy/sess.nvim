fixture.setup()
local api = require("sess.api")
local state = require("sess.state")
local groups = require("telescope._extensions.sess.workspace_groups")
local current = "/local/frontend"
state.get_workspace_anchor = function()
    return current
end
api.state.active = function()
    return { { id = "live" } }
end
api.workspace.list = function()
    return true,
        nil,
        {
            { record = { anchor = "/work/frontend", active_ids = { "other", "shared", "live" } } },
            { record = { anchor = current, active_ids = { "stale" } } },
            { record = { anchor = "/local/backend", active_ids = { "shared", "backend" } } },
        }
end

local group_for, indent, warnings = groups.for_sessions()
assert(not warnings)
fixture.equal("│ ", indent)
fixture.equal("● /local/frontend", group_for("live").heading)
fixture.equal("  /work/frontend", group_for("other").heading)
fixture.equal("  backend", group_for("backend").heading)
fixture.equal("  Shared workspaces", group_for("shared").heading)
fixture.equal("  No workspace", group_for("stale").heading)
assert(group_for("live").rank < group_for("backend").rank)
assert(group_for("backend").rank < group_for("other").rank)
assert(group_for("other").rank < group_for("shared").rank)
assert(group_for("shared").rank < group_for("stale").rank)

local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Pi", "shell", "Codex" })
local entries = {
    { workspace_group = group_for("live") },
    { workspace_group = group_for("live") },
    { workspace_group = group_for("other") },
}
local picker = {
    results_bufnr = buf,
    results_win = win,
    manager = {
        num_results = function()
            return #entries
        end,
        get_entry = function(_, index)
            return entries[index]
        end,
    },
    get_row = function(_, index)
        return index - 1
    end,
}
local ns = vim.api.nvim_get_namespaces()["sess.picker.workspace_groups"]
local function headings()
    return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

groups.render(picker)
local marks = headings()
fixture.equal(2, #marks)
fixture.equal(0, marks[1][2])
fixture.equal(2, marks[2][2])
fixture.equal("● /local/frontend", marks[1][4].virt_lines[1][1][1])
fixture.equal({ "Pi", "shell", "Codex" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
fixture.equal(1, vim.fn.winsaveview().topfill)

entries = { entries[3] } -- Filtering removes both rows in the current group.
groups.render(picker)
marks = headings()
fixture.equal(1, #marks)
fixture.equal("  /work/frontend", marks[1][4].virt_lines[1][1][1])
entries = {}
groups.render(picker)
fixture.equal({}, headings())
