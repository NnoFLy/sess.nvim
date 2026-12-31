local M = {}
local path = require("sess.path")

local function row_value(row)
    return row and (row.value or row)
end

function M.key(value)
    if not value then
        return nil
    end
    local id = value.id
    if value.key ~= nil or id then
        return {
            key = value.key,
            id = id,
        }
    end
    if value.directory and value.path then
        return { directory = true, path = path.identity(value.path) or value.path }
    end
    return nil
end

-- A reopened picker must not select a replacement with the same display name,
-- or a new incarnation reusing a catalog ID or worktree path.
function M.resume_key(value)
    if not value then
        return nil
    end
    local provider = value.provider or "ss"
    local data = value.data
    local identity
    if value.directory then
        identity = { path = value.path }
    elseif provider == "wt" then
        local row, repo = data.row, data.repo
        identity = {
            common_dir = repo.common_dir,
            common_identity = repo._common_identity,
            kind = row.kind,
            path = row.path,
            checkout_identity = row._identity,
            ref = row.ref,
            oid = row.oid,
            branch = row.branch,
        }
    elseif provider == "ws" or provider == "agent" then
        identity = data.identity
    elseif provider == "ss" or provider == "mark" then
        local session = provider == "mark" and data.session or value
        local metadata = session.metadata
        identity = metadata
            and { id = session.id, created_at = metadata.created_at, cwd = metadata.cwd }
    end
    return { resume = { provider = provider, id = value.id, identity = vim.deepcopy(identity) } }
end

local function same_key(left, right)
    if not left or not right then
        return false
    end
    if left.key ~= nil or right.key ~= nil then
        return left.key == right.key
    end
    return left.id == right.id and left.directory == right.directory and left.path == right.path
end

local function matches(value, key)
    if key.resume then
        return vim.deep_equal(M.resume_key(value), key)
    end
    return same_key(M.key(value), key)
end

local function select_manager_entry(picker, index)
    local row = index
    if type(picker.get_row) == "function" then
        local ok, result = pcall(picker.get_row, picker, index)
        if ok then
            row = result
        end
    end
    pcall(picker.set_selection, picker, row)
    return true
end

local function restore_from_manager(picker, key)
    local manager = picker.manager
    if
        type(manager) ~= "table"
        or type(manager.num_results) ~= "function"
        or type(manager.get_entry) ~= "function"
    then
        return nil
    end

    local count = manager:num_results()
    for index = 1, count do
        local ok, entry = pcall(manager.get_entry, manager, index)
        if ok and matches(row_value(entry), key) then
            return select_manager_entry(picker, index)
        end
    end

    -- A successful mutation can remove the selected row. Let Telescope select
    -- the first remaining row rather than retaining a stale entry.
    if count > 0 and not key.resume then
        local row = 0
        if type(picker.get_reset_row) == "function" then
            local ok, result = pcall(picker.get_reset_row, picker)
            if ok then
                row = result
            end
        end
        pcall(picker.set_selection, picker, row)
        return true
    end
    return false
end

function M.current_key(picker)
    if not picker or type(picker.get_selection) ~= "function" then
        return nil
    end
    local ok, selected = pcall(picker.get_selection, picker)
    return ok and M.key(row_value(selected)) or nil
end

function M.restore(picker, finder, key)
    if type(picker.set_selection) ~= "function" or not key then
        return false
    end

    -- Finder results are not necessarily in display order. Once Telescope has
    -- completed the refresh, restore by manager position rather than by the
    -- raw finder index, otherwise selection can jump to a neighbouring row.
    local managed = restore_from_manager(picker, key)
    if managed ~= nil then
        return managed
    end

    local rows = finder and finder.results or {}
    for index, row in ipairs(rows) do
        if matches(row_value(row), key) then
            pcall(picker.set_selection, picker, index)
            return true
        end
    end

    if #rows > 0 and not key.resume then
        pcall(picker.set_selection, picker, 1)
        return true
    end
    return false
end

function M.attach(picker)
    if not picker or picker._sess_selection_restore_attached then
        return picker and picker._sess_selection_restore_attached == true
    end
    if type(picker.register_completion_callback) ~= "function" then
        return false
    end

    local ok = pcall(function()
        picker:register_completion_callback(function()
            M.restore_pending(picker)
        end)
    end)
    if ok then
        picker._sess_selection_restore_attached = true
    end
    return ok
end

function M.is_attached(picker)
    return picker and picker._sess_selection_restore_attached == true
end

function M.queue(picker, finder, key)
    if not picker or not key then
        return
    end
    picker._sess_pending_selection_restore = {
        finder = finder,
        key = key,
    }
end

--- User navigation during a refresh takes precedence over its saved row.
function M.update_pending(picker, key)
    local pending = picker._sess_pending_selection_restore
    if pending and key then
        pending.key = key
    end
end

function M.preferred_key(picker)
    local pending = picker._sess_pending_selection_restore
    return pending and pending.key or M.current_key(picker)
end

function M.restore_pending(picker)
    local pending = picker and picker._sess_pending_selection_restore
    if not pending then
        return false
    end
    picker._sess_pending_selection_restore = nil
    return M.restore(picker, picker.finder or pending.finder, pending.key)
end

function M.cancel(picker)
    if picker then
        picker._sess_pending_selection_restore = nil
    end
end

return M
