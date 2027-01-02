local confirm_entries = require("sess.ui.confirm_entries")
local log = require("sess.log")
local workload = require("sess.ui.workload_status")

local M = {}

local function label(record)
    local entry = { kind = "persistent", terminal = record }
    return (workload.terminal_name(entry) or "Terminal") .. "  " .. workload.label(entry)
end

local function verified(entry)
    if
        type(entry) ~= "table"
        or type(entry.session) ~= "table"
        or type(entry.session.id) ~= "string"
        or type(entry.terminal) ~= "table"
        or type(entry.terminal.running) ~= "boolean"
        or type(entry.proof) ~= "table"
        or entry.proof.owner ~= entry.session.id
        or type(entry.proof.identity) ~= "table"
        or type(entry.proof.identity.dev) ~= "number"
        or type(entry.proof.identity.ino) ~= "number"
    then
        return false
    end
    local record, proof = entry.terminal, entry.proof
    if entry.kind == "persistent" then
        return record.owner == proof.owner
            and type(record.id) == "string"
            and vim.deep_equal(record, proof.terminal)
    end
    return entry.kind == "builtin"
        and record.running
        and type(entry.buf) == "number"
        and type(entry.job) == "number"
        and entry.buf == proof.buf
        and entry.job == proof.job
end

--- Describe lifetime from the inventory proof, never from a backend guess.
function M.details(entry, opts)
    opts = opts or {}
    local available = not opts.unavailable and verified(entry)
    local lines =
        workload.details(entry, vim.tbl_extend("force", opts, { unavailable = not available }))
    local lifetime
    if not available then
        lifetime = "unavailable"
    elseif entry.kind == "builtin" then
        lifetime = "local Neovim job; does not survive editor exit"
    elseif entry.terminal.running then
        lifetime = "persistent tmux workload; survives editor exit while tmux is running"
    else
        lifetime = "retained tmux history; no running workload"
    end
    lines[#lines + 1] = "Lifetime: " .. lifetime
    return lines
end

--- Describe actions from the inventory snapshot alone; do not probe during rendering.
--- The result is ordered and also keyed by action ID.
function M.actions(entry)
    local reason = not verified(entry)
            and "terminal selection proof is missing or invalid; refresh and reselect the terminal"
        or nil
    local persistent = type(entry) == "table" and entry.kind == "persistent"
    local running = not reason and entry.terminal.running
    local result = {}
    local function add(id, text, effect, unavailable)
        local why = reason or unavailable
        local item = {
            id = id,
            label = text,
            effect = effect,
            available = why == nil,
            reason = why,
            default = (id == "open" or id == "history") and why == nil,
        }
        result[#result + 1] = item
        result[id] = item
    end
    add(
        "open",
        persistent and "Focus/Attach" or "Focus",
        persistent and "reconnects without restarting" or "opens the local Neovim job",
        not running and "use Open retained history for completed persistent terminals" or nil
    )
    add("inspect", "Inspect", "shows status and lifetime, not output")
    add(
        "browse",
        "Browse output",
        "does not stop the workload",
        (not persistent or not running) and "only running persistent terminals can browse output"
            or nil
    )
    add(
        "stop",
        "Stop",
        "keeps retained history",
        (not persistent or not running) and "only running persistent terminals can be stopped"
            or nil
    )
    add(
        "history",
        "Open retained history",
        "read-only; does not restart the workload",
        (not persistent or running) and "only completed persistent terminals have retained history"
            or nil
    )
    local remove_reason
    if not persistent then
        remove_reason = "only persistent terminals can be removed"
    elseif entry.can_remove ~= true then
        remove_reason = entry.remove_unavailable_reason
            or "cannot verify terminal workload identity for Remove; history was kept"
    end
    add(
        "remove",
        "Remove",
        running and "ends workload and removes retained history"
            or "permanently removes retained history",
        remove_reason
    )
    return result
end

function M.action(entry, id)
    return M.actions(entry)[id]
end

local function confirm(action, record)
    if action == "stop" then
        return vim.fn.confirm(
            "Stop this persistent terminal workload?\nIts retained history is kept.\n"
                .. label(record),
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
    local running_entries, stopped_entries = {}, {}
    for _, record in ipairs(request.terminals) do
        local entries = record.running and running_entries or stopped_entries
        entries[#entries + 1] = label(record)
    end
    local running_count = #running_entries
    local entries = vim.list_extend(running_entries, stopped_entries)

    local name = workload.session_name(request.session) or "this session"
    local message = ("Stop persistent terminal workloads and unload %s?\nTheir retained history is kept."):format(
        name
    )
    local choice = "&Stop and unload"
    if request.operation == "delete" then
        message = ("Delete session %s?"):format(name)
            .. "\nThis removes its persistent terminals and history. Restoring the snapshot cannot recover removed terminal history."
        if running_count > 0 then
            message = message .. "\nThis also ends its running workloads."
            choice = "&Delete and stop"
        else
            choice = "&Delete"
        end
    end

    local title = ("Persistent terminals: %d (%d running)"):format(#entries, running_count)
    return confirm_entries(message, title, entries, choice .. "\n&Cancel", 2) == 1 and "stop"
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
    local ok, err, _, diagnostics = require("sess.terminal.operations").create(ctx.raw, placement)
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
    end
    return ok
end

function M.action_text(action)
    return action.effect and (action.label .. " — " .. action.effect) or action.label
end

--- Execute an explicit action. Inspection returns metadata lines without focusing or reading output.
function M.execute(entry, id)
    local action = type(id) == "string" and M.action(entry, id) or nil
    if not action then
        return false, "unknown terminal action"
    elseif not action.available then
        return false, action.reason
    end
    local terminal = require("sess.api").terminal
    if id == "inspect" then
        local ok, err, _, diagnostics = terminal.available(entry)
        if not ok then
            return false, err, nil, diagnostics
        end
        return true, nil, M.details(entry), diagnostics
    elseif id == "open" then
        local ok, err, result, diagnostics = terminal.open(entry)
        if not ok and entry.kind == "persistent" then
            err = tostring(err or "connection unavailable")
            if not err:find("refresh and reselect", 1, true) then
                err = err .. "; refresh and reselect the terminal to retry"
            end
            err = ("Could not reconnect terminal %s: %s"):format(
                vim.fn.strtrans(entry.terminal.id),
                err
            )
        end
        return ok, err, result, diagnostics
    elseif id == "browse" then
        return terminal.browse(entry)
    elseif id == "history" then
        return terminal.open_history(entry)
    elseif id == "stop" or id == "remove" then
        local declined = false
        local act = id == "stop" and terminal.stop or terminal.remove
        local ok, err, result, diagnostics = act(entry, function(...)
            local approved = confirm(...)
            declined = not approved
            return approved
        end)
        if ok and declined then
            return true, nil, false, diagnostics
        end
        return ok, err, result, diagnostics
    end
end

-- Compatibility for callers already passing legacy entries to remove.
function M.remove(entry)
    return require("sess.api").terminal.remove(entry, confirm)
end

return M
