local opts = require("sess.api.opts")
local process = require("sess.agent.process_probe")
local terminal = require("sess.agent.terminal_probe")
local token = require("sess.agent.program_status_token")

local M = {}
local prefix = "\27]7501;"
local reply = prefix .. "?\27\\"
local states =
    { idle = true, working = true, blocked = true, done = true, error = true, clear = true }
local apps = { codex = "codex", claude = "claude", ["claude-code"] = "claude", pi = "pi" }
local dialogs = { ["startup/trust"] = true, ["startup/hooks"] = true, ["startup/update"] = true }
local direct = {}
local completion_revision = 0
local refresh_pending = false

local function valid_text(encoded, limit)
    if #encoded > math.ceil(limit / 3) * 4 or not encoded:match("^[A-Za-z0-9+/]*=?=?$") then
        return false
    end
    if #encoded % 4 ~= 0 and not encoded:find("=", 1, true) then
        encoded = encoded .. string.rep("=", 4 - #encoded % 4)
    end
    local ok, decoded = pcall(vim.base64.decode, encoded)
    if not ok or #decoded > limit then
        return false
    end
    local index = 1
    while index <= #decoded do
        local lead = decoded:byte(index)
        if lead < 32 or lead == 127 then
            return false
        end
        if lead < 128 then
            index = index + 1
        else
            if lead < 194 or lead > 244 then
                return false
            end
            local width = lead < 224 and 2 or (lead < 240 and 3 or 4)
            local second = decoded:byte(index + 1)
            local low = (lead == 224 and 160)
                or (lead == 240 and 144)
                or (lead == 194 and 160)
                or 128
            local high = (lead == 237 and 159) or (lead == 244 and 143) or 191
            if not second or second < low or second > high then
                return false
            end
            for offset = 2, width - 1 do
                local byte = decoded:byte(index + offset)
                if not byte or byte < 128 or byte > 191 then
                    return false
                end
            end
            index = index + width
        end
    end
    return true
end

local function parse(body)
    local fields = {}
    for pair in vim.gsplit(body, ":", { plain = true }) do
        local key, value = pair:match("^%s*([a-z]+)%s*=%s*(.-)%s*$")
        if key then
            if #key > 16 then
                return nil
            end
            if not value:match("^[A-Za-z0-9_.,+/=-]*$") then
                if key == "id" or key == "app" or key == "msg" or key == "title" then
                    return nil
                end
            else
                -- Validate every free-text pair, including duplicates. Keep
                -- only the protocol fields needed for attribution and state.
                if key == "msg" or key == "title" then
                    if not valid_text(value, key == "msg" and 2048 or 192) then
                        return nil
                    end
                elseif key == "app" then
                    if not token.valid(value) then
                        return nil
                    end
                    fields.app = value
                elseif key == "id" then
                    if #value > 128 then
                        return nil
                    end
                    local depth = 0
                    for segment in vim.gsplit(value, "/", { plain = true }) do
                        depth = depth + 1
                        if not token.valid(segment) then
                            return nil
                        end
                    end
                    if depth == 0 or depth > 8 then
                        return nil
                    end
                    fields.id = value
                elseif key == "state" then
                    fields.state = value
                end
            end
        end
    end
    if states[fields.state] then
        return fields
    end
end

local function queue_refresh()
    if refresh_pending then
        return
    end
    refresh_pending = true
    vim.schedule(function()
        refresh_pending = false
        pcall(
            vim.api.nvim_exec_autocmds,
            "User",
            { pattern = "SessAgentProgramStatusChanged", modeline = false }
        )
    end)
end

local function selected(entry)
    for _ in pairs(entry.dialogs) do
        return "blocked"
    end
    return entry.root
end

local function entry_for(bufnr, job, agent, run)
    local entry = direct[bufnr]
    if entry and (entry.job ~= job or entry.agent ~= agent or entry.run ~= run) then
        direct[bufnr] = nil
        return nil
    end
    return entry
end

function M.direct_status(bufnr, job, agent, run)
    local entry = entry_for(bufnr, job, agent, run)
    if not entry then
        return nil
    end
    return {
        state = selected(entry),
        clears = entry.clears,
        completion_revision = entry.completion_revision,
        diagnostic = entry.diagnostic,
    }
end

local function matches_application(agent, app)
    local expected = opts.agent_program(agent)
    if expected then
        return app == expected
    end
    return apps[agent] ~= nil and (app == nil or apps[app] == agent)
end

function M.supports(agent)
    return apps[agent] ~= nil or opts.agent_program(agent) ~= nil
end

function M.tmux_status(state, app, agent)
    if state == "" or state == "clear" then
        return nil, "no tmux program status is available"
    end
    if not states[state] or not app or not matches_application(agent, app) then
        return nil, "tmux program status does not match the verified foreground run"
    end
    return state
end

local function parse_request(sequence, terminator)
    if #sequence > 4096 then
        return nil
    end
    local body = sequence:sub(#prefix + 1)
    if vim.endswith(body, "\27\\") then
        body = body:sub(1, -3)
    elseif vim.endswith(body, "\7") then
        body = body:sub(1, -2)
    elseif terminator ~= nil and terminator ~= "\7" and terminator ~= "\27\\" then
        return nil
    elseif #sequence + #(terminator or "\27\\") > 4096 then
        return nil
    end
    if body:find("%c") then
        return nil
    end
    if body == "?" then
        return { query = true }
    end
    return parse(body)
end

local function receive(bufnr, data)
    local sequence = type(data) == "table" and data.sequence
    if type(sequence) ~= "string" or not vim.startswith(sequence, prefix) then
        return
    end
    local report = parse_request(sequence, data.terminator)
    local job = terminal.job_id(bufnr)
    if
        not job
        or not vim.api.nvim_buf_is_valid(bufnr)
        or vim.bo[bufnr].channel ~= job
        or not terminal.job_alive(bufnr)
    then
        return
    end
    local ok, pid = pcall(vim.fn.jobpid, job)
    if not ok then
        return
    end
    local agent, run = process.foreground_agent(pid)
    if not run or not M.supports(agent) then
        return
    end
    local entry = entry_for(bufnr, job, agent, run)
    if report and report.query then
        -- TermRequest defers subsequent terminal responses until this handler
        -- returns. Send synchronously on the originating PTY.
        pcall(vim.api.nvim_chan_send, job, reply)
        return
    end
    if not entry then
        entry = { job = job, agent = agent, run = run, dialogs = {}, clears = 0 }
        direct[bufnr] = entry
    end
    local id, status = report and report.id, report and report.state
    local root_clear = not id and status == "clear"
    local can_clear_without_app = root_clear and report.app == nil and entry.root ~= nil
    local rejection
    if not report then
        rejection = "malformed terminal program report"
    elseif not matches_application(agent, report.app) and not can_clear_without_app then
        rejection = "terminal program report does not match the verified foreground run"
    elseif
        id
        and (agent ~= "codex" or (not dialogs[id] and not (id == "startup" and status == "clear")))
    then
        rejection = "terminal program report uses an unsupported dialog"
    end
    local diagnostics_changed = entry.diagnostic ~= rejection
    entry.diagnostic = rejection
    if rejection then
        if diagnostics_changed then
            queue_refresh()
        end
        return
    end
    local before, prior_completion = selected(entry), entry.completion_revision
    if root_clear then
        if entry.cleared then
            return
        end
        entry.cleared = true
        entry.root = nil
        entry.completion_revision = nil
        entry.dialogs = {}
        entry.clears = entry.clears + 1
    elseif id == "startup" then
        entry.dialogs = {}
    elseif id then
        entry.dialogs[id] = status == "blocked" or nil
        if status == "blocked" then
            entry.cleared = false
        end
    else
        entry.cleared = false
        if status ~= "done" then
            entry.completion_revision = nil
        elseif entry.root ~= "done" then
            completion_revision = completion_revision + 1
            entry.completion_revision = completion_revision
        end
        entry.root = status
    end
    if
        root_clear
        or diagnostics_changed
        or before ~= selected(entry)
        or prior_completion ~= entry.completion_revision
    then
        queue_refresh()
    end
end

local group = vim.api.nvim_create_augroup("sess-agent-program-status", { clear = true })
if vim.fn.exists("##TermRequest") == 1 then
    vim.api.nvim_create_autocmd("TermRequest", {
        group = group,
        callback = function(event)
            receive(event.buf, event.data)
        end,
    })
end
vim.api.nvim_create_autocmd({ "TermOpen", "TermClose", "BufWipeout" }, {
    group = group,
    callback = function(event)
        direct[event.buf] = nil
    end,
})

return M
