local catalog = require("sess.session")
local state = require("sess.state")
local storage = require("sess.storage")
local load = require("sess.lifecycle.load")
local create = require("sess.lifecycle.create")
local save = require("sess.lifecycle.save")
local editor = require("sess.editor")
local rollback = require("sess.lifecycle.editor_rollback")
local observer = require("sess.lifecycle.observer")
local paths = require("sess.path")
local guard = require("sess.lifecycle.workspace_guard")
local persistence = require("sess.lifecycle.workspace_persistence")
local agent_resume = require("sess.terminal.agent_resume")

local M = {}

local function result()
    return {
        restored_ids = vim.tbl_map(function(item)
            return item.id
        end, state.get_active_sessions()),
        current_id = state.get_current_session_id(),
    }
end

local function resumable(id)
    local item, err = catalog.get(id)
    if not item then
        return nil, err or "session not found"
    end
    local ready, validation_err = load.validate(item)
    if not ready then
        return nil, validation_err
    end
    return item
end

local function open_anchor_session(anchor, context, is_safe, diagnostics, switch)
    local item, err, warnings = catalog.get_by_path(anchor)
    vim.list_extend(diagnostics, warnings or {})
    if err then
        return false, err
    end
    -- An unusable catalog entry is not evidence that the directory is absent.
    if not item and #diagnostics > 0 then
        return false, "cannot create session for workspace: catalog contains unusable records"
    end
    if switch then
        local ready, reason = switch.prepare()
        if not ready then
            return false, reason
        end
    elseif not is_safe() then
        return false, "startup editor changed before workspace restore"
    end
    local ok, response = editor.preserve_startup(function(bufhidden)
        local transition = item and load.run or create.run
        -- Return the full transition response as one value through protection.
        return {
            transition(item or anchor, nil, {
                hooks = context.hooks,
                workspace_anchor = switch and anchor or nil,
                check_workspace = switch and function()
                    return switch.check(bufhidden)
                end or nil,
                check_startup_editor = is_safe and function()
                    return is_safe(bufhidden)
                end or nil,
            }),
        }
    end)
    if not ok then
        return false, response
    end
    vim.list_extend(diagnostics, response[4] or {})
    return response[1], response[2]
end

local function replay(record, context, is_safe, diagnostics, switch)
    local ranks, available, complete = {}, {}, true
    local function skipped(id, err)
        complete = false
        diagnostics[#diagnostics + 1] = "cannot resume " .. id .. ": " .. tostring(err)
    end
    local function inspect(id, is_previous)
        local called, item, err = pcall(resumable, id)
        if called and item then
            return item
        end
        skipped(is_previous and "previous session " .. id or id, called and err or item)
    end
    for i, id in ipairs(record.active_ids) do
        ranks[id] = i
        available[id] = inspect(id)
    end

    local previous
    if record.previous_id then
        if ranks[record.previous_id] then
            previous = available[record.previous_id]
        else
            previous = inspect(record.previous_id, true)
        end
    end

    local selected = available[record.current_id]
    if not selected then
        for _, id in ipairs(record.active_ids) do
            if available[id] then
                selected = available[id]
                break
            end
        end
    end
    if not selected then
        return false, "could not restore any workspace sessions"
    end
    if switch then
        local ready, reason = switch.prepare()
        if not ready then
            return false, reason
        end
    elseif not is_safe() then
        return false, "startup editor changed before workspace restore"
    end
    local protected, protection_err = editor.preserve_startup(function(bufhidden)
        local function check_startup_editor()
            -- After the first commit, the active session owns the layout.
            return not is_safe or state.has_managed_sessions() or is_safe(bufhidden)
        end
        local function restore(item)
            if not check_startup_editor() then
                skipped(item.id, "startup editor changed before workspace restore")
                return false
            end
            local workspace_anchor
            if switch and state.get_workspace_anchor() ~= record.anchor then
                workspace_anchor = record.anchor
            end
            local called, ok, err, _, warnings = pcall(load.run, item, nil, {
                hooks = context.hooks,
                workspace_anchor = workspace_anchor,
                check_startup_editor = check_startup_editor,
                check_workspace = switch and function()
                    return switch.check(bufhidden)
                end or nil,
                resume = {
                    previous = previous and previous.id ~= item.id and previous or nil,
                    ranks = ranks,
                },
            })
            vim.list_extend(diagnostics, warnings or {})
            if not called or not ok then
                skipped(item.id, called and err or ok)
                return false
            end
            return true
        end
        for _, id in ipairs(record.active_ids) do
            if available[id] and id ~= selected.id then
                restore(available[id])
            end
        end
        if
            not restore(selected)
            and (not switch or state.get_workspace_anchor() == record.anchor)
        then
            -- The selected snapshot passed preflight but failed to load. Switch
            -- to the first successful member whose live view can be selected.
            for _, item in ipairs(state.get_active_sessions()) do
                if item.id == state.get_current_session_id() or restore(item) then
                    break
                end
            end
        end
        return true
    end)
    if not protected then
        return false, protection_err
    end
    if not complete then
        return false, "could not fully restore workspace"
    end
    return true
end

function M.startup(anchor, is_safe, context)
    if not state.begin_workspace_restore(anchor) then
        return false, "workspace startup requires a launch anchor bound by the startup adapter"
    end
    local diagnostics, identity = {}, nil
    local function startup()
        local ok, err, record, saved_identity = storage.read_workspace(anchor)
        identity = saved_identity
        if not ok then
            return false, err
        end
        if not record then
            return open_anchor_session(anchor, context, is_safe, diagnostics)
        end
        if #record.active_ids == 0 then
            return true
        end
        return replay(record, context, is_safe, diagnostics)
    end
    local called, ok, err = pcall(startup)
    if not called or not ok then
        return false,
            tostring(called and err or ok)
                .. "; workspace changes will not be remembered for "
                .. anchor,
            result(),
            diagnostics
    end
    state.allow_workspace_publication(identity ~= nil)
    persistence.record_use(anchor, identity, diagnostics)
    return true, nil, result(), diagnostics
end

local function publish(diagnostics)
    local anchor = state.get_writable_workspace_anchor()
    if not anchor then
        return true
    end
    return persistence.publish(anchor, state.get_workspace_record(anchor), diagnostics)
end

function M.switch(directory, context)
    local anchor = paths.identity(directory)
    if not anchor or vim.fn.isdirectory(anchor) ~= 1 then
        return false, "workspace requires an existing directory: " .. tostring(directory)
    end
    local outgoing_anchor = state.get_workspace_anchor()
    if anchor == outgoing_anchor then
        return true, nil, result(), {}
    end

    local read_ok, read_err, record, identity = storage.read_workspace(anchor)
    if not read_ok then
        return false, read_err
    end
    if not guard.editor_is_safe() then
        return false, "cannot replace an unmanaged editor layout"
    end
    local diagnostics = {}
    local function check(bufhidden)
        if not guard.editor_is_safe(bufhidden) then
            return false, "editor layout changed before workspace switch"
        end
        return guard.check_record(anchor, identity)
    end
    local function prepare()
        local ready, reason = observer.before("workspace", nil, context.hooks, { anchor = anchor })
        if not ready then
            return false, reason
        end
        local safe, check_err = check()
        if not safe then
            return false, check_err
        end
        if state.get_current_session() then
            local saved, save_err, _, warnings = save.outgoing(context.hooks)
            vim.list_extend(diagnostics, warnings or {})
            if not saved then
                return false, save_err
            end
            safe, check_err = check()
            if not safe then
                return false, check_err
            end
        end
        if context.auto_resume and state.has_managed_sessions() then
            local published, publish_err = publish(diagnostics)
            if not published then
                return false, "failed to save outgoing workspace: " .. tostring(publish_err)
            end
        end
        return true
    end

    local switch = { prepare = prepare, check = check }
    local ok, err
    if not record then
        ok, err = open_anchor_session(anchor, context, nil, diagnostics, switch)
    elseif #record.active_ids > 0 then
        ok, err = replay(record, context, nil, diagnostics, switch)
    else
        ok, err = prepare()
        if ok then
            ok, err = rollback.change(function()
                editor.empty(anchor, { reuse_clean = true })
            end)
            if ok then
                state.switch_workspace(anchor)
            end
        end
    end
    if state.get_workspace_anchor() == anchor then
        if ok then
            ok, err = guard.check_record(anchor, identity)
        end
        if ok and context.auto_resume then
            state.allow_workspace_publication(identity ~= nil)
        elseif not ok then
            err = tostring(err) .. "; workspace changes will not be remembered for " .. anchor
        end
        if ok then
            persistence.record_use(anchor, identity, diagnostics)
        end
        observer.finish("workspace", state.get_current_session(), context.hooks, diagnostics, {
            anchor = anchor,
            previous_anchor = outgoing_anchor,
            complete = ok,
        })
    end
    return ok, err, result(), diagnostics
end

function M.exit(options, hooks)
    local diagnostics = {}
    local called, checkpointed, checkpoint_err, _, lock_diagnostic =
        pcall(agent_resume.checkpoint_at_exit)
    if not called or not checkpointed then
        local reason = called and checkpoint_err or checkpointed
        diagnostics[#diagnostics + 1] = "could not checkpoint terminals at exit: "
            .. tostring(reason or "unknown error")
    end
    if lock_diagnostic then
        diagnostics[#diagnostics + 1] = lock_diagnostic
    end
    if not state.has_managed_sessions() then
        return true, nil, nil, diagnostics
    end
    if
        options.auto_save
        and state.get_current_session()
        and not vim.tbl_contains(options.exclude_filetypes or {}, vim.bo.filetype)
    then
        local ok, err, _, warnings = save.current(hooks)
        vim.list_extend(diagnostics, warnings or {})
        if not ok then
            return false, err, nil, diagnostics
        end
    end
    local ok, err, record = publish(diagnostics)
    return ok, err, record, diagnostics
end

return M
