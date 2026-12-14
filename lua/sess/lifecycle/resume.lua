local catalog = require("sess.session")
local state = require("sess.state")
local storage = require("sess.storage")
local load = require("sess.lifecycle.load")
local create = require("sess.lifecycle.create")
local save = require("sess.lifecycle.save")
local editor = require("sess.editor")

local M = {}

local function result()
    return { restored_ids = {}, current_id = state.get_current_session_id() }
end

local function current(context, directory)
    local target = directory or vim.fn.getcwd()
    local item, err, diagnostics = catalog.get_by_path(target)
    diagnostics = diagnostics or {}
    if err then
        return false, err, result(), diagnostics
    end
    -- A skipped corrupt catalog entry is not evidence of an unmatched cwd.
    if not item and #diagnostics > 0 then
        return false,
            "cannot create startup session: catalog contains unusable records",
            result(),
            diagnostics
    end
    local ok, operation_err, loaded, warnings
    if item then
        ok, operation_err, loaded, warnings = load.run(item.id, nil, context)
    elseif directory or editor.is_empty_startup() then
        ok, operation_err, loaded, warnings = create.run(target, nil, context)
    else
        return true, nil, result(), diagnostics
    end
    vim.list_extend(diagnostics, warnings or {})
    local resumed = result()
    if ok then
        resumed.restored_ids = { loaded.id }
    end
    return ok, operation_err, resumed, diagnostics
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

local function all(context)
    local resumed, diagnostics = result(), {}
    local ok, err, record = storage.read_resume()
    if not ok or not record then
        return ok, err, resumed, diagnostics
    end

    local survivors, available = {}, {}
    for _, id in ipairs(record.active_ids) do
        local item, validation_err = resumable(id)
        if item then
            survivors[#survivors + 1] = id
            available[id] = true
        else
            diagnostics[#diagnostics + 1] = "cannot resume "
                .. id
                .. ": "
                .. tostring(validation_err)
        end
    end
    local selected = available[record.current_id] and record.current_id or survivors[1]
    if not selected then
        return true, nil, resumed, diagnostics
    end
    local ordered = {}
    for _, id in ipairs(survivors) do
        if id ~= selected then
            ordered[#ordered + 1] = id
        end
    end
    ordered[#ordered + 1] = selected

    local load_context = { hooks = context.hooks, resume = {} }
    for _, id in ipairs(ordered) do
        if id == selected and record.previous_id and record.previous_id ~= selected then
            local previous, previous_err = resumable(record.previous_id)
            load_context.resume.previous = previous
            if not previous then
                diagnostics[#diagnostics + 1] = "cannot resume previous session "
                    .. record.previous_id
                    .. ": "
                    .. tostring(previous_err)
            end
        end
        local loaded, load_err, _, warnings = load.run(id, nil, load_context)
        vim.list_extend(diagnostics, warnings or {})
        -- Preserve recorded order even on partial progress. Ordinary loads may
        -- select the current session last; observers still see normal commits.
        local active = {}
        for _, session in ipairs(state.get_active_sessions()) do
            active[session.id] = true
        end
        local active_order = {}
        for _, recorded in ipairs(record.active_ids) do
            if active[recorded] then
                active_order[#active_order + 1] = recorded
            end
        end
        local reordered, order_err = state.set_active_order(active_order)
        resumed.restored_ids = active_order
        resumed.current_id = state.get_current_session_id()
        if not loaded then
            resumed.failed_id = id
            return false, load_err, resumed, diagnostics
        end
        if not reordered then
            return false, order_err, resumed, diagnostics
        end
    end
    return true, nil, resumed, diagnostics
end

-- Only the startup adapter supplies a verified directory and its live guard.
function M.startup_directory(directory, hooks, recheck)
    local function check_transition(item)
        if not recheck() then
            return false, "startup directory layout changed; leaving it alone"
        end
        if require("sess.path").identity(item.metadata.cwd) ~= directory then
            return false, "startup session no longer matches the launch directory"
        end
        return true
    end
    -- Unlike active-set replay, this is one transition from a clean placeholder.
    -- Leave its options intact for the guard; the transition protects buffers
    -- itself when actually replacing the layout.
    return current({ hooks = hooks, check_transition = check_transition }, directory)
end

function M.startup(mode, context)
    if mode == "none" then
        return true, nil, result(), {}
    elseif mode ~= "current" and mode ~= "all" then
        return false, "smart_auto_load must be none, current or all", result(), {}
    end

    -- Keep unmanaged buffers/jobs alive through hooks, callback drains and all
    -- successive loads. Ordinary hide leaves them unlisted (:ls! / :buffer N),
    -- outside outgoing live-view and snapshot ownership. No startup session is
    -- invented to hold them. Each failed load still rolls back its own layout.
    local resume = mode == "current" and current or all
    local response
    local protected, protection_err = editor.preserve_startup(function()
        response = { resume(context) }
        return true
    end)
    if not protected then
        return false,
            protection_err,
            response and response[3] or result(),
            response and response[4] or {}
    end
    return unpack(response, 1, 4)
end

function M.exit(options, context, publish_global)
    local diagnostics = {}
    if not state.has_managed_sessions() then
        return true, nil, nil, diagnostics
    end
    if
        options.auto_save
        and state.get_current_session()
        and not vim.tbl_contains(options.exclude_filetypes or {}, vim.bo.filetype)
    then
        local ok, err, _, warnings = save.current(context.hooks)
        vim.list_extend(diagnostics, warnings or {})
        if not ok then
            return false, err, nil, diagnostics
        end
    end
    if not publish_global then
        return true, nil, nil, diagnostics
    end
    local record = state.get_resume_state()
    local ok, err = storage.write_resume(record)
    return ok, err, record, diagnostics
end

return M
