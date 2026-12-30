local catalog = require("sess.session")
local editor = require("sess.editor")
local state = require("sess.state")
local storage = require("sess.storage")
local observer = require("sess.lifecycle.observer")
local target = require("sess.lifecycle.target")
local snapshot = require("sess.snapshot")
local scope = require("sess.lifecycle.operation_scope")
local terminals = require("sess.terminal.views")

local M = {}

function M.snapshot(item, view)
    local ok, record = pcall(snapshot.project, view, item.id)
    if not ok then
        return false, "could not project session snapshot: " .. tostring(record)
    end
    return storage.replace_snapshot(item.id, record)
end

-- Quietly checkpoint layouts with persistent terminal slots. The ordinary
-- save/quit paths still own hooks, usage metadata, and the in-memory view.
function M.setup_terminal_checkpoint(group, options)
    if
        not options.auto_save
        or not vim.tbl_get(options, "integrations", "tmux", "restore_on_reboot")
        or vim.uv.os_uname().sysname ~= "Linux"
    then
        return
    end
    local queued, previous_layout, previous_owner, last_error
    local function checkpoint()
        local owner = state.get_current_session_id()
        if owner ~= previous_owner then
            previous_layout, previous_owner, last_error = nil, owner, nil
        end
        if not owner or vim.tbl_contains(options.exclude_filetypes or {}, vim.bo.filetype) then
            return
        end
        if not previous_layout then
            local has_terminal = vim.iter(vim.api.nvim_list_wins()):any(function(win)
                return terminals.snapshot_identity(vim.api.nvim_win_get_buf(win), owner)
            end)
            if not has_terminal then
                return
            end
        end
        local record = snapshot.project(editor.capture(), owner)
        if vim.deep_equal(previous_layout, record) then
            return
        end
        local ok, err = storage.replace_snapshot(owner, record)
        if not ok then
            error(err, 0)
        end
        -- Also capture the removal of the last terminal slot, then stop.
        local has_terminal_slot = vim.iter(record.buffers):any(function(buf)
            return buf.kind == "terminal"
        end)
        previous_layout = has_terminal_slot and record or nil
    end
    local function queue()
        if queued then
            return
        end
        queued = true
        vim.defer_fn(function()
            queued = false
            if vim.v.exiting ~= vim.NIL then
                return
            end
            if scope.is_busy() then
                queue()
                return
            end
            local ok, err = pcall(checkpoint)
            if not ok and err ~= last_error then
                require("sess.log").warn(
                    "could not checkpoint persistent terminal layout: " .. tostring(err)
                )
            end
            last_error = not ok and err or nil
        end, 500)
    end
    vim.api.nvim_create_autocmd({
        "BufWinEnter",
        "DirChanged",
        "TabClosed",
        "TabEnter",
        "TabNew",
        "TermClose",
        "TermOpen",
        "WinClosed",
        "WinEnter",
        "WinNew",
        "WinResized",
    }, { group = group, callback = queue })
    vim.api.nvim_create_autocmd("User", {
        group = group,
        pattern = { "SessTerminalViewOpened", "SessTerminalViewDirectoryChanged" },
        callback = queue,
    })
end

-- Usage metadata is best-effort only after the snapshot/editor action succeeds.
function M.touch(item, diagnostics)
    local called, updated, err = pcall(catalog.touch, item.id)
    if not called then
        err, updated = updated, nil
    end

    if err then
        table.insert(diagnostics, "metadata update failed: " .. tostring(err))
    end

    return updated or item
end

-- Internal saves share the caller's guard and hook overrides.
function M.current(callbacks)
    local item, err = target.resolve()
    if not item then
        return false, err
    end

    local view = editor.capture()
    local ok, save_err = M.snapshot(item, view)
    if not ok then
        return false, save_err
    end

    state.set_view(item.id, view)

    local diagnostics = {}
    item = M.touch(item, diagnostics)
    state.replace(item)

    return observer.finish("save", item, callbacks, diagnostics)
end

function M.outgoing(callbacks, already_saved)
    if already_saved or not state.get_current_session() then
        return true, nil, nil, {}
    end

    local ok, err, item, diagnostics = M.current(callbacks)
    if not ok then
        return false, "failed to save outgoing session: " .. tostring(err)
    end

    return true, nil, item, diagnostics
end

function M.save(callbacks, ...)
    if select("#", ...) > 0 then
        return false, "save() takes no arguments and saves only the current session"
    end

    return M.current(callbacks)
end

return M
