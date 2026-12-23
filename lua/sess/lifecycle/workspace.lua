local catalog = require("sess.session")
local create = require("sess.lifecycle.create")
local editor = require("sess.editor")
local load = require("sess.lifecycle.load")
local observer = require("sess.lifecycle.observer")
local path = require("sess.path")
local rollback = require("sess.lifecycle.editor_rollback")
local save = require("sess.lifecycle.save")
local state = require("sess.state")
local storage = require("sess.storage")
local guard = require("sess.lifecycle.workspace_guard")
local persistence = require("sess.lifecycle.workspace_persistence")

local M = {}

function M.switch(directory, expected, options)
    local anchor = type(directory) == "string"
        and directory ~= ""
        and not directory:find("\0", 1, true)
        and path.identity(vim.fn.fnamemodify(directory, ":p"))
    if not anchor or vim.fn.isdirectory(anchor) ~= 1 then
        return false, "workspace directory does not exist: " .. tostring(directory)
    end
    local ok, err, record, identity = storage.read_workspace(anchor)
    if not ok then
        return false, err
    end
    if expected and not vim.deep_equal(expected, identity) then
        return false, "saved workspace changed or is no longer available"
    end
    if state.get_workspace_anchor() == anchor then
        return true, nil, state.get_workspace_record(anchor), {}
    end

    local diagnostics = {}
    local function collect(warnings)
        vim.list_extend(diagnostics, warnings or {})
    end
    if not guard.editor_is_safe() then
        return false,
            "cannot replace an unmanaged editor layout; switch from a Sess session or an empty editor"
    end

    local members = {}
    local previous, selected, new_item
    if record then
        for _, id in ipairs(record.active_ids) do
            local item, lookup_err = catalog.get(id)
            if not item then
                return false,
                    "cannot switch workspace: " .. (lookup_err or ("missing member " .. id))
            end
            if not state.is_current_session(id) then
                local valid, validation_err = load.validate(item)
                if not valid then
                    return false, "cannot switch workspace: " .. validation_err
                end
            end
            members[#members + 1] = item
            if id == record.current_id then
                selected = item
            end
        end
        if record.previous_id then
            local lookup_err
            previous, lookup_err = catalog.get(record.previous_id)
            if not previous then
                return false,
                    "cannot switch workspace: " .. (lookup_err or "missing previous session")
            end
        end
        selected = selected or members[1]
    else
        local warnings
        new_item, err, warnings = catalog.get_by_path(anchor)
        collect(warnings)
        if err or not new_item and #diagnostics > 0 then
            return false,
                err or "cannot create workspace session: catalog contains unusable records",
                nil,
                diagnostics
        end
    end

    local function check_workspace()
        if not guard.editor_is_safe() then
            return false, "editor layout changed before workspace switch"
        end
        return guard.check_record(anchor, identity)
    end
    local ready, before_err = observer.before(
        "workspace",
        selected or new_item or state.get_current_session(),
        options.hooks,
        { anchor = anchor }
    )
    if not ready then
        return false, before_err, nil, diagnostics
    end
    local previous_anchor = state.get_workspace_anchor()
    local source = options.auto_resume and state.get_writable_workspace_anchor()
    local before = state.get_workspace_record(source)
    local safe, check_err = check_workspace()
    if not safe then
        return false, check_err, nil, diagnostics
    end
    local publish_source = source and state.has_managed_sessions()
    local function prepare_transition(outgoing_saved)
        if publish_source and not outgoing_saved then
            -- An idempotent member load doesn't run the ordinary outgoing save.
            local saved, save_err, _, warnings = save.outgoing(options.hooks)
            collect(warnings)
            if not saved then
                return false, save_err
            end
        end
        local valid, validation_err = check_workspace()
        if not valid then
            return false, validation_err
        end
        if publish_source then
            local published, write_err = persistence.publish(source, before, diagnostics)
            if not published then
                return false, write_err
            end
            publish_source = false
        end
        return true
    end

    local function commit_workspace(item)
        local ordered, keep = {}, {}
        for _, member in ipairs(members) do
            ordered[#ordered + 1], keep[member.id] = member.id, true
        end
        if not record then
            ordered[1], keep[item.id] = item.id, true
        end
        for _, active in ipairs(state.get_active_sessions()) do
            if not keep[active.id] then
                -- Keep captured layouts and jobs available for ordinary load.
                state.remove_active_session(active.id)
            end
        end
        assert(state.set_active_order(ordered))
        state.set_prev_session(
            previous and (not item or previous.id ~= item.id) and previous or nil
        )
        state.commit_workspace(anchor, options.auto_resume, record ~= nil)
    end
    local context = {
        hooks = options.hooks,
        check_workspace = prepare_transition,
    }
    local function failed(message)
        if not vim.deep_equal(state.get_workspace_record(source), before) then
            state.suspend_workspace_publication()
            diagnostics[#diagnostics + 1] =
                "workspace publication paused after an incomplete switch"
        end
        return false, message, nil, diagnostics
    end
    local function transition(run, target)
        local called, success, failure, _, warnings = pcall(run, target, nil, context)
        collect(warnings)
        if not called or not success then
            return false, called and failure or success
        end
        return true
    end

    if not record or selected then
        for _, member in ipairs(members) do
            if member.id ~= selected.id and not vim.list_contains(before.active_ids, member.id) then
                ok, err = transition(load.run, member)
                if not ok then
                    return failed(err)
                end
            end
        end
        context.commit_workspace = commit_workspace
        if record or new_item then
            ok, err = transition(load.run, selected or new_item)
        else
            ok, err = transition(create.run, anchor)
        end
        if not ok then
            return failed(err)
        end
    else
        local warnings
        ok, err, _, warnings = save.outgoing(options.hooks)
        collect(warnings)
        if not ok then
            return failed(err)
        end
        ok, err = prepare_transition(true)
        if not ok then
            return failed(err)
        end
        ok, err = rollback.change(function()
            editor.empty(anchor, { reuse_clean = true })
        end)
        if not ok then
            return failed(err)
        end
        state.set_current_session(nil)
        commit_workspace()
    end
    record = state.get_workspace_record(anchor)
    persistence.record_use(anchor, identity, diagnostics)
    observer.finish(
        "workspace",
        state.get_current_session(),
        options.hooks,
        diagnostics,
        { workspace = record, anchor = anchor, previous_anchor = previous_anchor, complete = true }
    )
    return true, nil, record, diagnostics
end

return M
