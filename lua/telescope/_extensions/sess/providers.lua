local api = require("sess.api")
local finders = require("telescope.finders")
local result_display = require("telescope._extensions.sess.result_display")
local workspace_groups = require("telescope._extensions.sess.workspace_groups")
local log = require("sess.log")
local state = require("sess.state")
local worktree = require("sess.worktree")
local search = require("sess.ui.search")
local rows = require("sess.ui.rows")

local function label(session)
    return session.metadata.name .. " · " .. session.metadata.cwd
end

local function row(id, name, detail, fields, value, columns)
    fields.name = fields.name or name
    fields.cwd = fields.cwd or ""
    return {
        id = id,
        ordinal = name .. "  " .. detail .. " " .. (fields.info or ""),
        fields = fields,
        data = value,
        columns = columns,
    }
end

local function terminal_name(entry)
    return entry.terminal and (entry.terminal.command or entry.terminal.id) or entry.name
end

local function terminal_id(entry)
    local terminal = entry.terminal
    return vim.inspect(
        terminal and { entry.session.id, terminal.id, terminal.generation, terminal.pane }
            or { entry.session.id, entry.buf, entry.job }
    )
end

local providers = {
    term = {
        filters = { "command", "session", "path" },
        action = "Attach to terminal",
        list = api.terminal.list,
        entry = function(entry)
            local name, owner = terminal_name(entry), entry.session
            return row(
                terminal_id(entry),
                name,
                label(owner),
                {
                    command = name,
                    session = owner.metadata.name,
                    cwd = owner.metadata.cwd,
                },
                entry,
                {
                    name = entry.kind == "builtin" and name:match("^term://.*//%d+:(.+)$") or name,
                    owner = owner.metadata.name,
                    path = owner.metadata.cwd,
                    detail = entry.kind == "persistent" and "tmux" or "Neovim",
                }
            )
        end,
        preview_async = function(entry, callback)
            local lines =
                { terminal_name(entry), "Session: " .. label(entry.session), "", "Terminal output" }
            return require("sess.terminal.inventory").preview_async(entry, function(output, err)
                callback(
                    vim.list_extend(lines, output or { "Output unavailable: " .. tostring(err) })
                )
            end)
        end,
        available = api.terminal.available,
        enter = api.terminal.open,
    },
    ws = {
        filters = { "path", "session", "pinned" },
        action = "Switch to workspace",
        list = function()
            local ok, err, entries, warnings = api.workspace.list()
            local listed, list_err, sessions, diagnostics = api.session.list()
            local by_id = {}
            for _, session in ipairs(sessions or {}) do
                by_id[session.id] = session.metadata.name
            end
            for _, entry in ipairs(entries or {}) do
                entry.names = by_id
            end
            return ok and listed,
                err or list_err,
                entries,
                vim.list_extend(warnings or {}, diagnostics or {})
        end,
        entry = function(entry)
            local record = entry.record
            local members = vim.tbl_map(function(id)
                return entry.names[id] or id
            end, record.active_ids)
            local detail = #members == 0 and "Empty workspace" or table.concat(members, ", ")
            local count = #members .. (#members == 1 and " session" or " sessions")
            local current = record.anchor == state.get_workspace_anchor()
            local columns = result_display.workspace(record.anchor, current, count, record)
            local item = row(record.anchor, record.anchor, detail, {
                cwd = record.anchor,
                session = table.concat(members, " "),
                pinned = record.pinned and "pinned" or "",
            }, entry, columns)
            item.metadata =
                { name = columns.name, pinned = record.pinned, last_used_at = record.last_used_at }
            item.search_fields = { _activity = current and 1 or 5 }
            return item
        end,
        preview = function(entry)
            local record = entry.record
            local lines = {
                "Workspace: " .. record.anchor .. (record.pinned and " (pinned)" or ""),
                rows.format_session_metadata(record, nil, nil, "unknown"),
                "",
            }
            if #record.active_ids == 0 then
                lines[#lines + 1] = "Empty workspace (no saved members)"
            end
            for i, id in ipairs(record.active_ids) do
                lines[#lines + 1] = ("%d. %s%s"):format(
                    i,
                    entry.names[id] or id,
                    id == record.current_id and " (opens focused)" or ""
                )
            end
            if #record.active_ids > 0 and not record.current_id then
                lines[#lines + 1] = "No saved current selection"
            end
            return lines
        end,
        available = function(entry)
            return api.workspace.available(entry.record.anchor, entry.identity)
        end,
        enter = function(entry)
            return api.workspace.switch_saved(entry.record.anchor, entry.identity)
        end,
    },
    trash = {
        filters = { "name", "path", "deleted" },
        action = "Restore snapshot without loading it",
        list = api.session.list_deleted,
        entry = function(entry)
            local deleted = os.date("%Y-%m-%d %H:%M:%S", entry.deleted_at)
            return row(
                entry.key,
                entry.metadata.name,
                entry.metadata.cwd .. " · " .. deleted,
                {
                    cwd = entry.metadata.cwd,
                    deleted = deleted,
                },
                entry,
                {
                    name = entry.metadata.name,
                    path = entry.metadata.cwd,
                    detail = deleted:sub(1, 16),
                }
            )
        end,
        preview = function(entry)
            return {
                label(entry),
                "Snapshot: " .. entry.key,
                "Session ID: " .. entry.id,
                "Deleted: " .. os.date("%Y-%m-%d %H:%M:%S", entry.deleted_at),
            }
        end,
        available = api.session.snapshot_available,
        enter = api.session.restore_snapshot,
        keep_open = true,
    },
    agent = {
        filters = { "tool", "status", "session", "path" },
        action = "Focus live agent terminal",
        list = api.agent.list_live,
        entry = function(entry)
            local agent, owner = entry.agent, entry.session
            return row(
                vim.inspect({ owner.id, agent.id, entry.identity }),
                agent.name,
                agent.status .. " · " .. label(owner),
                {
                    tool = agent.name .. " " .. agent.id,
                    status = agent.status,
                    session = owner.metadata.name,
                    cwd = owner.metadata.cwd,
                    info = agent.info,
                },
                entry,
                {
                    name = agent.name,
                    owner = owner.metadata.name,
                    path = owner.metadata.cwd,
                    detail = agent.status,
                }
            )
        end,
        preview = function(entry)
            return {
                entry.agent.name,
                "Status: " .. entry.agent.status,
                "Session: " .. label(entry.session),
                "Terminal: " .. (entry.identity.terminal_name or "(unnamed)"),
                entry.agent.info or "",
            }
        end,
        available = api.agent.live_available,
        enter = api.agent.focus_live,
    },
    wt = {
        filters = { "branch", "path", "status" },
        action = "Open or confirm creation of the selected Git worktree",
        preview = function(data)
            return worktree.preview(data.repo, data.row)
        end,
    },
    mark = {
        filters = { "mark", "name", "path" },
        action = "Jump to marked session",
        list = api.session.list_marks,
        entry = function(entry)
            if entry.stale or not entry.session then
                return nil
            end
            local target = entry.session
            return row(
                entry.mark .. ":" .. entry.id,
                "@" .. entry.mark,
                label(target),
                {
                    mark = "@" .. entry.mark,
                    name = target.metadata.name,
                    cwd = target.metadata.cwd,
                },
                entry,
                {
                    name = target.metadata.name,
                    path = target.metadata.cwd,
                    detail = "@" .. entry.mark,
                    detail_highlight = "mark",
                }
            )
        end,
        preview = function(entry)
            return {
                "Mark: @" .. entry.mark,
                "Session: " .. label(entry.session),
                "Session ID: " .. entry.id,
            }
        end,
        available = function(entry)
            local ok, err, target = api.session.get_by_mark(entry.mark)
            if
                not ok
                or target.id ~= entry.id
                or target.metadata.created_at ~= entry.session.metadata.created_at
            then
                return false, err or "mark moved to a different session"
            end
            return true
        end,
        enter = function(entry)
            return api.session.load(entry.session)
        end,
    },
}

local M = { by_key = providers }

local worktree_fields = { branch = true, cwd = true, status = true }

function M.worktree_finder(repo, prompt, status, search_options, display_options)
    local rows = repo and worktree.rows(repo) or {}
    local filters = search.parse(prompt, search_options, worktree_fields)
    local new = repo and #filters == 0 and worktree.new_row(repo, prompt)
    if new then
        rows[#rows + 1] = new
    end
    local columns = {}
    for _, entry in ipairs(rows) do
        local state_name = "new"
        if entry.kind == "worktree" then
            if entry.current then
                state_name = "current"
            elseif entry.active then
                state_name = "active"
            else
                state_name = "inactive"
            end
        end
        local detail = worktree.status(entry)
        columns[entry] = {
            name = entry.kind == "new" and entry.branch or worktree.label(entry),
            state = state_name,
            detail = (entry.kind == "local" or entry.kind == "remote") and detail .. " branch"
                or detail,
        }
    end
    local display = result_display.columns(columns, display_options or {})
    local rank = 0
    local finder = finders.new_table({
        results = rows,
        entry_maker = function(entry)
            rank = rank + 1
            local name, detail = worktree.label(entry), worktree.status(entry)
            local cwd = entry.path or (worktree.destination_root(repo) .. "/" .. entry.branch)
            local branch = entry.branch and (entry.branch .. " " .. name) or (entry.oid or "")
            return {
                value = {
                    provider = "wt",
                    id = entry.path or entry.ref or ("new:" .. entry.branch),
                    data = { repo = repo, row = entry, prompt = prompt },
                },
                display = display(entry),
                ordinal = table.concat({ name, branch, cwd, detail }, " "),
                search_fields = { branch = branch, cwd = cwd, status = detail },
                provider_fields = worktree_fields,
                wt_rank = rank,
            }
        end,
    })
    finder._sess_listing = status
    return finder
end

function M.finder(key, display_options, search_options)
    local provider = providers[key]
    local called, ok, err, entries, diagnostics = pcall(provider.list)
    if not called then
        err, ok, entries = ok, false, nil
    end
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
    end
    local fields = {}
    for _, field in ipairs(provider.filters) do
        fields[field == "path" and "cwd" or field] = true
    end
    local items, columns, ordered = {}, {}, {}
    for _, entry in ipairs(entries or {}) do
        local item = provider.entry(entry)
        if item then
            items[entry], columns[entry] = item, item.columns
            ordered[#ordered + 1] = item
        end
    end
    if key == "ws" then
        local mode = search_options and search_options.sort or "default"
        -- Start from name order (anchor breaks equal basename ties).
        ordered = search.sort_results(ordered, "name")
        ordered = search.sort_results(ordered, mode == "default" and "pinned" or mode)
        entries = vim.tbl_map(function(item)
            return item.data
        end, ordered)
    end
    local group_for, indent, group_warnings
    if workspace_groups.enabled(key) and next(items) then
        group_for, indent, group_warnings = workspace_groups.for_sessions(display_options)
    end
    local display = result_display.columns(columns, display_options or {}, indent)
    local finder = finders.new_table({
        results = entries or {},
        entry_maker = function(entry)
            local item = items[entry]
            if not item then
                return nil
            end
            return {
                value = { provider = key, id = item.id, data = item.data },
                display = display(entry),
                ordinal = item.ordinal,
                search_fields = item.fields,
                provider_fields = fields,
                workspace_group = group_for and group_for(entry.session.id),
            }
        end,
    })
    finder._sess_listing = not ok and "Listing failed"
        or (group_warnings or #(diagnostics or {}) > 0) and "Listing warnings"
        or nil
    return finder
end

return M
