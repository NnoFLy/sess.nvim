local catalog = require("sess.session")
local state = require("sess.state")
local storage = require("sess.storage")
local load = require("sess.lifecycle.load")
local create = require("sess.lifecycle.create")
local save = require("sess.lifecycle.save")
local editor = require("sess.editor")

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
    if vim.fn.isdirectory(item.metadata.cwd) == 0 then
        return nil, "directory does not exist: " .. item.metadata.cwd
    end
    local status, snapshot_err = storage.inspect_snapshot(id)
    if status ~= "available" then
        return nil, snapshot_err
    end
    return item
end

local function first_launch(anchor, context, is_safe, diagnostics)
    local item, err, warnings = catalog.get_by_path(anchor)
    vim.list_extend(diagnostics, warnings or {})
    if err then
        return false, err
    end
    -- An unusable catalog entry is not evidence that the directory is absent.
    if not item and #diagnostics > 0 then
        return false, "cannot create startup session: catalog contains unusable records"
    end
    if not is_safe() then
        return false, "startup editor changed before workspace restore"
    end
    local ok, response = editor.preserve_startup(function(bufhidden)
        local transition = item and load.run or create.run
        -- Return the full transition response as one value through protection.
        return {
            transition(item or anchor, nil, {
                hooks = context.hooks,
                check_startup_editor = function()
                    return is_safe(bufhidden)
                end,
            }),
        }
    end)
    if not ok then
        return false, response
    end
    vim.list_extend(diagnostics, response[4] or {})
    return response[1], response[2]
end

local function replay(record, context, is_safe, diagnostics)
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
    if not is_safe() then
        return false, "startup editor changed before workspace restore"
    end
    local protected, protection_err = editor.preserve_startup(function(bufhidden)
        local function check_startup_editor()
            -- After the first commit, the active session owns the layout.
            return state.has_managed_sessions() or is_safe(bufhidden)
        end
        local function restore(item)
            if not check_startup_editor() then
                skipped(item.id, "startup editor changed before workspace restore")
                return false
            end
            local called, ok, err, _, warnings = pcall(load.run, item, nil, {
                hooks = context.hooks,
                check_startup_editor = check_startup_editor,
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
        if not restore(selected) then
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
    local diagnostics = {}
    local function startup()
        local ok, err, record = storage.read_workspace(anchor)
        if not ok then
            return false, err
        end
        if not record then
            return first_launch(anchor, context, is_safe, diagnostics)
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
    state.allow_workspace_publication()
    return true, nil, result(), diagnostics
end

function M.exit(options, hooks)
    local diagnostics = {}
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
    local anchor = state.get_writable_workspace_anchor()
    if not anchor then
        return true, nil, nil, diagnostics
    end
    local record = state.get_workspace_record(anchor)
    local ok, err, warning = storage.write_workspace(anchor, record)
    if warning then
        diagnostics[#diagnostics + 1] = warning
    end
    return ok, err, record, diagnostics
end

return M
