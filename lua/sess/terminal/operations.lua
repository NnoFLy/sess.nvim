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

local M = {
    remove_unavailable_reason = "tmux cannot verify the terminal workload identity",
}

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
        if vim.uv.os_uname().sysname == "Linux" and config.restore_on_reboot then
            capture, capture_err = recovery.prepare(live.id, cwd)
            if not capture then
                return nil, capture_err
            end
        end
        local pane, pane_err = tmux.create(live.id, cwd, shell, command, flags, capture)
        if not pane or not capture then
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
                .. "; reopen it with :Sess term: — "
                .. open_err,
            record,
            diagnostics
    end
    return true, nil, record, diagnostics
end, true)

M.recover = scope.wrap(function(confirm)
    local item, err = current()
    if not item then
        return false, err
    end
    if confirm ~= nil and type(confirm) ~= "function" then
        return false, "terminal confirmation must be a function"
    end

    local confirmation_err
    local ok, adopt_err, count, diagnostics = recovery.adopt(item.id, function(candidates)
        if not confirm or confirm(candidates) ~= true then
            return false
        end
        local live, resolve_err = current(item.id)
        confirmation_err = resolve_err
        return live ~= nil
    end)
    if ok and confirmation_err then
        return false, confirmation_err, nil, diagnostics
    end
    if not ok or count == 0 then
        return ok, adopt_err, count, diagnostics
    end

    diagnostics = diagnostics or {}
    local live, resolve_err = current(item.id)
    if not live then
        diagnostics[#diagnostics + 1] = "skipped terminal reboot restoration: " .. resolve_err
        return true, nil, count, diagnostics
    end
    local restored, reboot_err = pcall(recovery.resume_after_reboot, item.id, diagnostics)
    if not restored then
        diagnostics[#diagnostics + 1] = "agent recovery: " .. tostring(reboot_err)
    end
    if not state.is_current_session(item.id) then
        diagnostics[#diagnostics + 1] =
            "skipped persistent terminal view reconciliation: the current Sess session changed"
        return true, nil, count, diagnostics
    end
    local reconciled, reconcile_err = pcall(views.reconcile, item.id, diagnostics)
    if not reconciled then
        diagnostics[#diagnostics + 1] = "could not reconcile persistent terminal views: "
            .. tostring(reconcile_err)
    end
    return true, nil, count, diagnostics
end, true)

function M.list()
    local item, err = current()
    if not item then
        return nil, err
    end
    return tmux.discover(item.id, true)
end

function M.selection_error(reason)
    return (reason or "the terminal workload changed") .. "; refresh and reselect the terminal"
end

function M.validate_selection_owner(owner, identity)
    local item, lookup_err = catalog.get(owner)
    if not item then
        return false, M.selection_error(lookup_err or "terminal owner is missing: " .. owner)
    end
    local valid, err = M.validate_session(owner, identity, "terminal owner changed: ")
    return valid, not valid and M.selection_error(err) or nil
end

function M.resolve_selection(record, identity)
    local valid, err = M.validate_selection_owner(record.owner, identity)
    if not valid then
        return nil, err
    end
    local actual, resolve_err = tmux.resolve(record)
    if not actual or actual.running ~= record.running or actual.pid ~= record.pid then
        return nil, M.selection_error(resolve_err)
    end
    return actual
end

local act = scope.wrap(function(action, record, confirm, identity)
    if not identity or action == "open" then
        local item, err = current(record.owner)
        if not item then
            return false, identity and M.selection_error(err) or err
        end
    end
    local actual, resolve_err
    if identity then
        actual, resolve_err = M.resolve_selection(record, identity)
        if not actual then
            return false, resolve_err
        end
    end
    if action == "open" then
        local validate
        if identity then
            validate = function()
                if not state.is_current_session(record.owner) then
                    return nil, M.selection_error("the current Sess session changed")
                end
                return M.resolve_selection(record, identity)
            end
        end
        return views.open(
            actual or record,
            { focus = true, completed = "error", validate = validate }
        )
    end
    if action == "history" or action == "browse" then
        if identity then
            return views.snapshot_output(actual, function()
                return M.resolve_selection(record, identity)
            end)
        elseif action == "history" then
            return views.history(record)
        end
        return false, M.selection_error("terminal selection proof is missing")
    end
    if action ~= "stop" then
        return false, "unknown persistent terminal action"
    end

    if not actual then
        actual, resolve_err = tmux.resolve(record)
        if not actual then
            return false, resolve_err
        end
    end
    if not actual.running then
        return not identity, identity and "only running persistent terminals can be stopped" or nil
    end
    if confirm and type(confirm) ~= "function" then
        return false, "terminal confirmation must be a function"
    end
    local owner = actual.owner
    local approved = confirm and confirm(action, vim.deepcopy(actual))
    if not approved or (identity and approved ~= true) then
        return true
    end

    local ok, action_err, _, lock_diagnostic = storage.with_create_lock(function()
        local verified, verify_err
        if identity then
            verified, verify_err = M.resolve_selection(record, identity)
        else
            local live, current_err = current(owner)
            if not live then
                return false, current_err
            end
            verified, verify_err = tmux.resolve(actual)
        end
        if not verified then
            return false, verify_err
        end
        local recorded, record_err, invalidated = recovery.invalidate(owner, verified)
        if not recorded then
            return false, record_err
        end
        local error_prefix = invalidated and "reboot restore disabled for this terminal; " or ""
        if verified.running then
            local stopped, stop_err, did_stop = stop.run(verified)
            if not stopped then
                if identity and not M.resolve_selection(record, identity) then
                    stop_err = M.selection_error(stop_err)
                end
                return false, error_prefix .. stop_err
            end
            if identity and not did_stop then
                return false, error_prefix .. M.selection_error()
            end
        end
        return true
    end)
    local diagnostics = lock_diagnostic and { lock_diagnostic } or {}
    return ok, action_err, nil, diagnostics
end, true)

function M.act(action, ...)
    if action == "remove" then
        -- Pane IDs survive respawn. A replacement can have the same exit facts,
        -- and tmux does not expose an atomic workload generation for deletion.
        -- Session Delete has a separate, owner-wide confirmation and path.
        return false, M.remove_unavailable_reason
    end
    return act(action, ...)
end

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

function M.validate_session(id, identity, changed_message)
    local live, err = storage.session_identity(id)
    if not live then
        return false, err
    end
    if not vim.deep_equal(live, identity) then
        return false,
            (changed_message or "session changed during persistent terminal confirmation: ") .. id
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
            effects[#effects + 1] = "removed terminal recovery records for " .. plan.id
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
                    effects[#effects + 1] = "disabled reboot restore for terminal " .. record.id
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
