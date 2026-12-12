local recovery = require("sess.terminal.agent_resume")
local catalog = require("sess.session")
local opts = require("sess.api.opts")
local scope = require("sess.lifecycle.operation_scope")
local state = require("sess.state")
local storage = require("sess.storage")
local target = require("sess.lifecycle.target")
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")
local stop = require("sess.terminal.stop")

local M = {}

local function current(expected)
    local item = state.get_current_session()
    if not item then
        return nil, "persistent terminals require a current Sess session"
    end
    if expected and item.id ~= expected then
        return nil, "the current Sess session changed"
    end
    return target.resolve(item)
end

M.create = scope.wrap(function(command, placement)
    local item, err = current()
    if not item then
        return false, err
    end
    local cwd, shell, flags = vim.fn.getcwd(), vim.o.shell, vim.o.shellcmdflag
    local record, create_err, partial, lock_diagnostic = storage.with_create_lock(function()
        local live, resolve_err = current(item.id)
        if not live then
            return nil, resolve_err
        end
        local config = opts.get().integrations.tmux
        local capture, capture_err
        if
            vim.uv.os_uname().sysname == "Linux"
            and (config.restore_on_reboot or config.agent_resume)
        then
            capture, capture_err = recovery.prepare(live.id, cwd)
            if not capture then
                return nil, capture_err
            end
        end
        local pane, pane_err = tmux.create(live.id, cwd, shell, command, flags, capture)
        if not pane or not capture or not capture.track then
            return pane, pane_err
        end
        local confirmed, confirm_err = recovery.confirm(pane)
        if not confirmed then
            local message = "terminal "
                .. pane.id
                .. " exists; could not confirm reboot recovery: "
                .. confirm_err
            return nil, message, pane
        end
        return pane, pane_err
    end)
    local diagnostics = lock_diagnostic and { lock_diagnostic } or {}
    if not record then
        return false, create_err, partial, diagnostics
    end
    local opened, open_err =
        views.open(record, { focus = true, placement = placement, completed = "dismiss" })
    if not opened then
        return false,
            "created persistent terminal "
                .. record.id
                .. "; reopen it with :Sess terms: "
                .. open_err,
            record,
            diagnostics
    end
    return true, nil, record, diagnostics
end, true)

-- Recovery needs the full discovery result, including exited panes, so it
-- never mistakes an existing pane for a lost workload.
function M.list()
    local item, err = current()
    if not item then
        return nil, err
    end
    local records, discover_err, diagnostics = tmux.discover(item.id, true)
    if records then
        recovery.list(item.id, records, diagnostics)
    end
    return records, discover_err, diagnostics
end

M.act = scope.wrap(function(action, record, confirm)
    local item, err = current(record.owner)
    if not item then
        return false, err
    end
    if action == "resume" then
        if record.recovery ~= "resume" then
            return false, "this terminal is not eligible for agent recovery"
        end
        local resumed, resume_err, _, lock_diagnostic = storage.with_create_lock(function()
            local live, current_err = current(item.id)
            if not live then
                return nil, current_err
            end
            return recovery.resume(record)
        end)
        if not resumed then
            return false, resume_err
        end
        local opened, open_err = views.open(resumed, { focus = true, completed = "history" })
        if not opened then
            open_err = "resume pane exists; open it with :Sess terms: " .. open_err
        end
        return opened, open_err, resumed, lock_diagnostic and { lock_diagnostic } or {}
    end
    if record.recovery then
        if action ~= "remove" then
            return false, "this terminal has no live pane"
        end
        if not confirm or not confirm(action, record) then
            return true
        end
        local ok, remove_err, _, lock_diagnostic = storage.with_create_lock(function()
            local live, current_err = current(item.id)
            if not live then
                return false, current_err
            end
            return recovery.invalidate(live.id, nil, record)
        end)
        return ok, remove_err, nil, lock_diagnostic and { lock_diagnostic } or {}
    end
    if action == "open" then
        return views.open(record, { focus = true, completed = "error" })
    end
    if action == "history" then
        return views.history(record)
    end
    if action ~= "stop" and action ~= "remove" then
        return false, "unknown persistent terminal action"
    end

    local actual, resolve_err = tmux.resolve(record)
    if not actual then
        return false, resolve_err
    end
    if action == "stop" and not actual.running then
        return true
    end
    if not confirm or not confirm(action, actual) then
        return true
    end

    local ok, action_err, _, lock_diagnostic = storage.with_create_lock(function()
        local live, current_err = current(item.id)
        if not live then
            return false, current_err
        end
        local verified, verify_err = tmux.resolve(actual)
        if not verified then
            return false, verify_err
        end
        if verified.running and not actual.running then
            return false, "the terminal workload changed; confirm the action again"
        end
        local recorded, record_err, invalidated = recovery.invalidate(item.id, verified)
        if not recorded then
            return false, record_err
        end
        local error_prefix = invalidated and "agent recovery disabled for this terminal; " or ""
        local did_stop
        if verified.running then
            local stopped, stop_err
            stopped, stop_err, did_stop = stop.run(verified)
            if not stopped then
                return false, error_prefix .. stop_err
            end
        end
        if action == "remove" then
            local removed, remove_err = tmux.remove(verified)
            if not removed then
                return false,
                    error_prefix .. (did_stop and "terminal stopped; " or "") .. remove_err
            end
        end
        return true
    end)
    local diagnostics = lock_diagnostic and { lock_diagnostic } or {}
    if ok and action == "remove" then
        views.cleanup(item.id, diagnostics, actual)
    end
    return ok, action_err, nil, diagnostics
end, true)

local function selected(id, action)
    local records, err, warnings = tmux.discover(id)
    if not records or #warnings > 0 then
        return nil,
            "cannot establish persistent terminal ownership: " .. (err or table.concat(
                warnings,
                "; "
            ))
    end
    if action == "unload" then
        records = vim.tbl_filter(function(record)
            return record.running
        end, records)
    end
    return records
end

function M.validate_session(id, identity)
    local live, err = storage.session_identity(id)
    if not live then
        return false, err
    end
    if not vim.deep_equal(live, identity) then
        return false, "session changed during persistent terminal confirmation: " .. id
    end
    return true
end

function M.prepare(item, identity, action, confirm)
    local valid, validity_err = M.validate_session(item.id, identity)
    if not valid then
        return nil, validity_err
    end
    local records, err = selected(item.id, action)
    if not records then
        return nil, err
    end
    if #records > 0 then
        if not confirm then
            return nil, "persistent terminal confirmation required to " .. action .. " session"
        end
        local decision = confirm({
            kind = "persistent_terminals",
            operation = action,
            session = vim.deepcopy(item),
            terminals = vim.deepcopy(records),
        })
        if decision ~= "stop" then
            return nil, action .. " cancelled"
        end
    end
    return { id = item.id, identity = identity, action = action, records = records }
end

function M.effect_failure(message, effects)
    if #effects == 0 then
        return message
    end
    return table.concat(effects, ", ") .. "; " .. message
end

-- Called while holding the same catalog lock as terminal creation. Prompts run
-- before this boundary. A new running terminal always requires new consent.
function M.apply(plan, effects)
    local valid, validity_err = M.validate_session(plan.id, plan.identity)
    if not valid then
        return false, validity_err
    end
    local actual, err = selected(plan.id, plan.action)
    if not actual then
        return false, err
    end
    for _, record in ipairs(actual) do
        local approved = vim.iter(plan.records):any(function(old)
            return tmux.same(record, old) and (not record.running or old.running)
        end)
        if not approved then
            return false, "persistent terminals changed; confirm the " .. plan.action .. " again"
        end
    end
    if plan.action == "delete" then
        local recorded, record_err, invalidated = recovery.invalidate(plan.id)
        if not recorded then
            return false, record_err
        end
        if invalidated then
            effects[#effects + 1] = "removed agent recovery records for " .. plan.id
        end
    end
    for _, record in ipairs(actual) do
        valid, validity_err = M.validate_session(plan.id, plan.identity)
        if not valid then
            return false, validity_err
        end
        local live, lookup_err = catalog.get(plan.id)
        if not live then
            return false, lookup_err or "session disappeared: " .. plan.id
        end
        if record.running then
            if plan.action ~= "delete" then
                local recorded, record_err, invalidated = recovery.invalidate(plan.id, record)
                if not recorded then
                    return false, record_err
                end
                if invalidated then
                    effects[#effects + 1] = "disabled agent recovery for terminal " .. record.id
                end
            end
            local ok, stop_err, did_stop = stop.run(record)
            if not ok then
                return false, "could not stop terminal " .. record.id .. ": " .. stop_err
            end
            if did_stop then
                effects[#effects + 1] = "stopped terminal " .. record.id
            end
        end
        if plan.action == "delete" then
            local removed, remove_err = tmux.remove(record)
            if not removed then
                return false, "could not remove terminal " .. record.id .. ": " .. remove_err
            end
            effects[#effects + 1] = "removed terminal " .. record.id
        end
    end
    return true
end

return M
