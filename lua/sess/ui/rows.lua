-- Picker-independent semantic rows.
--
-- This module deliberately knows about Sess domain values and display segments,
-- but not about picker entries, buffers, mappings, or lifecycle operations.
local path = require("sess.path")
local display = require("sess.ui.display")
local icons = require("sess.ui.icons")
local search = require("sess.ui.search")
local agent_status = require("sess.ui.agent_status")
local workload_status = require("sess.ui.workload_status")

local M = {}

local function text(value)
    return value == nil and "" or tostring(value)
end

local display_path = display.format_path

local function copy(value)
    if type(value) ~= "table" then
        return value
    end
    local ok, result = pcall(vim.deepcopy, value)
    return ok and result or value
end

local function identity(value)
    if value == nil then
        return ""
    end
    local ok, result = pcall(path.identity, text(value))
    return ok and result or text(value)
end

-- Length-prefixing avoids collisions from user-controlled names and paths.
local function part(value)
    value = text(value)
    return #value .. ":" .. value
end

--- Return a stable identity for a semantic row.
---@param kind string
---@param identity_value any
---@return string
function M.key(kind, identity_value)
    kind = text(kind)
    if type(identity_value) == "table" then
        if kind == "directory" or kind == "worktree" then
            identity_value = identity(identity_value.path or identity_value.cwd)
        elseif kind == "agent" then
            identity_value = table.concat({
                identity_value.session_id or identity_value.parent_key or "",
                identity_value.id or identity_value.agent_id or "",
            }, "\0")
        else
            identity_value = identity_value.id or identity_value.key or identity_value.name
        end
    end
    return part(kind) .. part(identity_value)
end

function M.session_key(id)
    return M.key("session", id)
end

function M.agent_key(session_id, agent_id)
    return M.key("agent", text(session_id) .. "\0" .. text(agent_id))
end

function M.directory_key(value)
    return M.key("directory", identity(value))
end

function M.deleted_key(id)
    return M.key("deleted_session", id)
end

local function display_options(options)
    options = copy(options or {})
    options.symbols = options.symbols or icons.for_display(options)
    options.highlights = options.highlights or {}
    options.ellipsis = options.ellipsis or options.symbols.ellipsis
    return options
end

local function pad(value, width)
    value = text(value)
    return value .. string.rep(" ", math.max(0, (width or 0) - display.display_width(value)))
end

local function status(value)
    local known = { working = true, idle = true, blocked = true, done = true, unknown = true }
    value = text(value):lower()
    return known[value] and value or "unknown"
end

local function state_for_session(session, options)
    local symbols = options.symbols
    if not session.id then
        return symbols.state.new, "new"
    elseif options.current_id == session.id then
        return symbols.state.current, "current"
    elseif options.active then
        return symbols.state.active, "active"
    end
    return symbols.state.inactive, "inactive"
end

local function relative_time(timestamp, now)
    timestamp = tonumber(timestamp)
    if not timestamp or timestamp <= 0 then
        return nil
    end
    local seconds = math.max(0, (now or os.time()) - timestamp)
    if seconds < 60 then
        return "now"
    elseif seconds < 3600 then
        return string.format("%dm ago", math.floor(seconds / 60))
    elseif seconds < 86400 then
        return string.format("%dh ago", math.floor(seconds / 3600))
    elseif seconds < 604800 then
        return string.format("%dd ago", math.floor(seconds / 86400))
    elseif seconds < 2592000 then
        return string.format("%dw ago", math.floor(seconds / 604800))
    elseif seconds < 31536000 then
        return string.format("%dmo ago", math.floor(seconds / 2592000))
    end
    return string.format("%dy ago", math.floor(seconds / 31536000))
end

function M.format_session_metadata(metadata, now, separator, missing_last)
    metadata = type(metadata) == "table" and metadata or {}
    return string.format(
        "last used %s %s age %s",
        relative_time(metadata.last_used_at, now) or missing_last or "never",
        separator or icons.separator,
        relative_time(metadata.created_at, now) or "unknown"
    )
end

local function agent_summary(agents, loaded, stale, separator)
    if not loaded then
        return "agents: loading"
    elseif stale then
        return "agents: stale"
    end
    local counts = {}
    for _, agent in ipairs(type(agents) == "table" and agents or {}) do
        if type(agent) == "table" then
            local state = status(agent.status)
            counts[state] = (counts[state] or 0) + 1
        end
    end
    if not next(counts) then
        return "agents: 0"
    end
    local statuses = {}
    for _, state in ipairs({ "working", "idle", "blocked", "done", "unknown" }) do
        if counts[state] then
            statuses[#statuses + 1] = tostring(counts[state]) .. " " .. state
        end
    end
    return "agents: " .. table.concat(statuses, separator and (" " .. separator .. " ") or " ")
end

local function session_path_part(session, options)
    local metadata = type(session.metadata) == "table" and session.metadata or {}
    local cwd = display_path(metadata.cwd or session.path, options.path_style)
    if options.path_width then
        cwd = display.truncate_middle(cwd, options.path_width, options.symbols.ellipsis)
    end
    return {
        text = cwd,
        highlight = options.highlights.cwd,
        truncate = "middle",
        ellipsis = options.symbols.ellipsis,
        shrink_priority = 1,
        min_width = 1,
        expendable = true,
        omit_priority = options.path_width == nil and 3 or nil,
    }
end

local function session_parts(session, options, hide_path)
    options = display_options(options)
    local symbols, highlights = options.symbols, options.highlights
    local tree = "  "
    if options.expandable and options.expanded then
        tree = symbols.tree.expanded
    elseif options.expandable then
        tree = symbols.tree.collapsed
    end

    local marker, state_name = state_for_session(session, options)
    local marker_highlight = highlights[state_name]
    if
        session.id
        and state_name ~= "current"
        and options.previous_id == session.id
        and (options.show_previous == true or options.show_metadata ~= false)
    then
        marker = symbols.metadata.previous
        marker_highlight = highlights.metadata or marker_highlight
    end

    local metadata = type(session.metadata) == "table" and session.metadata or {}
    local name = text(metadata.name or session.name)

    local parts = { { text = tree } }
    if
        options.show_pinned == true
        or (options.show_metadata ~= false and options.show_pinned ~= false)
    then
        local pinned = metadata.pinned == true
        parts[#parts + 1] = {
            text = pinned and (symbols.metadata.pinned .. " ") or "  ",
            highlight = pinned and highlights.metadata or nil,
            omit_priority = options.sidebar_header and (pinned and 1 or 3) or nil,
        }
    end
    parts[#parts + 1] = { text = marker .. " ", highlight = marker_highlight }
    parts[#parts + 1] = {
        text = pad(options.mark, options.mark_width or 2) .. " ",
        highlight = highlights.mark,
        omit_priority = 2,
    }
    local name_index = #parts + 1
    parts[name_index] = {
        text = options.sidebar_header and name or pad(name, options.name_width or 0),
        highlight = options.name_highlight or highlights.name,
        truncate = options.sidebar_header and "middle" or nil,
        ellipsis = options.sidebar_header and options.symbols.ellipsis or nil,
        shrink_priority = 3,
        min_width = 1,
    }
    if not hide_path then
        parts[#parts + 1] = { text = "  " }
        parts[#parts + 1] = session_path_part(session, options)
    end

    local secondary = options.session_metadata or options.agent_status
    local secondary_index
    if secondary then
        secondary_index = #parts + 1
        parts[#parts + 1] = {
            text = "  " .. text(secondary),
            highlight = options.status_highlight or highlights.metadata,
            omit_priority = options.agent_status and 4 or 3,
        }
    end
    local fit_width = options.path_width and nil or options.available_width
    local fitted = display.fit_parts(parts, fit_width)
    if fit_width and secondary_index and fitted[secondary_index].text ~= "" then
        local fitted_width = 0
        for _, part_value in ipairs(fitted) do
            fitted_width = fitted_width + display.display_width(part_value.text)
        end
        local gap = fit_width - fitted_width
        if gap > 0 then
            table.insert(fitted, secondary_index, { text = string.rep(" ", gap) })
        end
    end
    return fitted, name_index
end

local function parts_text(parts)
    local values = {}
    for _, part_value in ipairs(parts or {}) do
        values[#values + 1] = text(part_value.text)
    end
    return table.concat(values)
end

local function safe_fields(session, options)
    local ok, fields = pcall(search.fields_for_session, session, options)
    return ok and fields or {}
end

local function row_base(kind, value, options)
    local row = copy(value or {})
    row.kind = kind
    row.value = copy(value or {})
    if type(row.value) == "table" then
        row.value.kind = kind
        row.value.key = options.key
    end
    row.key = options.key
    row.parent_key = options.parent_key
    row.depth = options.depth or 0
    row.expandable = options.expandable == true
    row.expanded = options.expanded == true
    row.actions = copy(options.actions or {})
    return row
end

local function session_detail(left, agents, options, loaded, stale)
    local width = options.available_width
    local fitted = display.fit_parts(left, width)
    if options.show_agent_summary == false then
        return fitted
    end
    local summary_options = {
        loaded = loaded,
        stale = stale,
        symbols = options.symbols,
        highlights = options.highlights,
    }
    local summary = agent_status.summary(agents, summary_options)
    if #summary == 0 then
        return fitted
    end
    local gap = 2
    if
        width
        and display.display_width(parts_text(left))
                + gap
                + display.display_width(parts_text(summary))
            > width
    then
        local minimum_left = 0
        for _, piece in ipairs(left) do
            if piece.shrink_priority then
                minimum_left = minimum_left
                    + math.min(piece.min_width or 0, display.display_width(piece.text))
            elseif piece.omit_priority == nil and not piece.text:match("^%s*$") then
                minimum_left = minimum_left + display.display_width(piece.text)
            end
        end
        -- Reserve room for attention before optional Git counts or paths.
        local first_width = display.display_width(summary[1].text)
        gap = math.min(gap, math.max(1, width - minimum_left - first_width))
        local summary_width = math.max(first_width, width - minimum_left - gap)
        summary = agent_status.summary(agents, summary_options, math.min(width, summary_width))
        if #summary == 0 then
            return fitted
        end
    end
    if width then
        local remaining = width - display.display_width(parts_text(summary))
        fitted = display.fit_parts(left, math.max(0, remaining - gap))
        gap = remaining - display.display_width(parts_text(fitted))
    end
    if gap > 0 then
        fitted[#fitted + 1] = { text = string.rep(" ", gap) }
    end
    vim.list_extend(fitted, summary)
    return fitted
end

local function active_session_row(session, view, options, widths)
    local agents = type(view.agents_by_id) == "table" and view.agents_by_id[session.id] or {}
    if type(agents) ~= "table" then
        agents = {}
    end
    local mark = type(view.marks_by_id) == "table" and view.marks_by_id[session.id] or ""
    local current = view.current_id == session.id
    local stale = type(view.stale_by_id) == "table" and view.stale_by_id[session.id] == true
    local loaded = view.agents_loaded_by_id == nil
        or (
            type(view.agents_loaded_by_id) == "table"
            and view.agents_loaded_by_id[session.id] == true
        )
    local fields = safe_fields(session, {
        mark = mark,
        current = current,
        active = true,
        previous = view.previous_id == session.id,
        agents = agents,
    })
    local detail_parts = options.details_by_id and options.details_by_id[session.id]
    local summary
    if
        not options.path_on_second_line
        and not detail_parts
        and options.show_agent_summary ~= false
    then
        summary = agent_summary(agents, loaded, stale, options.symbols.separator)
    end
    local parts, name_index = session_parts(session, {
        sidebar_header = options.path_on_second_line,
        expandable = true,
        expanded = options.expanded,
        active = true,
        current_id = view.current_id,
        previous_id = view.previous_id,
        mark = mark,
        mark_width = widths.mark,
        name_width = widths.session_name,
        show_pinned = options.show_pinned == true,
        show_previous = options.show_previous,
        name_highlight = current and (options.highlights.current or options.highlights.name)
            or options.highlights.active,
        status_highlight = stale and options.highlights.stale or nil,
        agent_status = summary,
        show_metadata = options.show_metadata,
        path_style = options.path_style,
        available_width = options.available_width,
        symbols = options.symbols,
        highlights = options.highlights,
    }, options.path_on_second_line)
    local row = row_base("session", session, {
        key = M.session_key(session.id),
        depth = 0,
        expandable = true,
        expanded = options.expanded,
        actions = { load = true, unload = true, focus = true },
    })
    row.session_id = session.id
    row.current = current
    row.session = session
    row.value.session_id = session.id
    row.value.current = current
    row.session_name_part = options.path_on_second_line and name_index or nil
    row.display_parts = parts
    row.display = parts_text(parts)
    if detail_parts then
        row.detail_parts = session_detail(detail_parts, agents, options, loaded, stale)
    elseif options.path_on_second_line then
        local width = options.available_width
        -- Leave room for both ends of a truncated path before adding indent.
        local indent = (not width or width > 4) and "  " or ""
        row.detail_parts = session_detail({
            { text = indent, omit_priority = 4 },
            session_path_part(session, options),
        }, agents, options, loaded, stale)
    end
    row.detail = row.detail_parts and parts_text(row.detail_parts) or nil
    row.search_fields = fields
    row.ordinal = search.ordinal(fields)
    return row, agents, mark
end

local function finish_sidebar_headers(headers, options)
    local groups = {}
    for _, row in ipairs(headers) do
        local name = row.display_parts[row.session_name_part].text
        groups[name] = groups[name] or {}
        table.insert(groups[name], row)
    end
    local width = options.available_width
    for _, group in pairs(groups) do
        if #group > 1 then
            -- Stable across refreshes and manual reordering, even if a common
            -- prefix and suffix survived while the distinguishing middle didn't.
            table.sort(group, function(a, b)
                return a.key < b.key
            end)
            for index, row in ipairs(group) do
                local part = row.display_parts[row.session_name_part]
                local suffix = " #" .. index
                local budget = display.display_width(part.text) - display.display_width(suffix)
                if budget >= 1 then
                    part.text = display.truncate_middle(part.text, budget, options.ellipsis)
                        .. suffix
                end
            end
        end
        for _, row in ipairs(group) do
            local parts = row.display_parts
            if options.details_by_id and options.details_by_id[row.session_id] then
                local remaining = width and width - display.display_width(parts_text(parts)) - 2
                if not remaining or remaining >= 2 then
                    local cwd = session_path_part(row.session, options)
                    cwd.text = display.truncate_middle(cwd.text, remaining, options.ellipsis)
                    parts[#parts + 1] = { text = "  " }
                    parts[#parts + 1] = cwd
                end
            end
            row.display = parts_text(parts)
        end
    end
end

local function active_agent_row(session, agent, index, count, parent, view, options, mark)
    local branch = index == count and options.symbols.tree.last_branch
        or options.symbols.tree.branch
    local focused = type(view.focused_by_id) == "table"
        and view.focused_by_id[session.id] == agent.id
    local focus_marker = focused and options.symbols.focus or " "
    local indent = options.available_width and options.available_width < 40 and "" or "  "
    local prefix = {
        text = indent .. branch .. " " .. focus_marker .. " " .. options.symbols.agent .. " ",
        highlight = focused and (options.highlights.focused or options.highlights.agent)
            or options.highlights.agent,
    }
    local name = { text = text(agent.name), highlight = options.highlights.agent }
    local fields = safe_fields(session, {
        mark = mark,
        current = view.current_id == session.id,
        active = true,
        previous = view.previous_id == session.id,
        agents = { agent },
    })
    local row = row_base("agent", agent, {
        key = M.agent_key(session.id, agent.id or index),
        parent_key = parent.key,
        depth = 1,
        actions = { focus = true, inspect = agent.id ~= nil },
    })
    row.session_id = session.id
    row.current = view.current_id == session.id
    row.agent_id = agent.id
    row.agent_live_identity = agent.live_identity
    row.agent_terminal_target = agent.terminal_target
    row.agent = agent
    row.value.session_id = session.id
    row.value.agent_id = agent.id
    row.focused = focused
    row.search_fields = fields
    row.ordinal = search.ordinal(fields)
    return row, { prefix = prefix, name = name, agent = agent }
end

local function terminal_directory_part(directory, options, label)
    local text = vim.fn.strtrans(label or path.display(directory))
    return {
        text = "  " .. display.truncate_middle(text, 28, options.symbols.ellipsis),
        highlight = "Comment",
        omit_priority = 1,
    }
end

local function active_tab_row(tab, agent, parent, options, last)
    local branch = last and options.symbols.tree.last_branch or options.symbols.tree.branch
    local preferred_name = tab.name or (agent and agent.name)
    local name = preferred_name or tab.filename
    local highlight = tab.selected and options.highlights.focused or options.highlights.name
    local prefix = {
        text = branch .. " " .. (tab.selected and options.symbols.focus or " ") .. " ",
        highlight = highlight,
    }
    local icon = agent and not tab.name and options.symbols.agent .. " " or ""
    local name_part = { text = ("%d: %s%s"):format(tab.number, icon, name), highlight = highlight }
    local directory = tab.terminal_directory
    local directory_part
    if directory and (preferred_name or directory ~= tab.filename_directory) then
        local directory_label = vim.fn.strtrans(path.display(directory))
        if directory_label ~= name then
            directory_part = terminal_directory_part(directory, options)
        end
    end
    local row = row_base("tab", tab, {
        key = M.key(
            "tab",
            parent.session_id .. "\0" .. (tab.handle or tab.view_tab_id or tab.number)
        ),
        parent_key = parent.key,
        depth = 1,
        actions = { focus = true, inspect = agent and agent.id ~= nil },
    })
    row.session_id = parent.session_id
    row.agent_id = agent and agent.id
    row.agent = agent
    row.agent_live_identity = agent and agent.live_identity
    row.agent_terminal_target = agent and agent.terminal_target
    row.agent_name = agent and agent.name
    row.agent_status = agent and status(agent.status)
    return row,
        {
            prefix = prefix,
            name = name_part,
            agent = agent,
            directory = directory_part,
            filename_directory = not preferred_name and tab.filename_directory or nil,
            filename_directory_label = tab.filename_directory_label,
            name_prefix_width = display.display_width(("%d: "):format(tab.number)),
        }
end

-- Join on the live pane/process or buffer/job, never on a display name.
function M.workload_key(record, buf, job)
    if not record then
        return type(buf) == "number" and type(job) == "number" and ("%d:%d"):format(buf, job) or nil
    end
    local parts = { "pane:" }
    for _, field in ipairs({ "owner", "id", "session", "window", "pane", "server", "pid" }) do
        parts[#parts + 1] = part(record[field])
    end
    return table.concat(parts)
end

local function terminal_row(entry, parent, options, depth, last)
    local proof = entry.proof or {}
    local identity = proof.identity or {}
    local record = entry.terminal
    local key = M.key(
        "terminal",
        table.concat({
            part(parent.session_id),
            part(identity.dev),
            part(identity.ino),
            part(entry.kind),
            M.workload_key(entry.kind == "persistent" and record or nil, entry.buf, entry.job)
                or "",
            part(record.name),
            part(record.legacy),
            part(record.running),
            part(record.finished),
            part(record.status),
            part(record.signal),
        })
    )
    local row = row_base("terminal", {}, { key = key, parent_key = parent.key, depth = depth })
    row.session_id, row.terminal_entry = parent.session_id, entry
    local branch = last and options.symbols.tree.last_branch or options.symbols.tree.branch
    local name = {
        text = options.symbols.terminal[workload_status.icon_kind(entry)]
            .. " "
            .. workload_status.process_name(entry),
        highlight = options.highlights.name,
        shrink_priority = 1,
        min_width = 1,
        ellipsis = options.ellipsis,
    }
    local prefix = { text = (depth > 1 and "  " or "") .. branch .. " ", omit_priority = 2 }
    local parts = { prefix, name }
    local width = options.available_width
    if record.running then
        local directory = record.cwd
        if entry.kind == "builtin" and entry.buf then
            directory = require("sess.terminal.inventory").builtin_directory(entry)
        end
        if directory then
            parts[#parts + 1] = terminal_directory_part(directory, options)
        end
    end
    row.display_parts = display.fit_parts(parts, width)
    row.display = parts_text(row.display_parts)
    return row
end

local function completed_rows(rows, parent, snapshot, options)
    local label = "Completed"
    if snapshot.partial then
        label = label .. ": discovery incomplete"
    elseif #snapshot.completed == 0 then
        label = label .. " (none)"
    end
    local header = row_base("terminal_section", {}, {
        key = M.key("completed", parent.session_id),
        parent_key = parent.key,
        depth = 1,
    })
    header.session_id = parent.session_id
    local width = options.available_width
    header.display = display.truncate_end("  " .. label, width, options.ellipsis)
    header.display_parts = { { text = header.display, highlight = options.highlights.metadata } }
    if snapshot.partial and width and display.display_width(label) + 2 > width then
        header.display = display.truncate_end("  Completed", width, options.ellipsis)
        header.display_parts[1].text = header.display
        header.detail = display.truncate_end("Discovery incomplete", width, options.ellipsis)
        header.detail_parts = { { text = header.detail, highlight = "DiagnosticWarn" } }
    end
    rows[#rows + 1] = header
    for index, entry in ipairs(snapshot.completed) do
        -- Falling back to the session rather than a different workload is intentional.
        rows[#rows + 1] = terminal_row(entry, parent, options, 2, index == #snapshot.completed)
    end
end

local function layout_children(rows, children, options)
    local identity_width, identity_min, status_width, marker_width = 0, 0, 0, 0
    local name_min = options.path_on_second_line and 6 or 2
    local compact =
        { symbols = options.symbols, highlights = options.highlights, style = "compact" }
    for _, child in ipairs(children) do
        if child.agent then
            local prefix_width = display.display_width(child.prefix.text)
            local name_width = display.display_width(child.name.text)
            local status = agent_status.parts(child.agent, options)[1]
            local marker = agent_status.parts(child.agent, compact)[1]
            identity_width = math.max(identity_width, prefix_width + name_width)
            identity_min = math.max(
                identity_min,
                prefix_width + math.min(name_width, (child.name_prefix_width or 0) + name_min)
            )
            status_width =
                math.max(status_width, status and display.display_width(status.text) or 0)
            marker_width =
                math.max(marker_width, marker and display.display_width(marker.text) or 0)
        end
    end
    local width, gap = options.available_width, 2
    if width then
        local full_identity = identity_width
        gap = math.min(gap, math.max(0, width - marker_width - math.min(1, identity_min)))
        identity_width = math.min(
            identity_width,
            math.max(identity_min, width - status_width - gap),
            math.max(0, width - marker_width - gap)
        )
        local status_budget = width - identity_width - gap
        if options.path_on_second_line and status_budget < status_width then
            -- If the long status label already yielded to its compact marker,
            -- use the freed columns for identity rather than leaving them empty.
            local fitted_status_width = 0
            for _, child in ipairs(children) do
                if child.agent then
                    local status = agent_status.parts(child.agent, options, status_budget)
                    fitted_status_width =
                        math.max(fitted_status_width, display.display_width(parts_text(status)))
                end
            end
            identity_width = math.max(
                identity_width,
                math.min(full_identity, width - math.max(fitted_status_width, marker_width) - gap)
            )
        end
    end
    for index, child in ipairs(children) do
        local row = rows[#rows - #children + index]
        local parts = { child.prefix, child.name }
        if child.agent then
            local status =
                agent_status.parts(child.agent, options, width and width - identity_width - gap)
            if #status > 0 then
                local name_width = display.display_width(child.name.text)
                local budget = identity_width - display.display_width(child.prefix.text)
                if budget < math.min(name_width, (child.name_prefix_width or 0) + 2) then
                    -- At extreme widths, keep some identity rather than only tree decoration.
                    parts, budget = { child.name }, identity_width
                end
                local first = vim.fn.strcharpart(child.name.text, 0, 1)
                child.name.text = budget == 1 and display.display_width(first) == 1 and first
                    or display.truncate_end(child.name.text, budget, options.symbols.ellipsis)
                parts[#parts + 1] = {
                    text = string.rep(
                        " ",
                        identity_width - display.display_width(parts_text(parts)) + gap
                    ),
                }
                for part_index, piece in ipairs(status) do
                    if part_index > 1 then
                        piece.omit_priority = 3 -- elapsed time yields before other optional info
                        if child.agent.state_since ~= nil then
                            row.attention_age_index = #parts + 1
                        end
                    end
                    parts[#parts + 1] = piece
                end
            end
            if child.agent.info and text(child.agent.info) ~= "" then
                parts[#parts + 1] = {
                    text = "  " .. text(child.agent.info),
                    highlight = options.highlights.agent,
                    omit_priority = 2,
                }
            end
        end
        local entry = row.terminal_entry
        if entry and not child.agent and child.filename_directory then
            local icon = options.symbols.terminal[workload_status.icon_kind(entry)]
            child.name.text = ("%d: %s %s"):format(
                row.value.number,
                icon,
                workload_status.process_name(entry)
            )
            child.directory = child.directory
                or terminal_directory_part(
                    child.filename_directory,
                    options,
                    child.filename_directory_label
                )
        end
        if child.directory then
            parts[#parts + 1] = child.directory
        end
        child.name.shrink_priority = 1
        child.name.min_width = 1
        child.name.ellipsis = options.symbols.ellipsis
        row.display_parts = display.fit_parts(parts, width)
        row.display = parts_text(row.display_parts)
        local age = row.attention_age_index
        if age and row.display_parts[age].text == "" then
            row.attention_age_index = nil
        end
    end
end

--- Reformat only age parts of an already-laid-out view, optionally within a row range.
--- Once a label stops fitting it cannot become shorter on a monotonic clock.
function M.retime_active(rows, now, width, first, last)
    local updated, has_labels
    for index = first or 1, last or #rows do
        local row = rows[index]
        local age = row.attention_age_index
        if age then
            local old = row.display_parts[age].text
            local label = agent_status.age_label(row.agent, now) or ""
            if label ~= old then
                local added_width = display.display_width(label) - display.display_width(old)
                if width and display.display_width(row.display) + added_width > width then
                    label = ""
                end
                updated = updated or vim.list_slice(rows)
                local next_row = vim.tbl_extend("force", {}, row)
                next_row.display_parts = vim.list_slice(row.display_parts)
                next_row.display_parts[age] =
                    vim.tbl_extend("force", row.display_parts[age], { text = label })
                next_row.display = parts_text(next_row.display_parts)
                next_row.attention_age_index = label ~= "" and age or nil
                updated[index] = next_row
            end
            has_labels = has_labels or label ~= ""
        end
    end
    return updated, has_labels == true
end

--- Build active session headers and conditional tab and agent children.
---@param view table
---@param options table?
---@return table[], table
function M.build_active(view, options)
    view = type(view) == "table" and view or {}
    options = display_options(options)
    if options.mode == "compact" then
        options.style = "compact"
    end
    local sessions = type(view.sessions) == "table" and view.sessions or {}
    local agents_by_id = type(view.agents_by_id) == "table" and view.agents_by_id or {}
    local marks = type(view.marks_by_id) == "table" and view.marks_by_id or {}
    local expanded = options.expanded or view.expanded or {}
    if options.sort and options.sort ~= "default" then
        sessions = search.sort_sessions(sessions, options.sort, function(session)
            return {
                mark = marks[session.id],
                current = view.current_id == session.id,
                active = true,
                previous = view.previous_id == session.id,
                agents = type(agents_by_id[session.id]) == "table" and agents_by_id[session.id]
                    or {},
            }
        end)
    end

    local widths = { mark = 2, session_name = 0 }
    for _, mark in pairs(marks) do
        widths.mark = math.max(widths.mark, display.display_width(text(mark)))
    end
    for _, session in ipairs(sessions) do
        local metadata = type(session.metadata) == "table" and session.metadata or {}
        widths.session_name =
            math.max(widths.session_name, display.display_width(text(metadata.name)))
    end

    local rows, headers = {}, {}
    for _, session in ipairs(sessions) do
        local session_key = M.session_key(session.id)
        local is_expanded = expanded[session_key] == true or expanded[session.id] == true
        local header, agents, mark = active_session_row(session, view, {
            expanded = is_expanded,
            available_width = options.available_width,
            symbols = options.symbols,
            highlights = options.highlights,
            show_metadata = options.show_metadata,
            path_style = options.path_style,
            path_on_second_line = options.path_on_second_line,
            details_by_id = options.details_by_id,
            show_pinned = options.show_pinned,
            show_previous = options.show_previous,
            show_agent_summary = options.show_agent_summary,
        }, widths)
        rows[#rows + 1] = header
        if header.session_name_part then
            headers[#headers + 1] = header
        end
        if is_expanded then
            local tabs = options.tabs_by_id and options.tabs_by_id[session.id] or {}
            local tab_by_buffer, tab_by_window = {}, {}
            for index, tab in ipairs(tabs) do
                if tab.bufnr and not tab_by_buffer[tab.bufnr] then
                    tab_by_buffer[tab.bufnr] = index
                end
                if tab.winid then
                    tab_by_window[tab.winid] = index
                end
            end
            local tab_agents, buffer_agents, standalone_agents = {}, {}, {}
            local seen_agents = {}
            for _, agent in ipairs(agents) do
                if type(agent) == "table" and not seen_agents[agent.id] then
                    if agent.id then
                        seen_agents[agent.id] = true
                    end
                    local target = agent.target
                    local index
                    if agent.verified ~= false and type(target) == "table" then
                        if target.winid then
                            local exact = tab_by_window[target.winid]
                            if exact and tabs[exact].bufnr == target.bufnr then
                                index = exact
                            end
                        else
                            index = tab_by_buffer[target.bufnr]
                        end
                    end
                    if index and not tab_agents[index] then
                        tab_agents[index] = agent
                        if
                            target.bufnr
                            and not target.winid
                            and not buffer_agents[target.bufnr]
                        then
                            buffer_agents[target.bufnr] = agent
                        end
                    else
                        standalone_agents[#standalone_agents + 1] = agent
                    end
                end
            end
            local children = {}
            for index, tab in ipairs(tabs) do
                local row, child = active_tab_row(
                    tab,
                    tab_agents[index] or buffer_agents[tab.bufnr],
                    header,
                    options,
                    index == #tabs and #standalone_agents == 0
                )
                rows[#rows + 1], children[#children + 1] = row, child
            end
            for index, agent in ipairs(standalone_agents) do
                local row, child = active_agent_row(
                    session,
                    agent,
                    index,
                    #standalone_agents,
                    header,
                    view,
                    options,
                    mark
                )
                rows[#rows + 1], children[#children + 1] = row, child
            end
            local workloads = view.workloads_by_id and view.workloads_by_id[session.id]
            local live, represented = {}, {}
            for _, entry in ipairs(workloads and workloads.live or {}) do
                local key = M.workload_key(
                    entry.kind == "persistent" and entry.terminal or nil,
                    entry.buf,
                    entry.job
                )
                if key then
                    live[key] = entry
                end
            end
            for index in ipairs(children) do
                local row = rows[#rows - #children + index]
                local identity = row.agent_live_identity
                local key = row.workload_key
                    or (
                        identity
                        and M.workload_key(identity.persistent, identity.bufnr, identity.job_id)
                    )
                if key and live[key] then
                    row.terminal_entry = live[key]
                    represented[live[key]] = true
                end
            end
            layout_children(rows, children, options)
            local standalone = {}
            for _, entry in ipairs(workloads and workloads.live or {}) do
                if not represented[entry] then
                    standalone[#standalone + 1] = entry
                end
            end
            for index, entry in ipairs(standalone) do
                rows[#rows + 1] = terminal_row(entry, header, options, 1, index == #standalone)
            end
            if workloads and workloads.completed then
                completed_rows(rows, header, workloads, options)
            end
        end
    end
    finish_sidebar_headers(headers, options)
    return rows,
        {
            count = #rows,
            session_count = #sessions,
            generation = view.generation or view.snapshot_generation,
            diagnostics = copy(view.diagnostics or {}),
        }
end

local function regular_session_row(session, view, options, widths)
    local metadata = type(session.metadata) == "table" and session.metadata or {}
    local session_agents = view.agents_by_id and view.agents_by_id[session.id]
    if type(session_agents) ~= "table" then
        session_agents = {}
    end
    local fields = safe_fields(session, {
        mark = view.marks_by_id and view.marks_by_id[session.id],
        current = view.current_id == session.id,
        active = view.active_by_id and view.active_by_id[session.id] == true,
        previous = view.previous_id == session.id,
        agents = session_agents,
    })
    local parts = session_parts(session, {
        active = view.active_by_id and view.active_by_id[session.id] == true,
        current_id = view.current_id,
        previous_id = view.previous_id,
        mark = view.marks_by_id and view.marks_by_id[session.id],
        mark_width = widths.mark,
        name_width = widths.name,
        session_metadata = session.id
                and options.mode ~= "compact"
                and options.show_metadata ~= false
                and M.format_session_metadata(metadata, options.now, options.symbols.separator)
            or nil,
        available_width = options.available_width,
        path_style = options.path_style,
        show_metadata = options.show_metadata,
        symbols = options.symbols,
        highlights = options.highlights,
    })
    local row = row_base("session", session, {
        key = M.session_key(session.id),
        expandable = false,
        actions = { load = true, unload = true, delete = true, rename = true },
    })
    row.session_id = session.id
    row.session = session
    row.display_parts = parts
    row.display = parts_text(parts)
    row.search_fields = fields
    row.ordinal = search.ordinal(fields)
    return row
end

--- Build flat rows for regular, restore, or directory views.
function M.build(view, options, expansion)
    view = type(view) == "table" and view or {}
    options = display_options(options)
    options.mode = options.mode or view.mode or "regular"
    options.expanded = expansion or options.expanded or view.expanded or {}
    if options.mode == "active" then
        return M.build_active(view, options)
    end

    if options.mode == "restore" then
        local rows = {}
        for _, entry in ipairs(view.deleted or view.entries or {}) do
            if type(entry) == "table" then
                local metadata = type(entry.metadata) == "table" and entry.metadata or {}
                local fields = safe_fields(entry)
                local deleted_at = tonumber(entry.deleted_at)
                local deleted = deleted_at and os.date("%Y-%m-%d %H:%M", deleted_at) or "unknown"
                local parts = display.fit_parts({
                    {
                        text = text(metadata.name or entry.name),
                        shrink_priority = 3,
                        min_width = 1,
                    },
                    { text = "  " },
                    {
                        text = display_path(metadata.cwd or entry.path, options.path_style),
                        truncate = "middle",
                        ellipsis = options.symbols.ellipsis,
                        shrink_priority = 1,
                        min_width = 1,
                        expendable = true,
                    },
                    { text = "  " .. deleted, omit_priority = 5 },
                }, options.available_width)
                local row = row_base(
                    "deleted_session",
                    entry,
                    { key = M.deleted_key(entry.id or entry.key), actions = { restore = true } }
                )
                row.deleted = entry
                row.display_parts, row.display = parts, parts_text(parts)
                row.search_fields = fields
                row.ordinal = table.concat({
                    search.ordinal(fields),
                    text(entry.id),
                    text(entry.key),
                    deleted,
                }, " ")
                rows[#rows + 1] = row
            end
        end
        return search.sort_results(rows, options.sort),
            {
                count = #rows,
                generation = view.generation or view.snapshot_generation,
                diagnostics = copy(view.diagnostics or {}),
            }
    end

    if options.mode == "directory" then
        local rows = {}
        for _, entry in ipairs(view.directories or view.entries or {}) do
            if type(entry) == "table" then
                local row = row_base("directory", entry, {
                    key = M.directory_key(entry.path or entry.cwd),
                    actions = { load = true, create = true },
                })
                row.path, row.prompt, row.directory = entry.path, entry.prompt, true
                row.display_parts = entry.display_parts
                    or {
                        {
                            text = entry.name and text(entry.name)
                                or display_path(entry.path, options.path_style),
                        },
                    }
                row.display = parts_text(row.display_parts)
                row.search_fields = entry.search_fields or safe_fields(entry)
                row.ordinal = search.ordinal(row.search_fields)
                rows[#rows + 1] = row
            end
        end
        return search.sort_results(rows, options.sort),
            {
                count = #rows,
                generation = view.generation or view.snapshot_generation,
                diagnostics = copy(view.diagnostics or {}),
            }
    end

    local sessions = view.sessions or view.entries or {}
    local rows, widths = {}, { mark = 2, name = 0 }
    for _, session in ipairs(sessions) do
        if type(session) == "table" then
            local metadata = type(session.metadata) == "table" and session.metadata or {}
            widths.name =
                math.max(widths.name, display.display_width(text(metadata.name or session.name)))
            local mark = view.marks_by_id and view.marks_by_id[session.id]
            widths.mark = math.max(widths.mark, display.display_width(text(mark)))
        end
    end
    for _, session in ipairs(sessions) do
        if
            type(session) == "table"
            and not (view.exclude_current and view.current_id == session.id)
        then
            rows[#rows + 1] = regular_session_row(session, view, options, widths)
        end
    end
    rows = search.sort_results(rows, options.sort)
    return rows,
        {
            count = #rows,
            generation = view.generation or view.snapshot_generation,
            diagnostics = copy(view.diagnostics or {}),
        }
end

M.build_rows = M.build
M.build_active_rows = M.build_active
M.display_width = display.display_width
M.fit_parts = display.fit_parts
M.truncate_middle = display.truncate_middle
M.truncate_end = display.truncate_end
M.format_session_parts = function(session, options)
    options = options or {}
    local merged = vim.tbl_deep_extend("force", options.display or {}, options)
    merged.display = nil
    merged = display_options(merged)
    local parts = session_parts(session, merged)
    return parts
end

M.format_session_display = function(session, options)
    return parts_text(M.format_session_parts(session, options))
end

return M
