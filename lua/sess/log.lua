local M = {}

local base_msg = "[sess.nvim] "
local recent = {}
local seen_by_scope = {}
local recent_limit = 100

-- Keep a bounded, most-recent-first list without repeating identical text.
function M.record(message)
    if type(message) ~= "string" or message == "" then
        return
    end
    for index, recorded in ipairs(recent) do
        if recorded == message then
            table.remove(recent, index)
            break
        end
    end
    table.insert(recent, 1, message)
    if #recent > recent_limit then
        table.remove(recent)
    end
end

function M.recent_diagnostics()
    return vim.list_slice(recent, 1)
end

---@type table<Sess.log_level, integer>
local LOG_LEVELS = {
    debug = 0,
    info = 1,
    warn = 2,
    error = 3,
}

---@param msg string
---@param level Sess.log_level
---@return nil
local function notify(msg, level)
    local configured = require("sess.api.opts").get().log_level
    if LOG_LEVELS[configured] > LOG_LEVELS[level] then
        return
    end

    if vim.v.exiting ~= vim.NIL then
        -- Default vim.notify defers rendering; scheduled work is lost on exit.
        local highlight = level == "error" and "ErrorMsg"
            or level == "warn" and "WarningMsg"
            or "Normal"
        vim.api.nvim_echo({ { base_msg .. msg, highlight } }, true, {})
    else
        vim.notify(base_msg .. msg, vim.log.levels[string.upper(level)])
    end
end

---@param msg string
function M.debug(msg)
    notify(msg, "debug")
end

---@param msg string
function M.info(msg)
    notify(msg, "info")
end

---@param msg string
function M.warn(msg)
    M.record(msg)
    notify(msg, "warn")
end

---@param msg string
function M.error(msg)
    notify(msg, "error")
end

-- A switch can rediscover the same persistent issue through multiple UIs.
-- Keep this narrow: repeated operation failures still need a notification.
local announced = {}
local function already_announced(message)
    local key = message:gsub("^sidebar: ", "")
    if
        not (
            key:match("^stale mark @")
            or key:match("^skipping trash entry ")
            or key:match("^could not restore .-terminal.-: the Sess session device changed$")
        )
    then
        return false
    end
    if vim.tbl_contains(announced, key) then
        return true
    end
    table.insert(announced, key)
    if #announced > recent_limit then
        table.remove(announced, 1)
    end
    return false
end

---@param diagnostics string[]?
---@param opts? { silent?: boolean, scope?: string }
function M.diagnostics(diagnostics, opts)
    opts = opts or {}
    local scope = opts.scope
    local previously_seen = scope and seen_by_scope[scope] or {}
    local seen, new_messages = {}, {}
    for _, message in ipairs(diagnostics or {}) do
        if type(message) == "string" and message ~= "" and not seen[message] then
            seen[message] = true
            M.record(message)
            if
                not opts.silent
                and not previously_seen[message]
                and (scope or not already_announced(message))
            then
                new_messages[#new_messages + 1] = message
            end
        end
    end
    -- Only pass a scope for a successful, complete observation of that source.
    if scope then
        seen_by_scope[scope] = seen
    end

    local count = #new_messages
    if count == 0 then
        return
    end
    if count == 1 then
        notify(new_messages[1], "warn")
    elseif scope then
        local summary = ("%d warnings. First: %s\nSee :Sess diagnostics for details."):format(
            count,
            new_messages[1]
        )
        notify(summary, "warn")
    else
        -- Keep all operation details visible, including at startup and exit.
        notify(("%d warnings:\n- %s"):format(count, table.concat(new_messages, "\n- ")), "warn")
    end
end

return M
