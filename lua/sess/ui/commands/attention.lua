local agent_api = require("sess.api.agent")
local attention = require("sess.ui.attention")
local log = require("sess.log")

local M = {}

local function report(ok, err, _, diagnostics)
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
    end
    return ok
end

local function focused(entries, buf)
    -- Do not translate a terminal history/browse view or use agent.focused(),
    -- which returns the selection remembered for a session.
    local owner = require("sess.api.state").current()
    local fallback
    for _, entry in ipairs(entries) do
        if entry.identity.bufnr == buf then
            if owner and entry.session.id == owner.id then
                return entry
            end
            fallback = fallback or entry
        end
    end
    return fallback
end

function M.open()
    return require("sess.ui.telescope")({ default_text = "agent:", attention = true })
end

function M.run(kind)
    local buf = vim.api.nvim_get_current_buf()
    local ok, err, entries, diagnostics = agent_api.list_live()
    if not report(ok, err, nil, diagnostics) then
        return false
    end
    if vim.api.nvim_get_current_buf() ~= buf then
        return report(false, "Focused buffer changed while finding live agents")
    end
    local current = focused(entries, buf)
    if not kind then
        if not current then
            return report(false, "Current window is not a verified live agent terminal")
        end
        return report(attention.acknowledge(current))
    end

    local targets = attention.query(entries, kind)
    if #targets == 0 then
        return report(
            false,
            kind == "blocked" and "No agents need input" or "No unseen agent completions"
        )
    end
    local selected = targets[1]
    if current then
        local key = current.agent.attention_key
        for index, entry in ipairs(targets) do
            if entry.agent.attention_key == key then
                selected = targets[index % #targets + 1]
                break
            end
        end
    end
    -- One guarded attempt. A stale selection or cancelled switch must not
    -- cause a second switch or mark another completion as seen.
    return report(attention.focus(selected, true))
end

return M
