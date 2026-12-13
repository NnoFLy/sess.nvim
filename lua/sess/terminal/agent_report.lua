local recovery = require("sess.terminal.agent_resume")
local storage = require("sess.storage")
local tmux = require("sess.terminal.tmux")

local M = {}
local function with_lock(callback)
    local result, err, warning
    vim.wait(2000, function()
        local _
        result, err, _, warning = storage.with_create_lock(callback)
        return result or not (err and err:match("^session creation is already in progress:"))
    end, 25)
    return result, err or warning
end

local function looks_like_shutdown(pane)
    -- A clean reboot may signal the workload before terminating the server.
    return pane.signal == 1 or pane.signal == 15 or pane.status == 129 or pane.status == 143
end

function M.finish(socket, target, dismiss)
    local initial, pane_err = tmux.report_pane(socket, target)
    if not initial or initial.running then
        return not pane_err, pane_err
    end
    local before, read_err = recovery.read()
    if not before then
        return false, read_err
    end
    if not before.entries[initial.agent_terminal] then
        return true -- a confirmed Stop already invalidated the claim
    end
    return with_lock(function()
        local pane, pane_err = tmux.report_pane(socket, target)
        if not pane or pane.running then
            return not pane_err, pane_err
        end
        if not tmux.same(pane, initial) then
            return false, "the completed terminal changed"
        end
        local data, err = recovery.read()
        if not data then
            return false, err
        end
        local logical = pane.agent_terminal
        local entry = data.entries[logical]
        if not entry or not recovery.matches_pane(entry, pane, logical) then
            return true
        end
        local host, host_err = recovery.host()
        if not host or not vim.deep_equal(host, entry.host) or entry.socket ~= socket then
            return false, host_err or "the terminal recovery host or socket changed"
        end
        local valid, identity_err = recovery.identity(entry)
        if not valid then
            return false, identity_err
        end
        if not looks_like_shutdown(pane) then
            data.entries[logical] = nil
            local written, write_err = recovery.write(data)
            if not written then
                return false, write_err
            end
        end
        if dismiss and pane.interactive then
            return tmux.dismiss_completed_shell(pane, socket)
        end
        return true
    end)
end

return M
