local icons = require("telescope._extensions.sess.icons")
local path = require("sess.path")
local state = require("sess.state")
local agent_status = require("sess.ui.agent_status")
local attention_clock = require("sess.ui.attention_clock")
local selection = require("telescope._extensions.sess.selection")

local M = {}

local DEFAULT_MAX_AGENTS = 8

local function date(value)
    if type(value) ~= "number" or value <= 0 then
        return "unknown"
    end
    local ok, result = pcall(os.date, "%Y-%m-%d %H:%M", value)
    return ok and result or "unknown"
end

local function state_text(value, context)
    local parts = {}
    if value.id == nil then
        parts[#parts + 1] = "new"
    elseif context.current or value.current then
        parts[#parts + 1] = "current"
    elseif context.active or value.active then
        parts[#parts + 1] = "active"
    else
        parts[#parts + 1] = "inactive"
    end
    if type(value.metadata) == "table" and value.metadata.pinned then
        parts[#parts + 1] = "pinned"
    end
    return table.concat(parts, " " .. icons.separator .. " ")
end

local function add_field(lines, label, value)
    lines[#lines + 1] = string.format("%-10s %s", label .. ":", value or "unavailable")
end

local function add_warning(context, warning)
    if warning == nil or warning == "" then
        return
    end
    context.warnings = context.warnings or {}
    context.warnings[#context.warnings + 1] = tostring(warning)
end

local function add_editor_summary(lines, value, context)
    if context.show_editor_summary == false then
        return
    end

    lines[#lines + 1] = ""
    lines[#lines + 1] = "Editor"
    local summary = context.editor_summary
    if context.new then
        lines[#lines + 1] = "  unavailable (session not created)"
    elseif type(summary) == "table" and summary.available then
        lines[#lines + 1] = "  Buffers: " .. tostring(summary.buffers)
        lines[#lines + 1] = "  Windows: " .. tostring(summary.windows)
        lines[#lines + 1] = "  Tabs: " .. tostring(summary.tabs)
    elseif type(summary) == "table" and summary.warning then
        lines[#lines + 1] = "  unavailable"
        lines[#lines + 1] = "  Warning: " .. tostring(summary.warning)
    else
        lines[#lines + 1] = "  unavailable (session is not active)"
    end
end

local function add_agents(lines, value, context)
    if context.show_agents == false then
        return
    end

    lines[#lines + 1] = ""
    lines[#lines + 1] = "Agents"

    local snapshot = context.agent_context or {}
    if snapshot.stale then
        lines[#lines + 1] = "  stale (last available snapshot)"
    elseif snapshot.loaded == false then
        lines[#lines + 1] = "  loading"
        return
    end
    local agents = type(snapshot.agents) == "table" and snapshot.agents or context.agents
    if agents == nil then
        lines[#lines + 1] = "  unavailable"
        return
    end
    if #agents == 0 then
        lines[#lines + 1] = snapshot.stale and "  unavailable" or "  none"
        return
    end

    local counts = agent_status.counts(agents)
    lines[#lines + 1] = ("  %d needs input · %d finished (unseen) · %d working · %d unknown · %d idle"):format(
        counts.blocked,
        counts.unseen_done,
        counts.working,
        counts.unknown,
        counts.idle
    )
    local max_agents = context.max_agents
    if type(max_agents) ~= "number" or max_agents < 1 then
        max_agents = DEFAULT_MAX_AGENTS
    end
    max_agents = math.floor(max_agents)
    local shown = math.min(#agents, max_agents)
    for index = 1, shown do
        local agent = agents[index]
        if type(agent) == "table" then
            local name = type(agent.name) == "string" and agent.name or "unknown"
            lines[#lines + 1] = "  " .. vim.fn.strtrans(name) .. "  " .. agent_status.label(agent)
        else
            add_warning(context, "ignored malformed agent data")
        end
    end
    if #agents > shown then
        lines[#lines + 1] = string.format("  ... and %d more agents", #agents - shown)
    end
end

local function add_snapshot(lines, context)
    if context.show_snapshot_summary == false then
        return
    end

    lines[#lines + 1] = ""
    lines[#lines + 1] = "Stored state"
    if context.new then
        lines[#lines + 1] = "  Snapshot: none (no saved session yet)"
    elseif context.snapshot_status == "invalid" then
        lines[#lines + 1] = "  Snapshot: invalid"
        lines[#lines + 1] = "  Warning: "
            .. tostring(context.snapshot_error or "invalid session snapshot")
    elseif context.snapshot_available == true then
        lines[#lines + 1] = "  Snapshot: available"
        lines[#lines + 1] = "  Details: not inspected"
    elseif context.snapshot_error then
        lines[#lines + 1] = "  Snapshot: unavailable"
        lines[#lines + 1] = "  Warning: " .. tostring(context.snapshot_error)
    else
        lines[#lines + 1] = "  Snapshot: unavailable"
    end
end

local function action_hint(value)
    if type(value) ~= "table" then
        return "unavailable"
    end
    if value.directory then
        return "Enter loads or creates a session for this path"
    elseif value.id == nil then
        return "Enter creates this session"
    end
    return "Enter loads this session"
end

local function add_action_hint(lines, value, context)
    if context.show_action_hint == false then
        return
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Action"
    lines[#lines + 1] = "  " .. tostring(context.action_hint or action_hint(value))
end

---@param value table?
---@param context table?
---@return string[]
function M.format(value, context)
    context = context or {}
    if type(value) ~= "table" then
        return { "No session selected" }
    end

    local metadata = type(value.metadata) == "table" and value.metadata or {}
    local lines = {}
    add_field(lines, "Session", metadata.name or value.name or "unavailable")
    add_field(lines, "Path", path.display(metadata.cwd or value.path))

    if value.deleted_at or value.key then
        add_field(lines, "State", "deleted")
        add_field(lines, "Deleted", date(value.deleted_at))
        add_field(lines, "Restore key", value.key or "unavailable")
        if context.warning then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "Warning: " .. context.warning
        end
        return lines
    end

    local is_new = value.id == nil
    local format_context = vim.tbl_extend("force", context, { new = is_new })
    add_field(lines, "State", state_text(value, format_context))
    add_field(lines, "Mark", context.mark or value.mark or "none")
    add_field(lines, "Pin", metadata.pinned and "pinned" or "not pinned")
    add_field(lines, "Last use", date(metadata.last_used_at))

    add_editor_summary(lines, value, format_context)
    add_snapshot(lines, format_context)
    add_agents(lines, value, format_context)
    add_action_hint(lines, value, format_context)
    if format_context.warning then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "Warning: " .. format_context.warning
    end
    if type(format_context.warnings) == "table" then
        for _, warning in ipairs(format_context.warnings) do
            lines[#lines + 1] = "Warning: " .. tostring(warning)
        end
    end
    return lines
end

local function is_deleted(value)
    return type(value) == "table" and (value.deleted_at ~= nil or value.key ~= nil)
end

local function editor_summary(value, current, active)
    if not active or not value or not value.id then
        return nil
    end

    local called, view_or_error = pcall(function()
        -- Runtime views are defensive copies and do not source or restore a
        -- snapshot. Prefer them over capture() so a picker scratch buffer is
        -- never counted as part of the selected session.
        return require("sess.state").get_view(value.id)
    end)
    if not called then
        return { available = false, warning = tostring(view_or_error) }
    end
    if type(view_or_error) ~= "table" then
        return nil
    end

    local buffers, windows, tabs = 0, 0, 0
    local view_buffers = type(view_or_error.buffers) == "table" and view_or_error.buffers or {}
    for _ in pairs(view_buffers) do
        buffers = buffers + 1
    end
    local view_tabs = type(view_or_error.tabs) == "table" and view_or_error.tabs or {}
    for _, tab in ipairs(view_tabs) do
        if type(tab) == "table" then
            tabs = tabs + 1
            local tab_windows = type(tab.windows) == "table" and tab.windows or {}
            for _ in pairs(tab_windows) do
                windows = windows + 1
            end
            local floats = type(tab.floats) == "table" and tab.floats or {}
            windows = windows + #floats
        end
    end
    return { available = true, buffers = buffers, windows = windows, tabs = tabs }
end

local function add_snapshot_status(context, value)
    if not value or not value.id or is_deleted(value) then
        return
    end

    -- Active rows already come from a validated runtime snapshot. Avoid
    -- resolving the ID through the persistent catalog for every preview.
    if context.active then
        local called, status, snapshot_err = pcall(function()
            local storage = require("sess.storage")
            local valid, valid_err = storage.validate_id(value.id)
            if not valid then
                return "unavailable", valid_err
            end
            return storage.inspect_snapshot(value.id)
        end)
        if called then
            context.snapshot_status = status or "unavailable"
            context.snapshot_available = status == "available"
            context.snapshot_error = snapshot_err
        else
            context.snapshot_error = tostring(status)
            add_warning(context, status)
        end
        return
    end

    local called, listed, err, result, diagnostics = pcall(function()
        local api = require("sess.api")
        return api.session.preview(value.id)
    end)
    if not called then
        context.snapshot_error = tostring(listed)
        add_warning(context, listed)
    elseif listed and err == nil and type(result) == "table" then
        context.snapshot_status = result.snapshot_status
        context.snapshot_available = result.snapshot_available
        context.snapshot_error = result.snapshot_error
        if type(diagnostics) == "table" then
            for _, warning in ipairs(diagnostics) do
                add_warning(context, warning)
            end
        end
    elseif err then
        context.snapshot_error = tostring(err)
        add_warning(context, err)
    end
end

local function cancel_request(owner)
    local request = owner._sess_preview_request
    owner._sess_preview_request = nil
    owner._sess_attention_preview = nil
    if request and request.cancel then
        request.cancel()
    end
end

function M.invalidate(picker)
    if picker then
        cancel_request(picker)
        picker._sess_preview_cache = nil
    end
end

local function row_context(value)
    local result = {}
    local called, current, active = pcall(function()
        local api = require("sess.api")
        local current_item = api.state.current()
        local active_items = api.state.active()
        local is_active = false
        local active_sessions = type(active_items) == "table" and active_items or {}
        for _, session in ipairs(active_sessions) do
            if type(session) == "table" and session.id == value.id then
                is_active = true
                break
            end
        end
        return current_item and current_item.id == value.id, is_active
    end)
    if called then
        result.current = current
        result.active = active
    else
        add_warning(result, current)
    end

    result.editor_summary = editor_summary(value, result.current, result.active)
    add_snapshot_status(result, value)
    return result
end

local function add_marks(result, cache, id)
    if not cache.marks then
        local called, ok, err, entries, diagnostics = pcall(function()
            return require("sess.api").session.list_marks()
        end)
        if not called then
            add_warning(result, ok)
            return
        end
        if not ok or type(entries) ~= "table" then
            add_warning(result, err)
            return
        end
        local marks = {}
        for _, entry in ipairs(entries) do
            if type(entry) == "table" and type(entry.id) == "string" and not entry.stale then
                local previous = marks[entry.id]
                marks[entry.id] = (previous and previous .. " " or "") .. "@" .. entry.mark
            end
        end
        cache.marks = marks
        cache.mark_diagnostics = diagnostics
    end
    result.mark = cache.marks[id]
    if type(cache.mark_diagnostics) == "table" then
        for _, warning in ipairs(cache.mark_diagnostics) do
            add_warning(result, warning)
        end
    end
end

local function selected_context(picker, value, options)
    local context = vim.tbl_extend("force", options or {}, {})
    context.action_hint = context.action_hint or action_hint(value)
    if not value or not value.id then
        return context
    end

    local cache = picker and picker._sess_preview_cache or { rows = {} }
    if picker then
        picker._sess_preview_cache = cache
    end
    cache.rows[value.id] = cache.rows[value.id] or row_context(value)
    local result = vim.deepcopy(cache.rows[value.id])
    add_marks(result, cache, value.id)

    result.agent_context = value.agent_context

    return vim.tbl_extend("force", context, result)
end

local function agent_entry(value)
    return value and (value.agent_entry or (value.provider == "agent" and value.data))
end

function M.can_inspect(value)
    return type(agent_entry(value)) == "table"
end

local function agent_details_context(value)
    local entry = agent_entry(value)
    local identity = entry.identity or {}
    local terminal = identity.persistent and identity.persistent.id or identity.terminal_name
    local directory = value.reported_directory
    if not identity.persistent and identity.bufnr and vim.api.nvim_buf_is_valid(identity.bufnr) then
        terminal = terminal or vim.api.nvim_buf_get_name(identity.bufnr)
        directory = directory
            or require("sess.terminal.inventory").builtin_directory({
                kind = "builtin",
                buf = identity.bufnr,
                job = identity.job_id,
            })
    end
    return {
        session = entry.session.metadata.name,
        terminal = terminal,
        directory = directory,
        agent = entry.agent,
        attention_now = attention_clock.now(),
    }
end

function M.inspect(value)
    local entry = agent_entry(value)
    local api = require("sess.api")
    if entry then
        local called, ok, _, explanation
        if entry.identity then
            called, ok, _, explanation =
                pcall(api.agent.explain, entry.session.id, entry.agent.id, entry.identity)
        end
        if called and ok and type(explanation) == "table" then
            return agent_status.details(explanation, agent_details_context(value))
        end
    end
    return agent_status.details(nil)
end

local function write_preview(bufnr, lines)
    if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
        return
    end
    vim.bo[bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.bo[bufnr].modifiable = false
    vim.bo[bufnr].buftype = "nofile"
    vim.bo[bufnr].bufhidden = "wipe"
    vim.bo[bufnr].swapfile = false
end

function M.clear(picker)
    cancel_request(picker)
    local previewer = picker.previewer
    if previewer and previewer.state then
        write_preview(previewer.state.bufnr, {})
    end
end

---@param options table?
---@return table?
function M.new(options)
    options = options or {}
    local ok, result = pcall(function()
        local previewers = require("telescope.previewers")
        return previewers.new_buffer_previewer({
            title = "Sess Preview",
            define_preview = function(self, entry, status)
                local value = entry and entry.value
                local picker = status and status.picker
                local context = value and value.provider or "ss"
                if
                    not value
                    or picker and picker._sess_context and picker._sess_context ~= context
                then
                    return
                end
                local owner = picker or self
                cancel_request(owner)
                local request = {}
                owner._sess_preview_request = request
                local bufnr = self.state.bufnr
                local generation = picker and picker._sess_context_generation
                local active_generation
                local identity = selection.key(value)
                local function selection_changed()
                    if not picker or type(picker.get_selection) ~= "function" then
                        return false
                    end
                    local selected = picker:get_selection()
                    local current = selected and selected.value
                    return not current
                        or (current.provider or "ss") ~= context
                        or (identity and not vim.deep_equal(selection.key(current), identity))
                        or (not identity and current ~= value)
                end
                local function valid()
                    return owner._sess_preview_request == request
                        and not selection_changed()
                        and self.state
                        and self.state.bufnr == bufnr
                        and not (
                            picker
                            and (
                                picker._sess_picker_closed
                                or generation ~= picker._sess_context_generation
                            )
                        )
                end
                local function render(lines)
                    if valid() then
                        write_preview(bufnr, lines)
                    end
                end
                local generated, lines = pcall(function()
                    if context == "ws" and value.directory then
                        return {
                            "Workspace: " .. value.path,
                            "",
                            "Enter switches to this workspace",
                        }
                    end
                    if context == "agent" then
                        local details = agent_details_context(value)
                        local agent = value.data.agent
                        local minutes = agent_status.elapsed_minutes(agent, details.attention_now)
                        if picker and agent.state_since ~= nil then
                            picker._sess_attention_preview = function(now)
                                if
                                    not valid()
                                    or picker.previewer ~= self
                                    or not vim.api.nvim_buf_is_valid(bufnr)
                                then
                                    return false
                                end
                                local next_minutes = agent_status.elapsed_minutes(agent, now)
                                if next_minutes ~= minutes then
                                    minutes = next_minutes
                                    details.attention_now = now
                                    render(agent_status.details(agent, details))
                                end
                                return minutes ~= nil
                            end
                        end
                        if picker and picker._sess_update_attention_display then
                            vim.schedule(picker._sess_update_attention_display)
                        end
                        return agent_status.details(agent, details)
                    end
                    if context ~= "ss" then
                        local provider =
                            require("telescope._extensions.sess.providers").by_key[context]
                        -- Ordinary live selection keeps its cancellable output preview;
                        -- completed output is read only by the explicit history action.
                        local terminal = context == "term" and value.data.terminal
                        local completed = terminal and terminal.running == false
                        if provider.preview_async and not completed then
                            active_generation = state.get_active_generation()
                            local delivered = false
                            request.cancel = provider.preview_async(value.data, function(output)
                                delivered = true
                                request.cancel = nil
                                if active_generation ~= state.get_active_generation() then
                                    render({
                                        "Preview unavailable",
                                        "Active sessions changed; reselect this terminal.",
                                    })
                                else
                                    render(output)
                                end
                            end, value.reported_directory, value.agent_entry)
                            if not delivered then
                                render({ "Loading preview..." })
                            end
                            return
                        end
                        return provider.preview(
                            value.data,
                            value.reported_directory,
                            value.agent_entry
                        )
                    end
                    return M.format(value, selected_context(picker, value, options))
                end)
                if not generated then
                    render({ "Preview unavailable", tostring(lines) })
                elseif not active_generation then
                    render(lines)
                end
            end,
        })
    end)
    if not ok then
        return nil, result
    end
    return result
end

return M
