local log = require("sess.log")
local terminals = require("sess.terminal.operations")

local M = {}

local function status(record)
    if record.running then
        return "running"
    elseif record.signal then
        return "signal " .. record.signal
    elseif record.status then
        return "exit " .. record.status
    end
    return "completed"
end

local function label(record)
    local detail = record.command and ("  " .. record.command) or ""
    return record.id:sub(1, 8) .. detail .. "  " .. status(record)
end

local function confirm(action, record)
    if action == "stop" then
        return vim.fn.confirm(
            "Stop this persistent terminal workload?\n" .. label(record),
            "&Stop\n&Cancel",
            2
        ) == 1
    end
    local message = "Remove this terminal and its retained history?"
    if record.running then
        message = message .. "\nThis also ends its running workload."
    end
    return vim.fn.confirm(message .. "\n" .. label(record), "&Remove\n&Cancel", 2) == 1
end

function M.confirm_session(request)
    local name = request.session.metadata.name
    local message, choice =
        ("Stop persistent terminal workloads and unload %s?"):format(name), "&Stop"
    if request.operation == "delete" then
        local running = vim.iter(request.terminals):any(function(record)
            return record.running
        end)
        message = ("Delete session %s?"):format(name)
            .. "\nThis removes its persistent terminals and history. Restoring the session cannot recover them."
        if running then
            message = message .. "\nThis also ends its running workloads."
        else
            choice = "&Delete"
        end
    end
    local lines = { message }
    for index, record in ipairs(request.terminals) do
        if index > 10 then
            lines[#lines + 1] = ("… and %d more"):format(#request.terminals - 10)
            break
        end
        lines[#lines + 1] = label(record)
    end
    return vim.fn.confirm(table.concat(lines, "\n"), choice .. "\n&Cancel", 2) == 1 and "stop"
        or "cancel"
end

function M.create(ctx)
    local mods = ctx.smods
    local tab = mods and mods.tab and mods.tab >= 0 and mods.tab or nil
    local placement
    if mods and (tab or mods.vertical or mods.horizontal) then
        placement = {
            tab = tab,
            vertical = mods.vertical,
            horizontal = mods.horizontal,
            split = mods.split ~= "" and mods.split or nil,
        }
    end
    local ok, err, _, diagnostics = terminals.create(ctx.raw, placement)
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
    end
    return ok
end

function M.list()
    local records, err, diagnostics = terminals.list()
    if not records then
        log.error(err)
        return false
    end
    log.diagnostics(diagnostics)
    if #records == 0 then
        log.info("No persistent terminals in this session")
        return true
    end
    vim.ui.select(records, {
        prompt = "Persistent terminals",
        format_item = label,
    }, function(record)
        if not record then
            return
        end
        local labels = { open = "Open", history = "Open history", stop = "Stop", remove = "Remove" }
        local choices = record.running and { "open", "history", "stop", "remove" }
            or { "history", "remove" }
        vim.ui.select(choices, {
            prompt = "Terminal " .. label(record),
            format_item = function(action)
                return labels[action]
            end,
        }, function(action)
            if not action then
                return
            end
            local ok, action_err, _, warnings = terminals.act(action, record, confirm)
            log.diagnostics(warnings)
            if not ok then
                log.error(action_err)
            end
        end)
    end)
    return true
end

return M
