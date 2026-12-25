local M = {}
local reports = {}
local pending = {}

local function queue_refresh(buf)
    if pending[buf] then
        return
    end
    pending[buf] = true
    vim.schedule(function()
        pending[buf] = nil
        pcall(vim.api.nvim_exec_autocmds, "User", {
            pattern = "SessDirectTerminalDirectoryChanged",
            modeline = false,
            data = { buf = buf },
        })
    end)
end

local function clear(buf)
    if reports[buf] then
        reports[buf] = nil
        queue_refresh(buf)
    end
end

local function parse(sequence)
    if type(sequence) ~= "string" or sequence:sub(1, 4) ~= "\27]7;" then
        return nil
    end
    local host, encoded = sequence:match("^[Ff][Ii][Ll][Ee]://([^/]*)(/.*)$", 5)
    if not host or host:find("[^a-zA-Z0-9._%-]") then
        return nil
    end
    host = host:lower()
    if host ~= "" and host ~= "localhost" then
        local hostname = vim.uv.os_gethostname()
        if not hostname or host ~= hostname:lower() then
            return nil
        end
    end
    if
        encoded:find("[^a-zA-Z0-9._~!$&'()*+,;=:@/%%%-]")
        or encoded:gsub("%%%x%x", ""):find("%", 1, true)
    then
        return nil
    end
    local directory = encoded:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end)
    -- Also reject UTF-8 encodings of C1 controls.
    if not directory:find("[%c]") and not directory:find("\194[\128-\159]") then
        return directory
    end
end

local function live_job(buf)
    if not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= "terminal" then
        return nil
    end
    local job = vim.b[buf].terminal_job_id
    if
        type(job) == "number"
        and vim.bo[buf].channel == job
        and vim.b[buf].sess_transient_ui ~= true
        and not require("sess.terminal.views").is_managed(buf)
        and require("sess.agent.terminal_probe").job_alive(buf)
    then
        return job
    end
end

--- Last directory reported by this terminal, for display only. Callers establish ownership.
function M.get(buf)
    local report = reports[buf]
    if report then
        if live_job(buf) == report.job then
            return report.directory
        end
        clear(buf)
    end
end

if vim.fn.exists("##TermRequest") == 1 then
    local group = vim.api.nvim_create_augroup("sess-direct-terminal-directory", { clear = true })
    vim.api.nvim_create_autocmd("TermRequest", {
        group = group,
        callback = function(event)
            local directory = parse(type(event.data) == "table" and event.data.sequence)
            if not directory then
                return
            end
            local buf = event.buf
            local job = live_job(buf)
            if not job then
                clear(buf)
                return
            end
            local previous = reports[buf]
            if not previous or previous.job ~= job or previous.directory ~= directory then
                reports[buf] = { job = job, directory = directory }
                queue_refresh(buf)
            end
        end,
    })
    vim.api.nvim_create_autocmd({ "TermOpen", "TermClose", "BufUnload", "BufWipeout" }, {
        group = group,
        callback = function(event)
            clear(event.buf)
        end,
    })
end

return M
