local catalog = require("sess.session")
local editor = require("sess.editor")
local storage = require("sess.storage")
local state = require("sess.state")
local observer = require("sess.lifecycle.observer")
local save = require("sess.lifecycle.save")
local target = require("sess.lifecycle.target")
local rollback = require("sess.lifecycle.editor_rollback")
local commit = require("sess.lifecycle.commit")
local terminals = require("sess.terminal.views")
local terminal_operations = require("sess.terminal.operations")
local agent_resume = require("sess.terminal.agent_resume")
local snapshot = require("sess.snapshot")

local M = {}

local function reconcile(item, diagnostics)
    local identity, identity_err = storage.session_identity(item.id)
    local ok, err = pcall(terminals.reconcile, item.id, diagnostics, function(record)
        if not identity then
            return nil, identity_err
        end
        if not state.is_current_session(item.id) then
            return nil, "the current Sess session changed"
        end
        return terminal_operations.resolve_selection(record, identity)
    end)
    if not ok then
        diagnostics[#diagnostics + 1] = "could not reconcile persistent terminal views: "
            .. tostring(err)
    end
    return diagnostics
end

function M.run(destination, options, context, tab_id)
    local callbacks = context.hooks

    local item, err, lookup_diagnostics
    if destination == nil then
        item, err, lookup_diagnostics = catalog.get_by_path(editor.editing_cwd())
    else
        local _reason
        item, err, _reason, lookup_diagnostics = target.resolve(destination)
    end

    if not item then
        return false, err or "no session for current working directory"
    end

    -- A live current session is already loaded. Do not require its persisted
    -- snapshot merely to make an idempotent load succeed.
    local current = state.get_current_session()
    if current and current.id == item.id then
        if tab_id then
            return false, "selected tab is no longer available"
        end
        if context.check_workspace then
            local safe, check_err = context.check_workspace()
            if not safe then
                return false, check_err, nil, lookup_diagnostics
            end
        end
        if context.workspace_anchor then
            state.switch_workspace(context.workspace_anchor)
            local resume = context.resume or {}
            commit.activate(current, resume.previous, resume.ranks)
        end
        if context.commit_workspace then
            context.commit_workspace(current)
        end
        return true, nil, current, reconcile(current, lookup_diagnostics or {})
    end

    local selected_view
    if tab_id then
        selected_view = state.get_view(item.id)
        local selected
        for _, tab in ipairs(selected_view and selected_view.tabs or {}) do
            if tab.id == tab_id then
                selected = tab
                break
            end
        end
        if not selected then
            return false, "selected tab is no longer available"
        end
        -- Pick the tab as part of restoring the layout. Reconnecting a terminal
        -- or running a post-load hook can change the order of the new tabs.
        selected_view.current = selected.id
        selected.current = editor.view_tab_editing_window(selected)
    end

    local reuse = {}
    local valid, validation_err = M.validate(item, reuse)
    if not valid then
        return false, validation_err
    end

    local ready, pre_err = observer.before("load", item, callbacks)
    if not ready then
        return false, pre_err
    end

    if callbacks.before_transition then
        item, err = catalog.resolve(item)
        if not item then
            return false, err
        end

        valid, validation_err = M.validate(item, reuse)
        if not valid then
            return false, validation_err
        end
    end

    local saved, save_err, outgoing_item, diagnostics =
        save.outgoing(callbacks, context.workspace_anchor ~= nil)
    if not saved then
        return false, save_err
    end
    vim.list_extend(diagnostics, lookup_diagnostics or {})

    -- Saving the outgoing session can trigger observers that modify storage.
    item, err = catalog.resolve(item)
    if not item then
        return false, err, nil, diagnostics
    end

    local record
    valid, validation_err, record = M.validate(item, reuse)
    -- Stop retaining the parsed record before its layout is exposed to the editor.
    reuse = nil
    if not valid then
        return false, validation_err, nil, diagnostics
    end

    if context.check_workspace then
        local safe, check_err = context.check_workspace(true)
        if not safe then
            return false, check_err, nil, diagnostics
        end
    end

    if context.check_startup_editor and not context.check_startup_editor() then
        return false, "startup editor changed before workspace restore", nil, diagnostics
    end

    local view = selected_view or state.get_view(item.id)
    local fits, fit_err, sidebar_widths = editor.check_layout(view and view.tabs or record.tabs)
    if not fits then
        return false, fit_err, nil, diagnostics
    end

    local scratch = {}
    local changed, change_err, restore_diagnostics = rollback.change(function()
        local cold = view == nil
        view = view or snapshot.materialize(record, item.id, scratch, diagnostics)
        return editor.restore(view, false, {
            sidebar_widths = sidebar_widths,
            strict_buffers = cold,
        })
    end)
    if not changed then
        snapshot.discard_unused_scratch(scratch, diagnostics)
        return false, change_err, nil, diagnostics
    end

    vim.list_extend(diagnostics, restore_diagnostics or {})
    item = save.touch(item, diagnostics)
    if context.workspace_anchor then
        state.switch_workspace(context.workspace_anchor)
    end
    if context.resume then
        -- Replaying saved layouts does not count as switching sessions.
        outgoing_item = context.resume.previous
        if not outgoing_item and not state.is_prev_session_cleared() then
            state.set_prev_session(nil)
        end
    end
    commit.activate(item, outgoing_item, context.resume and context.resume.ranks)
    if context.commit_workspace then
        context.commit_workspace(item)
    end
    local ok, recovery_err = pcall(agent_resume.resume_after_reboot, item.id, diagnostics)
    if not ok then
        diagnostics[#diagnostics + 1] = "agent recovery: " .. tostring(recovery_err)
    end
    reconcile(item, diagnostics)

    return observer.finish("load", item, callbacks, diagnostics)
end

function M.validate(item, reuse)
    if vim.fn.isdirectory(item.metadata.cwd) == 0 then
        return false, "directory does not exist: " .. item.metadata.cwd
    end
    local record, err = storage.read_session(item.id, reuse)
    if not record then
        return false, err
    end
    if not state.has_view(item.id) then
        local ready, check_err = snapshot.check_restore(record)
        if not ready then
            return false, check_err
        end
    end
    return true, nil, record
end

function M.after_removal(removed, context, diagnostics)
    local previous = state.get_prev_session()
    state.clear_prev_session()
    if not previous or previous.id == removed.id then
        return
    end

    -- Removal has committed. A failed load leaves the editor detached.
    local called, ok, err, _, load_diagnostics = pcall(M.run, previous, nil, context)
    if not called or not ok then
        diagnostics[#diagnostics + 1] = "could not load previous session "
            .. previous.id
            .. ": "
            .. tostring(called and err or ok)
    end
    vim.list_extend(diagnostics, load_diagnostics or {})
end

function M.last(options, context)
    if state.is_prev_session_cleared() then
        return false, "no previous session"
    end

    local previous = state.get_prev_session()
    if previous then
        return M.run(previous, options, context)
    end

    local sessions, err, catalog_diagnostics = catalog.list()
    if err then
        return false, err
    end

    local current_session = state.get_current_session()
    local candidates = {}
    local function preferred(candidate, existing)
        if candidate.metadata.last_used_at ~= existing.metadata.last_used_at then
            return candidate.metadata.last_used_at > existing.metadata.last_used_at
        end

        local candidate_name = candidate.metadata.name:lower()
        local existing_name = existing.metadata.name:lower()
        if candidate_name ~= existing_name then
            return candidate_name < existing_name
        end

        return candidate.id < existing.id
    end

    for _, item in ipairs(sessions) do
        if not current_session or item.id ~= current_session.id then
            candidates[#candidates + 1] = item
        end
    end
    table.sort(candidates, preferred)

    local skipped = {}
    local failure = "no previous session"
    for _, item in ipairs(candidates) do
        local valid, validation_err = M.validate(item)
        if valid then
            local ok, load_err, loaded, load_diagnostics = M.run(item, options, context)
            if not ok then
                failure = load_err
                break
            end

            local diagnostics = vim.deepcopy(catalog_diagnostics or {})
            vim.list_extend(diagnostics, skipped)
            vim.list_extend(diagnostics, load_diagnostics or {})
            return true, nil, loaded, diagnostics
        end
        skipped[#skipped + 1] = "cannot load " .. item.id .. ": " .. tostring(validation_err)
    end
    if #skipped > 0 then
        failure = (failure or "could not load previous session")
            .. "; "
            .. table.concat(skipped, "; ")
    end
    return false, failure
end

return M
