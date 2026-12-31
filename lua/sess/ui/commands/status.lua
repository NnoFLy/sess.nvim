return function()
    local state = require("sess.state")
    local anchor = state.get_workspace_anchor()
    local current = state.get_current_session()
    local count = #state.get_active_sessions()
    local auto_resume = require("sess.api.opts").get().auto_resume

    local workspace = anchor or "none (no workspace is bound)"
    if anchor and count == 0 then
        workspace = anchor .. " (empty workspace)"
    end

    local lines = {
        "Workspace anchor: " .. workspace,
        "Current session: " .. (current and current.metadata.name or "none"),
        "Session directory: " .. (current and current.metadata.cwd or "none"),
        "Active sessions: " .. count,
        "Auto-resume: " .. (auto_resume and "enabled" or "disabled"),
    }
    vim.api.nvim_echo({ { table.concat(lines, "\n") } }, true, {})
end
