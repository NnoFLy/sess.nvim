local api = require("sess.api")
local icons = require("sess.ui.icons")
local log = require("sess.log")
local state = require("sess.state")

local M = {}
local namespace = vim.api.nvim_create_namespace("sess.picker.workspace_groups")

function M.enabled(key)
    return key == "term" or key == "agent"
end

function M.for_sessions(options)
    local current = state.get_workspace_anchor()
    local symbols = icons.for_display(options)
    local ok, err, records, diagnostics = api.workspace.list()
    log.diagnostics(diagnostics)
    if not ok then
        log.warn(err)
    end

    local groups, names, membership = {}, {}, {}
    local function add(anchor)
        local name = vim.fs.basename(anchor)
        name = name ~= "" and name or anchor
        names[name] = (names[name] or 0) + 1
        local group = { anchor = anchor, name = name, current = anchor == current }
        groups[#groups + 1] = group
        return group
    end

    local live = current and add(current)
    for _, entry in ipairs(records or {}) do
        local record = entry.record
        if record.anchor ~= current then
            local group = add(record.anchor)
            for _, id in ipairs(record.active_ids) do
                -- Sessions are shared by the catalog, not owned by one workspace.
                membership[id] = membership[id] or {}
                table.insert(membership[id], group)
            end
        end
    end
    if live then
        for _, session in ipairs(api.state.active()) do
            membership[session.id] = { live }
        end
    end

    table.sort(groups, function(a, b)
        if a.current ~= b.current then
            return a.current
        end
        return a.anchor < b.anchor
    end)
    for rank, group in ipairs(groups) do
        local name = names[group.name] > 1 and group.anchor or group.name
        group.rank = rank
        group.heading = (group.current and symbols.state.current .. " " or "  ")
            .. vim.fn.strtrans(name)
    end
    local shared = { rank = #groups + 1, heading = "  Shared workspaces" }
    local unassigned = { rank = #groups + 2, heading = "  No workspace" }
    return function(id)
        local matches = membership[id]
        if not matches then
            return unassigned
        end
        return #matches == 1 and matches[1] or shared
    end,
        symbols.separator == "|" and "| " or "│ ",
        not ok or #(diagnostics or {}) > 0,
        unassigned.rank
end

function M.clear(buf)
    if buf and vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
    end
end

function M.render(picker)
    local buf, win, manager = picker.results_bufnr, picker.results_win, picker.manager
    M.clear(buf)
    if not (buf and win and manager and vim.api.nvim_win_is_valid(win)) then
        return
    end
    local previous, previous_section, headings = nil, nil, {}
    for i = 1, math.min(manager:num_results(), vim.api.nvim_buf_line_count(buf)) do
        local entry = manager:get_entry(i)
        local group = entry and entry.workspace_group
        if not group then
            break
        end
        if group ~= previous or entry.terminal_group ~= previous_section then
            local row = picker:get_row(i)
            headings[row + 1] = true
            -- Virtual lines aren't results: navigation, counts, and actions
            -- keep operating on the real Telescope entries only.
            vim.api.nvim_buf_set_extmark(buf, namespace, row, 0, {
                virt_lines = { { { group.heading, group.current and "Title" or "Directory" } } },
                virt_lines_above = true,
            })
            previous, previous_section = group, entry.terminal_group
        end
    end
    if next(headings) then
        vim.api.nvim_win_call(win, function()
            local view = vim.fn.winsaveview()
            if headings[view.topline] then
                vim.fn.winrestview({ topfill = 1 })
            end
        end)
    end
end

return M
