local catalog = require("sess.session")
local editor = require("sess.editor")
local state = require("sess.state")
local observer = require("sess.lifecycle.observer")
local target = require("sess.lifecycle.target")
local rollback = require("sess.lifecycle.editor_rollback")
local load = require("sess.lifecycle.load")
local storage = require("sess.storage")
local terminals = require("sess.terminal.operations")
local terminal_views = require("sess.terminal.views")

local M = {}

local function append_unique(destination, source)
    local seen = {}
    for _, value in ipairs(destination) do
        seen[value] = true
    end
    for _, value in ipairs(source or {}) do
        if not seen[value] then
            seen[value] = true
            destination[#destination + 1] = value
        end
    end
end

function M.restore(destination, options, context)
    local callbacks = context.hooks

    local entry, err, _, diagnostics = catalog.resolve_deleted(destination)
    if not entry then
        return false, err
    end

    local item = { id = entry.id, metadata = entry.metadata }
    local ready, pre_err = observer.before("restore", item, callbacks)
    if not ready then
        return false, pre_err
    end

    -- catalog.restore re-scans and revalidates the complete trash record while
    -- holding the creation lock, so do not resolve it a second time here.
    local restored, restore_err, restore_diagnostics = catalog.restore(entry.key)
    if not restored then
        return false, restore_err
    end
    append_unique(diagnostics, restore_diagnostics)

    return observer.finish("restore", restored, callbacks, diagnostics)
end

function M.delete(destination, options, context)
    local callbacks = context.hooks
    if options and options.confirm ~= nil and type(options.confirm) ~= "function" then
        return false, "delete confirm must be a function"
    end

    local item, err = target.resolve(destination)
    if not item then
        return false, err
    end
    local identity, identity_err = storage.session_identity(item.id)
    if not identity then
        return false, identity_err
    end

    local current = state.get_current_session()
    local is_current = current and current.id == item.id
    if is_current then
        local ready, pre_err = observer.before("delete", item, callbacks)
        if not ready then
            return false, pre_err
        end

        item, err = target.resolve(item)
        if not item then
            return false, err
        end
    end

    local plan, plan_err = terminals.prepare(item, identity, "delete", options and options.confirm)
    if not plan then
        return false, plan_err
    end
    local valid, validity_err = terminals.validate_session(item.id, identity)
    if not valid then
        return false, validity_err
    end
    local ready, ready_err = storage.check_delete(item.id)
    if not ready then
        return false, ready_err
    end

    local diagnostics, effects, committed = {}, {}, false
    local function remove_session()
        local deleted, delete_err, _, lock_diagnostic = storage.with_create_lock(function()
            local live, lookup_err = target.resolve(item)
            if not live then
                return false, lookup_err
            end
            local ready, ready_err = storage.check_delete(item.id)
            if not ready then
                return false, ready_err
            end
            local cleared, clear_err = terminals.apply(plan, effects)
            if not cleared then
                return false, clear_err
            end
            local ok, err = catalog.delete(item.id)
            committed = ok
            return ok, err
        end)
        if lock_diagnostic then
            diagnostics[#diagnostics + 1] = lock_diagnostic
        end
        return deleted, delete_err
    end

    local changed, change_err
    if is_current then
        changed, change_err = rollback.change(function()
            editor.empty(vim.fn.getcwd())
            local ok, delete_err = remove_session()
            if not ok then
                error(delete_err)
            end
        end)
    else
        changed, change_err = remove_session()
    end

    if not changed then
        if not committed then
            return false, terminals.effect_failure(change_err, effects)
        end
        diagnostics[#diagnostics + 1] = "session deleted with an editor cleanup error: "
            .. tostring(change_err)
    end

    if is_current then
        state.set_current_session(nil)
    else
        local previous = state.get_prev_session()
        if previous and previous.id == item.id then
            state.set_prev_session(nil)
        end
    end

    state.remove_active_session(item.id)
    state.set_view(item.id, nil)
    state.remove_agents(item.id)

    terminal_views.cleanup(item.id, diagnostics)
    if is_current then
        load.after_removal(item, context, diagnostics)
        observer.finish("unload", item, callbacks, diagnostics)
    end

    return observer.finish("delete", item, callbacks, diagnostics)
end

function M.rename(destination, name, context)
    if type(name) ~= "string" or vim.trim(name) == "" then
        return false, "session name cannot be empty"
    end

    local item, err = target.resolve(destination)
    if not item then
        return false, err
    end

    local renamed, rename_err = catalog.rename(item.id, name)
    if not renamed then
        return false, rename_err
    end

    state.replace(renamed)
    return observer.finish("rename", renamed, context.hooks)
end

function M.toggle_pin(destination, context)
    local item, err = target.resolve(destination)
    if not item then
        return false, err
    end

    local updated, pin_err = catalog.toggle_pinned(item.id)
    if not updated then
        return false, pin_err
    end

    state.replace(updated)
    return observer.finish("pin", updated, context.hooks)
end

function M.move_active(id, direction)
    if direction ~= -1 and direction ~= 1 then
        return false, "active session move must be one position up or down"
    end
    local ids, index = {}, nil
    for i, session in ipairs(state.get_active_sessions()) do
        ids[i] = session.id
        if session.id == id then
            index = i
        end
    end
    if not index then
        return false, "selected session is no longer active"
    end
    local neighbor = index + direction
    if not ids[neighbor] then
        return true, nil, false
    end
    ids[index], ids[neighbor] = ids[neighbor], ids[index]
    local ok, err = state.set_active_order(ids)
    return ok, err, ok
end

return M
