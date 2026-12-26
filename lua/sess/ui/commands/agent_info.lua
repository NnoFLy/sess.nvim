local agent = require("sess.api.agent")
local state = require("sess.api.state")

return function()
    local ok, err, focused = agent.focused()
    if not ok then
        return false, err
    end
    if not focused then
        return false, "No focused agent in the current session"
    end

    local explained, explain_err, explanation = agent.explain(nil, focused.id)
    if not explained then
        return false, explain_err
    end
    local session = state.current()
    local lines = require("sess.ui.agent_status").details(explanation, {
        session = session and session.metadata.name,
    })
    vim.api.nvim_echo({ { table.concat(lines, "\n") } }, true, {})
    return true
end
