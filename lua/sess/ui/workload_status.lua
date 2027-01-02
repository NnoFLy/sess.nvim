local activity = require("sess.terminal.activity")
local display = require("sess.ui.display")

local M = {}

local highlights = {
    running = "Identifier",
    idle = "Comment",
    exited = "DiagnosticOk",
    failed = "DiagnosticError",
    signal = "DiagnosticError",
    completed = "Comment",
    unknown = "Comment",
}

local views = { attached = true, detached = true, scrollback = true, history = true }
local markers = {
    running = "working",
    idle = "idle",
    exited = "done",
    failed = "blocked",
    signal = "blocked",
    completed = "unknown",
    unknown = "unknown",
}

function M.marker(result, symbols)
    return symbols.status[markers[result.state]]
end

local function record(entry)
    if
        type(entry) == "table"
        and (entry.kind == "builtin" or entry.kind == "persistent")
        and type(entry.terminal) == "table"
    then
        return entry.terminal
    end
end

local function integer(value, minimum)
    return type(value) == "number"
        and value >= minimum
        and value < math.huge
        and value == math.floor(value)
end

local function result(entry)
    local terminal = record(entry)
    if not terminal then
        return "workload unavailable", "unknown"
    elseif terminal.running == true then
        if activity.is_idle(entry) then
            return "idle", "idle"
        end
        return "running", "running"
    elseif terminal.running ~= false then
        return "workload unavailable", "unknown"
    elseif integer(terminal.signal, 1) then
        return string.format("signal %.0f", terminal.signal), "signal"
    elseif integer(terminal.status, 0) then
        return string.format("exit %.0f", terminal.status),
            terminal.status == 0 and "exited" or "failed"
    end
    return "completed (result unavailable)", "completed"
end

--- Shared process-result text for rows, details and confirmations.
function M.label(entry)
    local text = result(entry)
    return text
end

--- Format only the workload column. Omit rather than truncate a result to an ambiguous label.
--- opts.highlights can override a role (false disables its highlight).
function M.parts(entry, opts, width)
    local text, state = result(entry)
    if width ~= nil and display.display_width(text) > width then
        return {}
    end
    local highlight = opts and opts.highlights and opts.highlights[state]
    if highlight == nil then
        highlight = highlights[state]
    end
    return { { text = text, highlight = highlight or nil, state = state } }
end

local function safe_text(value)
    if type(value) ~= "string" then
        return nil
    end
    value = value:gsub("\27%][^\7\27]*\7", ""):gsub("\27%][^\27]*\27\\", "")
    value = value:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("%c", " ")
    value = value:gsub("\194[\128-\159]", " "):gsub("\226\128[\168-\174]", " ")
    value = vim.trim(value:gsub("\226\129[\166-\169]", " "))
    -- Built-in buffer names can be term:// URIs containing command arguments.
    return value ~= "" and not value:find("term://", 1, true) and value or nil
end

function M.session_name(session)
    if type(session) ~= "table" then
        return nil
    end
    local metadata = type(session.metadata) == "table" and session.metadata or {}
    return safe_text(metadata.name) or safe_text(session.name)
end

function M.terminal_name(entry)
    local terminal = record(entry)
    if not terminal then
        return nil
    end
    if entry.kind == "persistent" then
        -- The inventory's terminal.name is a tmux identifier, not a display name.
        local id = safe_text(terminal.id)
        return id and vim.fn.strcharpart(id, 0, 8) or nil
    end
    return safe_text(entry.name) or "Built-in terminal"
end

function M.process_name(entry)
    local running = entry.terminal and entry.terminal.running == true
    return (running and safe_text(activity.process_name(entry)))
        or M.terminal_name(entry)
        or "Terminal"
end

function M.icon_kind(entry)
    if entry.kind == "builtin" then
        return "regular"
    end
    return entry.terminal.running == false and "history" or "live"
end

--- Allowlist display context; opts.name/session/directory are caller-supplied display strings.
--- View is independent evidence: opts.view overrides entry.view; absent/unknown is omitted.
function M.details(entry, opts)
    opts = opts or {}
    entry = type(entry) == "table" and entry or {}
    local terminal = record(entry) or {}
    local lines = {}
    local function add(label, value)
        value = safe_text(value)
        if value then
            lines[#lines + 1] = label .. ": " .. value
        end
    end
    add("Terminal", safe_text(opts.name) or M.terminal_name(entry))
    add("Session", safe_text(opts.session) or M.session_name(entry.session))
    local cwd = safe_text(opts.directory) or safe_text(terminal.cwd)
    local start_cwd = safe_text(terminal.start_cwd)
    add("Directory", cwd)
    if start_cwd ~= cwd then
        add("Start directory", start_cwd)
    end
    add("Workload", opts.unavailable and "workload unavailable" or M.label(entry))
    local view = opts.view
    if view == nil then
        view = entry.view
    end
    if not opts.unavailable and type(view) == "string" and views[view] then
        add("View", view)
    end
    return lines
end

return M
