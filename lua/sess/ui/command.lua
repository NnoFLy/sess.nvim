local M = {}

local function attention_action(kind)
    return {
        max_args = 0,
        reports_failure = true,
        handler = function()
            return require("sess.ui.commands.attention").run(kind)
        end,
    }
end

local specs = {
    acknowledge = attention_action(),
    ["agent-info"] = { max_args = 0 },
    attention = {
        max_args = 0,
        reports_failure = true,
        handler = function()
            return require("sess.ui.commands.attention").open()
        end,
    },
    cleanup = { max_args = 0, reports_failure = true },
    create = {
        max_args = 1,
        completion = "path",
        reports_failure = true,
    },
    delete = {
        max_args = 1,
        completion = "session",
        reports_failure = true,
    },
    ["delete-all"] = { max_args = 0, reports_failure = true },
    diagnostics = { max_args = 0 },
    last = { max_args = 0, reports_failure = true },
    load = {
        max_args = 1,
        completion = "session-or-path",
        reports_failure = true,
    },
    mark = {
        max_args = 2,
        completion = "mark-target",
        reports_failure = true,
    },
    move = {
        max_args = 1,
        completion = "move-direction",
        handler = function(ctx)
            return require("sess.ui.sidebar").move_session(ctx.args[1])
        end,
    },
    next = {
        max_args = 0,
        handler = function()
            return require("sess.ui.sidebar").next_session()
        end,
    },
    ["next-blocked"] = attention_action("blocked"),
    ["next-done"] = attention_action("done"),
    pin = { max_args = 1, completion = "session", reports_failure = true },
    prev = {
        max_args = 0,
        handler = function()
            return require("sess.ui.sidebar").prev_session()
        end,
    },
    ["recover-terminals"] = { max_args = 0, reports_failure = true },
    rename = {
        max_args = 2,
        completion = "session",
        reports_failure = true,
    },
    restore = {
        max_args = 1,
        completion = "deleted-session",
        reports_failure = true,
    },
    save = { max_args = 0, reports_failure = true },
    sidebar = { max_args = 1, completion = "sidebar-action" },
    status = { max_args = 0 },
    term = {
        reports_failure = true,
        handler = function(ctx)
            return require("sess.ui.terminal").create(ctx)
        end,
    },
    unload = {
        max_args = 1,
        completion = "session",
        reports_failure = true,
    },
    unmark = {
        max_args = 1,
        completion = "mark",
        reports_failure = true,
    },
    workspace = {
        max_args = 1,
        completion = "path",
        reports_failure = true,
    },
    worktree = {
        max_args = 1,
        completion = "worktree",
        reports_failure = true,
    },
}

local function command_available(name)
    if name ~= "sidebar" then
        return true
    end
    local opts = require("sess.api.opts")
    return opts.is_setup() and opts.get().sidebar.enabled
end

local function keys(t)
    local result = {}

    for key in pairs(t) do
        if command_available(key) then
            result[#result + 1] = key
        end
    end

    table.sort(result)

    return result
end

local function filter_by_pattern(list, pattern)
    pattern = pattern or ""
    if pattern == "" then
        return list
    end

    if not pattern:find("[%*%?]") then
        return vim.tbl_filter(function(item)
            return vim.startswith(item, pattern)
        end, list)
    end

    if pattern:sub(1, 1) == "*" and pattern:sub(-1) ~= "*" then
        pattern = pattern .. "*"
    end

    local escaped = pattern:gsub("([%^%$%(%)%%%.%+%-%[%]])", "%%%1")
    escaped = escaped:gsub("%*", ".*"):gsub("%?", ".")

    local lua_pattern = "^" .. escaped .. "$"

    return vim.tbl_filter(function(item)
        return item:match(lua_pattern) ~= nil
    end, list)
end

local function session_names()
    if not require("sess.api.opts").is_setup() then
        return {}
    end

    local log = require("sess.log")
    local ok, err, sessions, diagnostics = require("sess.api.session").list()
    log.diagnostics(diagnostics, { silent = true })
    if not ok then
        log.record(err)
        return {}
    end

    local names = {}

    for _, item in ipairs(sessions or {}) do
        names[#names + 1] = item.metadata.name
    end

    table.sort(names)

    return names
end

local function mark_names()
    local log = require("sess.log")
    local ok, err, entries, diagnostics = require("sess.api.session").list_marks()
    log.diagnostics(diagnostics, { silent = true })
    if not ok then
        log.record(err)
        return {}
    end
    local result = {}
    for _, entry in ipairs(entries or {}) do
        result[#result + 1] = "@" .. entry.mark
    end
    return result
end

local function valid_mark_names()
    local result = {}
    for code = string.byte("a"), string.byte("z") do
        result[#result + 1] = "@" .. string.char(code)
    end
    for code = string.byte("0"), string.byte("9") do
        result[#result + 1] = "@" .. string.char(code)
    end
    return result
end

local function escaped_matches(list, pattern)
    local result = filter_by_pattern(list, pattern)
    return vim.tbl_map(vim.fn.fnameescape, result)
end

local function mark_target_matches(pattern)
    local result = filter_by_pattern(mark_names(), pattern)
    vim.list_extend(result, escaped_matches(session_names(), pattern))
    return result
end

local function count_completed_arguments(rest)
    local arguments = rest:gsub("\\.", "_")
    local _, completed = arguments:gsub("%S+", "")
    if completed > 0 and not arguments:match("%s$") then
        completed = completed - 1
    end
    return completed
end

local function deleted_session_names()
    if not require("sess.api.opts").is_setup() then
        return {}
    end
    local log = require("sess.log")
    local ok, err, entries, diagnostics = require("sess.api.session").list_deleted()
    log.diagnostics(diagnostics, { silent = true })
    if not ok then
        log.record(err)
        return {}
    end
    local candidates = {}
    for _, entry in ipairs(entries or {}) do
        candidates[#candidates + 1] = entry.metadata.name
        candidates[#candidates + 1] = entry.id
        candidates[#candidates + 1] = entry.key
    end
    table.sort(candidates)
    return candidates
end

local function path_dirs(arg_lead)
    local ok, matches = pcall(vim.fn.getcompletion, arg_lead or "", "dir")

    return ok and type(matches) == "table" and matches or {}
end

local function complete(arg_lead, cmdline, cursorpos)
    local tail = cmdline:sub(1, cursorpos):gsub("^%s*:?%s*Sess%s*", "")
    local function routes()
        local result = vim.list_extend(keys(specs), require("sess.ui.picker_query").prefixes())
        table.sort(result)
        return result
    end
    if tail == "" then
        return routes()
    end

    local command, rest = tail:match("^(%S+)%s*(.*)$")
    if not command then
        return filter_by_pattern(routes(), tail)
    end

    if not tail:match("%s") then
        return filter_by_pattern(routes(), command)
    end

    local spec = specs[command]
    if not spec or not command_available(command) then
        return {}
    end

    local completion_kind = type(spec.completion) == "table" and spec.completion.kind
        or spec.completion
    local completion_arg = type(spec.completion) == "table" and spec.completion.arg or 1
    if completion_kind == "worktree" then
        if count_completed_arguments(rest) > 0 then
            return {}
        end
        local worktree = require("sess.worktree")
        local repo = require("sess.worktree.git").discover(worktree.origin())
        local seen, targets = { remove = true }, { "remove" }
        local function add(value)
            if value and not seen[value] and not value:find("[%c]") then
                seen[value] = true
                targets[#targets + 1] = value
            end
        end
        if repo then
            for _, row in ipairs(worktree.rows(repo)) do
                add(row.branch)
                add(row.path)
                if row.kind == "remote" then
                    add(worktree.label(row))
                end
            end
        end
        table.sort(targets)
        return escaped_matches(targets, require("sess.ui.path").unescape(arg_lead))
    end
    if completion_kind == "sidebar-action" then
        if count_completed_arguments(rest) == 0 then
            return filter_by_pattern({ "close", "focus", "open", "toggle" }, arg_lead)
        end
        return {}
    end
    if completion_kind == "move-direction" then
        if count_completed_arguments(rest) == 0 then
            return filter_by_pattern({ "down", "up" }, arg_lead)
        end
        return {}
    end
    if completion_kind == "deleted-session" then
        if count_completed_arguments(rest) == 0 then
            return escaped_matches(deleted_session_names(), arg_lead:gsub("\\(.)", "%1"))
        end
        return {}
    end

    if completion_kind == "mark" or completion_kind == "mark-target" then
        local completed_args = count_completed_arguments(rest)
        if completion_kind == "mark-target" and completed_args == 1 then
            return escaped_matches(session_names(), arg_lead:gsub("\\(.)", "%1"))
        end
        if completed_args > 0 then
            return {}
        end
        return filter_by_pattern(
            completion_kind == "mark" and mark_names() or valid_mark_names(),
            arg_lead
        )
    end

    if completion_kind == "session-or-path" then
        local completed_args = count_completed_arguments(rest)
        if completed_args > 0 or completion_arg ~= 1 then
            return {}
        end

        local path = require("sess.ui.path")
        local lead = path.unescape(arg_lead)
        if path.is_path(lead) then
            return path.complete(lead)
        end

        return mark_target_matches(lead)
    end

    if completion_kind == "session" then
        -- Count finished arguments, not the partial argument being completed.
        -- Escaped spaces belong to a session name rather than a new argument.
        local arguments = rest:gsub("\\.", "_")
        local _, completed_args = arguments:gsub("%S+", "")
        if completed_args > 0 and not arguments:match("%s$") then
            completed_args = completed_args - 1
        end

        if completed_args + 1 == completion_arg then
            return escaped_matches(session_names(), arg_lead:gsub("\\(.)", "%1"))
        end

        return {}
    end

    if spec.completion == "path" then
        return path_dirs(arg_lead)
    end

    return {}
end

---@class Sess.CommandContext
---@field args string[]
---@field raw string
---@field bang boolean
---@field range_start integer
---@field range_end integer
---@field line1 integer
---@field line2 integer
---@field count integer
---@field smods? table
local function context(args)
    return {
        args = vim.list_slice(args.fargs, 2),
        raw = args.args and args.args:match("^%s*%S+%s*(.*)$") or "",
        bang = args.bang,
        range_start = args.line1,
        range_end = args.line2,
        line1 = args.line1,
        line2 = args.line2,
        count = args.line2 - args.line1 + 1,
        smods = args.smods,
    }
end

---@param args table
---@return boolean
function M.execute(args)
    local log = require("sess.log")
    if not require("sess.api.opts").is_setup() then
        log.error('sess.nvim is not configured; call require("sess").setup() first')
        return false
    end

    local command = args.fargs[1]
    local spec = specs[command]
    if not spec then
        return require("sess.ui.telescope")(args.args or "")
    end

    local command_args = vim.list_slice(args.fargs, 2)
    if spec.max_args and #command_args > spec.max_args then
        log.error(
            ("Too many arguments for %s: expected at most %d argument%s"):format(
                command,
                spec.max_args,
                spec.max_args == 1 and "" or "s"
            )
        )

        return false
    end

    if not command_available(command) then
        log.error(command .. " is disabled")
        return false
    end

    local handler = spec.handler or require("sess.ui.commands." .. command:gsub("-", "_"))
    local result, err = handler(context(args))
    if result == false then
        -- Most UI handlers already emit a domain-specific diagnostic. Only
        -- add the generic fallback for handlers that explicitly leave errors
        -- to the command dispatcher.
        if not spec.reports_failure then
            log.error(err or (command .. " failed"))
        end
        return false
    end
    return true
end

function M.setup()
    vim.api.nvim_create_user_command("Sess", function(args)
        M.execute(args)
    end, {
        nargs = "*",
        complete = complete,
    })
end

return M
