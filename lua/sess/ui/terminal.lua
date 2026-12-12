local inventory = require("sess.terminal.inventory")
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
    if record.agent then
        local agent = record.agent
        local reference = agent.reference
        local ref = reference.id
        if reference.path then
            ref = reference.path .. " (" .. ref .. ")"
        end
        local message = record.recovery_message
            or (record.recovery == "resume" and "Resume available")
            or status(record)
        return vim.fn.strtrans(table.concat({
            (record.agent_terminal or record.id):sub(1, 8),
            agent.provider,
            agent.cwd,
            ref,
            message,
        }, "  "))
    end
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
    if record.recovery then
        return vim.fn.confirm(
            "Remove the saved agent recovery record?\n" .. label(record),
            "&Remove\n&Cancel",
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

local function report(ok, err, _, diagnostics)
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
    end
end

local function choose(items, prompt, format, callback)
    if pcall(require, "telescope") then
        require("telescope._extensions.sess.terminals")(items, prompt, format, callback)
    else
        vim.ui.select(items, { prompt = prompt, format_item = format }, function(item)
            if item then
                callback(item)
            end
        end)
    end
end

local action_labels = {
    open = "Open",
    history = "Open history",
    stop = "Stop",
    remove = "Remove",
    resume = "Resume",
}

local function actions(record, choices)
    vim.ui.select(choices, {
        prompt = "Terminal " .. label(record),
        format_item = function(action)
            return action_labels[action]
        end,
    }, function(action)
        if action then
            report(terminals.act(action, record, confirm))
        end
    end)
end

local function recover()
    local records, err, diagnostics = terminals.list()
    log.diagnostics(diagnostics)
    if not records then
        log.error(err)
        return false
    end
    records = vim.tbl_filter(function(record)
        return record.recovery or (record.running and record.recovery_message)
    end, records)
    if #records == 0 then
        log.info("No agent recovery records in this session")
        return true
    end
    choose(records, "Agent recovery", label, function(record)
        local choices
        if record.running then
            choices = { "open" }
        elseif record.recovery == "resume" then
            choices = { "resume", "remove" }
        else
            choices = { "remove" }
        end
        actions(record, choices)
    end)
    return true
end

function M.list(ctx)
    local mode = ctx.args[1]
    if mode == "recover" then
        return recover()
    end
    if mode and mode ~= "all" then
        log.error("Usage: :Sess terms [all|recover]")
        return false
    end
    local all = mode == "all"
    local entries, err, diagnostics = inventory.list(all)
    log.diagnostics(diagnostics)
    if not entries then
        log.error(err)
        return false
    end
    if #entries == 0 then
        log.info(
            all and "No running terminals across sessions" or "No running terminals in this session"
        )
        return true
    end

    choose(entries, all and "All session terminals" or "Session terminals", function(entry)
        local kind = entry.kind == "persistent" and "Persistent" or "Built-in"
        local name = entry.terminal and label(entry.terminal) or entry.name
        local session = all and (entry.session.metadata.name .. "  ") or ""
        return vim.fn.strtrans(kind .. "  " .. session .. name)
    end, function(entry)
        if entry.kind == "persistent" and not all then
            actions(entry.terminal, { "open", "history", "stop", "remove" })
        else
            report(inventory.open(entry, all))
        end
    end)
    return true
end

return M
