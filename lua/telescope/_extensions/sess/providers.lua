local api = require("sess.api")
local finders = require("telescope.finders")
local result_display = require("telescope._extensions.sess.result_display")
local workspace_groups = require("telescope._extensions.sess.workspace_groups")
local log = require("sess.log")
local state = require("sess.state")
local worktree = require("sess.worktree")
local search = require("sess.ui.search")
local rows = require("sess.ui.rows")
local agent_status = require("sess.ui.agent_status")
local attention = require("sess.ui.attention")
local attention_clock = require("sess.ui.attention_clock")
local workload = require("sess.ui.workload_status")
local terminals = require("sess.ui.terminal")
local activity = require("sess.terminal.activity")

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

local function persistent_identity(owner, terminal)
    if not terminal or terminal.owner ~= owner then
        return nil
    end
    local parts = { "persistent" }
    for _, key in ipairs({ "owner", "id", "session", "window", "pane" }) do
        local value = terminal[key]
        if type(value) ~= "string" or value == "" then
            return nil
        end
        parts[#parts + 1] = value
    end
    if type(terminal.server) ~= "number" or terminal.server <= 0 then
        return nil
    end
    parts[#parts + 1] = terminal.server
    if type(terminal.pid) ~= "number" or terminal.pid <= 0 then
        return nil
    end
    parts[#parts + 1] = terminal.pid
    return vim.inspect(parts)
end

local function builtin_identity(owner, buf, job)
    if type(buf) == "number" and type(job) == "number" then
        return vim.inspect({ "builtin", owner, buf, job })
    end
end

local function terminal_identity(entry)
    if entry.kind == "persistent" then
        return persistent_identity(entry.session.id, entry.terminal)
    elseif entry.kind == "builtin" then
        return builtin_identity(entry.session.id, entry.buf, entry.job)
    end
end

local function terminal_id(entry)
    local proof = entry.proof and entry.proof.identity
    -- Retain selection on metadata redraws, not on workload replacement or
    -- completion. The pane alone is not the identity of an actionable row.
    return vim.inspect({
        terminal_identity(entry) or { entry.session.id, entry.terminal and entry.terminal.id },
        entry.terminal and entry.terminal.running,
        proof and proof.dev,
        proof and proof.ino,
    })
end

local function terminal_details(entry, directory, association, unavailable)
    local persistent = entry.kind == "persistent"
    local lines = terminals.details(entry, { directory = directory, unavailable = unavailable })
    lines[#lines + 1] = "Session root: " .. vim.fn.strtrans(entry.session.metadata.cwd)
    lines[#lines + 1] = "Backend: " .. (persistent and "tmux" or "Neovim")
    if directory then
        local heading = persistent and "Reported directory: " or "Last reported directory: "
        lines[#lines + 1] = heading .. vim.fn.strtrans(directory)
        lines[#lines + 1] = "Directory source: " .. (persistent and "tmux pane" or "OSC 7 report")
    elseif not entry.terminal or entry.terminal.running ~= false then
        lines[#lines + 1] = "Reported directory unavailable"
    end
    if association and not unavailable then
        lines[#lines + 1] = "Agent status: " .. agent_status.label(association.agent)
    end
    return lines
end

local providers = {
    term = {
        filters = { "command", "session", "path", "status" },
        list = api.terminal.list,
        entry = function(entry, directory, association, grouped)
            local name, owner = terminal_name(entry), entry.session
            local completed = entry.terminal and entry.terminal.running == false
            local result = workload.parts(entry)[1]
            return row(
                terminal_id(entry),
                name,
                label(owner)
                    .. " "
                    .. result.text
                    .. (association and " " .. agent_status.label(association.agent) or ""),
                {
                    command = name,
                    status = association and association.agent.status
                        or (completed and result.text or ""),
                    session = owner.metadata.name,
                    cwd = owner.metadata.cwd,
                },
                entry,
                {
                    name = association and association.agent.name or workload.process_name(entry),
                    terminal_icon_kind = workload.icon_kind(entry),
                    reported_directory = directory,
                    agent = association and association.agent,
                    group = grouped and (completed and "Completed" or "Live"),
                    workload = result,
                }
            )
        end,
        details = terminal_details,
        preview = function(entry, directory, association)
            local lines = terminal_details(entry, directory, association)
            if entry.terminal and entry.terminal.running == false then
                lines[#lines + 1] = "Status source: terminal listing; Inspect to recheck"
            end
            return lines
        end,
        preview_async = function(entry, callback, directory, association)
            return require("sess.terminal.inventory").preview_async(entry, function(output, err)
                local lines = terminal_details(entry, directory, association, output == nil)
                table.insert(lines, 1, vim.fn.strtrans(terminal_name(entry)))
                lines[#lines + 1] = ""
                if output then
                    lines[#lines + 1] = "Terminal output"
                    vim.list_extend(lines, output)
                else
                    lines[#lines + 1] = "Output unavailable: " .. tostring(err)
                    lines[#lines + 1] = "Refresh and reselect the terminal to retry."
                end
                callback(lines)
            end)
        end,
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
        action = attention.actions(nil).focus.label,
        list = api.agent.list_live,
        entry = function(entry)
            local agent, owner = entry.agent, entry.session
            return row(
                vim.inspect({ owner.id, agent.id, entry.identity.workload_id or entry.identity }),
                agent.name,
                agent.status .. " " .. agent_status.label(agent) .. " · " .. label(owner),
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
                    agent = agent,
                }
            )
        end,
        available = api.agent.live_available,
        enter = attention.focus,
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

-- Only discovery-time facts belong in the picker. The action still checks
-- fresh Git state and editor resources before confirming or removing anything.
local function worktree_removal_restriction(row)
    if row.kind ~= "worktree" then
        return "not a checkout"
    elseif row.missing or row.prunable then
        return "stale"
    elseif row.bare then
        return "bare"
    elseif row.main then
        return "main"
    elseif row.current then
        return "current"
    elseif row.locked then
        return "locked"
    elseif row.active then
        return "active session"
    end
end

local function can_inspect(value)
    return require("telescope._extensions.sess.preview").can_inspect(value)
end

providers.agent.can_inspect = can_inspect
providers.term.can_acknowledge_agent = can_inspect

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
        local restriction = entry.kind == "worktree" and worktree_removal_restriction(entry)
        if restriction then
            detail = detail .. " · no remove (" .. restriction .. ")"
        end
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
                    data = {
                        repo = repo,
                        row = entry,
                        prompt = prompt,
                        removal_restriction = worktree_removal_restriction(entry),
                    },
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

local function list(provider, previous, ...)
    local called, ok, err, entries, diagnostics = pcall(provider.list, ...)
    if not called then
        err, ok, entries = ok, false, nil
    end
    if not previous or not vim.deep_equal(previous.diagnostics, diagnostics) then
        log.diagnostics(diagnostics)
    end
    if not ok and (not previous or previous.ok or previous.error ~= err) then
        log.error(err)
    end
    return {
        entries = entries or {},
        ok = ok,
        error = err,
        diagnostics = diagnostics,
        warnings = #(diagnostics or {}) > 0,
    }
end

function M.agent_listing(previous)
    return list(providers.agent, previous, previous and { cache = true } or nil)
end

-- Index verified incarnations once per listing, never by display fields. An
-- ambiguous association is worse than no association.
function M.associate_terminals(listing, agents)
    local by_identity = {}
    for _, entry in ipairs(agents.entries) do
        local identity = entry.identity
        local id
        if identity and identity.persistent then
            id = persistent_identity(entry.session.id, identity.persistent)
        elseif identity then
            id = builtin_identity(entry.session.id, identity.bufnr, identity.job_id)
        end
        if id then
            by_identity[id] = by_identity[id] == nil and entry or false
        end
    end
    local associations = {}
    for _, entry in ipairs(listing.entries) do
        if not entry.terminal or entry.terminal.running ~= false then
            local id = terminal_identity(entry)
            associations[entry] = id and by_identity[id] or nil
        end
    end
    local changed = not vim.deep_equal(listing.associations, associations)
    listing.associations = associations
    return changed
end

function M.update_builtin_directories(listing, buf)
    local directories = listing.directories
    local changed = false
    for _, entry in ipairs(listing.entries) do
        if entry.kind == "builtin" and (not buf or buf == entry.buf) then
            local directory = require("sess.terminal.inventory").builtin_directory(entry)
            if directories[entry] ~= directory then
                directories[entry] = directory
                changed = true
            end
        end
    end
    return changed
end

function M.update_terminal_activity(listing)
    local changed = false
    for _, entry in ipairs(listing.entries) do
        local status = { idle = activity.is_idle(entry), name = workload.process_name(entry) }
        if not vim.deep_equal(status, listing.activity[entry]) then
            listing.activity[entry] = status
            changed = true
        end
    end
    return changed
end

function M.terminal_listing(on_change, options)
    local listing = list(providers.term, nil, options)
    listing.show_completed = options and options.completed
    listing.directories = {}
    listing.activity = {}
    M.update_builtin_directories(listing)
    M.update_terminal_activity(listing)
    local requests = {}
    local cancelled = false
    local function query_tmux_directory(entry)
        local previous, request = requests[entry], {}
        requests[entry] = request
        if previous and previous.cancel then
            previous.cancel()
        end
        request.cancel = require("sess.terminal.tmux").directory_async(
            entry.terminal,
            function(directory)
                if cancelled or requests[entry] ~= request then
                    return
                end
                requests[entry] = nil
                if listing.directories[entry] ~= directory then
                    listing.directories[entry] = directory
                    on_change()
                end
            end
        )
    end
    for _, entry in ipairs(listing.entries) do
        if entry.kind == "persistent" and entry.terminal.running then
            query_tmux_directory(entry)
        end
    end
    function listing.refresh_directory(entry)
        if
            cancelled
            or (entry.terminal and entry.terminal.running == false)
            or not vim.list_contains(listing.entries, entry)
        then
            return
        end
        if entry.kind == "persistent" then
            query_tmux_directory(entry)
        elseif M.update_builtin_directories(listing, entry.buf) then
            on_change()
        end
    end
    function listing.refresh_tmux_directory(owner, id)
        for _, entry in ipairs(listing.entries) do
            if
                entry.kind == "persistent"
                and entry.terminal.owner == owner
                and entry.terminal.id == id
            then
                return listing.refresh_directory(entry)
            end
        end
    end
    local function cancel_listing()
        cancelled = true
        for _, request in pairs(requests) do
            if request.cancel then
                request.cancel()
            end
        end
    end
    return listing, cancel_listing
end

function M.finder(key, display_options, search_options, listing, attention_only)
    local provider = providers[key]
    listing = listing or list(provider)
    local entries, directories, associations =
        listing.entries, listing.directories, listing.associations
    if attention_only then
        entries = attention.query(entries)
    end
    local fields = {}
    for _, field in ipairs(provider.filters) do
        fields[field == "path" and "cwd" or field] = true
    end
    local items, columns, ordered, terminal_ids = {}, {}, {}, {}
    for _, entry in ipairs(entries) do
        local item = provider.entry(
            entry,
            directories and directories[entry],
            associations and associations[entry],
            listing.show_completed
        )
        if item then
            items[entry], columns[entry] = item, item.columns
            ordered[#ordered + 1] = item
            if key == "term" then
                terminal_ids[item.id] = true
            end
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
    local group_for, indent, group_warnings, group_count
    if workspace_groups.enabled(key) and next(items) then
        group_for, indent, group_warnings, group_count =
            workspace_groups.for_sessions(display_options)
    end
    local options = vim.tbl_extend("force", {}, display_options or {})
    if key == "agent" or key == "term" then
        options.attention_now = options.attention_now or attention_clock.now()
    end
    local display = result_display.columns(columns, options, indent)
    local now, ages, labels, rank = options.attention_now, {}, {}, 0
    local finder = finders.new_table({
        results = entries,
        entry_maker = function(entry)
            local item = items[entry]
            if not item then
                return nil
            end
            rank = rank + 1
            local function render()
                local content, age = display(entry, now)
                ages[entry] = age
                labels[entry] = agent_status.age_label(item.columns.agent, now)
                if type(content) == "function" then
                    return content()
                end
                return content
            end
            local group = group_for and group_for(entry.session.id)
            local section
            if item.columns.group == "Live" then
                section = 1
            elseif item.columns.group == "Completed" then
                section = 2
            end
            return {
                value = {
                    provider = key,
                    id = item.id,
                    data = item.data,
                    reported_directory = item.columns.reported_directory,
                    agent_entry = key == "agent" and entry or associations and associations[entry],
                },
                display = options.attention_now and render or display(entry),
                attention_rank = attention_only and rank or nil,
                terminal_group = section,
                terminal_sort_rank = section
                    and ((section - 1) * (group_count or 1) + (group and group.rank or 1)),
                ordinal = item.ordinal,
                search_fields = item.fields,
                provider_fields = fields,
                workspace_group = group,
            }
        end,
    })
    if options.attention_now then
        -- Keep the fitted columns and skip formatting rows whose clock label
        -- hasn't changed, including on prompt completion and scrolling.
        finder._sess_attention_render = function(timestamp)
            now = timestamp
        end
        finder._sess_attention_age = function(result)
            local entry = key == "agent" and result.value.agent_entry or result.value.data
            local item = columns[entry]
            if not item then
                return
            end
            local label = agent_status.age_label(item.agent, now)
            if label == labels[entry] then
                return ages[entry], ages[entry]
            end
            local _, age = display(entry, now)
            if age == ages[entry] then
                labels[entry] = label
            end
            return age, ages[entry]
        end
    end
    finder._sess_terminal_ids = key == "term" and terminal_ids or nil
    finder._sess_attention_empty = attention_only and #entries == 0 and listing.ok
    finder._sess_listing = not listing.ok and "Listing failed"
        or (group_warnings or listing.warnings) and "Listing warnings"
        or nil
    return finder
end

return M
