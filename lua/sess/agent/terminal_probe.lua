local M = {}

local MAX_READ_LINES = 200
local MAX_TOP_LINES = 25
local MAX_BOTTOM_LINES = 25
local MAX_LINE_LENGTH = 1000
local MAX_SNAPSHOT_LINE_BYTES = 65536
local MAX_TITLE_LENGTH = 200
local exited_jobs = {}

local normalized

local function utf8_width(byte)
    if byte and byte >= 194 and byte <= 223 then
        return 2
    end
    if byte and byte >= 224 and byte <= 239 then
        return 3
    end
    if byte and byte >= 240 and byte <= 244 then
        return 4
    end
    return nil
end

local function truncate(value, limit)
    if #value <= limit then
        return value
    end
    local result = value:sub(1, limit)
    -- Do not leave a partial UTF-8 sequence in the diagnostic or evidence.
    local last = #result
    while last > 0 and result:byte(last) >= 128 and result:byte(last) <= 191 do
        last = last - 1
    end
    local width = utf8_width(result:byte(last))
    if width and #result - last + 1 < width then
        result = result:sub(1, last - 1)
    end
    return result
end

local function clean_title(value)
    return truncate(normalized(value), MAX_TITLE_LENGTH)
end

local function utf8_continuation(value, index)
    local byte = value:byte(index)
    if not byte or byte < 128 or byte > 191 then
        return false
    end

    local lead = index - 1
    while lead > 0 do
        local previous = value:byte(lead)
        if previous < 128 or previous > 191 then
            break
        end
        lead = lead - 1
    end
    local first = value:byte(lead)
    local width
    if first and first >= 194 and first <= 223 then
        width = 2
    elseif first and first >= 224 and first <= 239 then
        width = 3
    elseif first and first >= 240 and first <= 244 then
        width = 4
    else
        return false
    end
    local offset = index - lead
    return offset > 0 and offset < width
end

local function osc_end(value, start)
    local index = start
    while index <= #value do
        local byte = value:byte(index)
        if byte == 7 or (byte == 156 and not utf8_continuation(value, index)) then -- BEL or C1 ST
            return index, value:sub(start, index - 1), true
        elseif byte == 27 and value:byte(index + 1) == 92 then -- ST (ESC \\)
            return index + 1, value:sub(start, index - 1), true
        end
        index = index + 1
    end
    return #value, nil, false
end

local function capture_title(payload, on_title)
    local title = payload:match("^[02];(.*)$")
    if title and on_title then
        on_title(clean_title(title))
    end
end

normalized = function(value, on_title)
    value = value:gsub("\r", "")
    local result = {}
    local index = 1
    while index <= #value do
        local byte = value:byte(index)
        if byte == 27 or (byte == 155 and not utf8_continuation(value, index)) then
            local introducer = value:byte(index + 1)
            local csi = byte == 155 or introducer == 91
            if csi then
                local cursor = byte == 155 and index + 1 or index + 2
                while cursor <= #value do
                    local final = value:byte(cursor)
                    if final >= 64 and final <= 126 then
                        cursor = cursor + 1
                        break
                    end
                    cursor = cursor + 1
                end
                -- An unterminated control sequence is discarded, rather than
                -- allowing arbitrary terminal data into the observation.
                index = cursor
            elseif introducer == 93 then
                local finish, payload, complete = osc_end(value, index + 2)
                if complete and payload then
                    capture_title(payload, on_title)
                    index = finish + 1
                else
                    index = #value + 1
                end
            else
                -- Drop an unknown two-byte ESC sequence. It is not input and
                -- must not become visible evidence merely because it is unknown.
                index = math.min(#value + 1, index + 2)
            end
        elseif byte == 157 and not utf8_continuation(value, index) then -- C1 OSC
            local finish, payload, complete = osc_end(value, index + 1)
            if complete and payload then
                capture_title(payload, on_title)
                index = finish + 1
            else
                index = #value + 1
            end
        elseif
            byte < 32 or (byte >= 127 and byte <= 159 and not utf8_continuation(value, index))
        then
            -- Keep ordinary text and tabs, but remove terminal controls such as
            -- BEL and backspace even when they are not part of an ANSI sequence.
            -- UTF-8 continuation bytes overlap the C1 control range, so retain
            -- them when they follow a non-ASCII lead byte.
            if byte == 9 then
                result[#result + 1] = "\t"
            end
            index = index + 1
        else
            result[#result + 1] = string.char(byte)
            index = index + 1
        end
    end
    return truncate(table.concat(result), MAX_LINE_LENGTH)
end

local function is_blank(value)
    return value:match("^%s*$") ~= nil
end

local function trim_trailing_blank(lines)
    local last = #lines
    while last > 0 and is_blank(lines[last]) do
        last = last - 1
    end
    return last
end

local function non_empty_slice(lines, first, last, limit)
    local result = {}
    for index = first, last do
        if not is_blank(lines[index]) then
            result[#result + 1] = lines[index]
            if #result == limit then
                break
            end
        end
    end
    return result
end

local function failed_snapshot(bufnr, changedtick, message)
    return {
        bufnr = bufnr,
        changedtick = changedtick,
        bottom_lines = {},
        recent_lines = {},
        current_prompt_lines = {},
        top_lines = {},
        osc_title = nil,
        complete = false,
        error = truncate(normalized(tostring(message)), MAX_LINE_LENGTH),
    }
end

function M.job_id(bufnr)
    local ok, value = pcall(function()
        return vim.b[bufnr].terminal_job_id
    end)
    return ok and value or nil
end

vim.api.nvim_create_autocmd({ "TermOpen", "TermClose", "BufWipeout" }, {
    group = vim.api.nvim_create_augroup("sess-agent-liveness", { clear = true }),
    callback = function(event)
        exited_jobs[event.buf] = event.event == "TermClose" and M.job_id(event.buf) or nil
    end,
})

function M.job_exited(bufnr, job_id)
    return job_id ~= nil and exited_jobs[bufnr] == job_id
end

function M.job_alive(bufnr)
    local job_id = M.job_id(bufnr)
    if type(job_id) ~= "number" or job_id % 1 ~= 0 or job_id < 1 then
        return false
    end

    -- Older Neovim versions may forget the job before the next probe.
    if M.job_exited(bufnr, job_id) then
        return false
    end

    local ok, info = pcall(vim.fn.job_info, job_id)
    if ok then
        return type(info) == "table" and (info.status == "run" or info.status == "running")
    end
    -- Older Neovim versions have no job_info(). A forgotten job has no PID,
    -- even if its terminal buffer predates the TermClose autocmd.
    local pid_ok, pid = pcall(vim.fn.jobpid, job_id)
    return pid_ok and type(pid) == "number" and pid > 0
end

function M.name(bufnr)
    local ok, value = pcall(vim.api.nvim_buf_get_name, bufnr)
    if not ok or type(value) ~= "string" then
        return nil
    end
    return value:match("^term://.-//%d+:(.+)$")
end

function M.workload(bufnr, job_id)
    return require("sess.terminal.views").agent_workload(bufnr, job_id)
end

function M.tmux_client(pid, argv)
    return require("sess.terminal.tmux").client_pane(pid, argv)
end

function M.changedtick(bufnr)
    local ok, value = pcall(vim.api.nvim_buf_get_changedtick, bufnr)
    if not ok then
        return nil
    end

    -- Neovim consumes OSC title sequences before rendering buffer lines.
    -- A title-only update does not necessarily change the buffer revision.
    local title_ok, title = pcall(vim.api.nvim_buf_get_var, bufnr, "term_title")
    if title_ok and type(title) == "string" then
        title = clean_title(truncate(title, MAX_LINE_LENGTH))
        return value, title
    end
    return value
end

local function normalize_snapshot(bufnr, tick, live_title, raw_top, raw_recent)
    local title
    local function normalize_lines(lines, field)
        local result = {}
        for index, line in ipairs(lines) do
            if type(line) ~= "string" then
                return nil, "terminal snapshot " .. field .. "[" .. index .. "] must be a string"
            end
            result[index] = normalized(line, function(value)
                title = value
            end)
        end
        return result
    end

    local top, normalize_error = normalize_lines(raw_top, "top_lines")
    if not top then
        return failed_snapshot(bufnr, tick, normalize_error)
    end
    local recent
    if raw_top == raw_recent then
        recent = top
    else
        recent, normalize_error = normalize_lines(raw_recent, "recent_lines")
        if not recent then
            return failed_snapshot(bufnr, tick, normalize_error)
        end
    end
    local last = trim_trailing_blank(recent)
    local first_bottom = math.max(1, last - MAX_BOTTOM_LINES + 1)
    local bottom = non_empty_slice(recent, first_bottom, last, MAX_BOTTOM_LINES)

    local prompt_index, prompt_text
    for index = first_bottom, last do
        local line = recent[index]:gsub("^%s+", "")
        local marker
        if line:sub(1, #"❯") == "❯" then
            marker = "❯"
        elseif line:sub(1, #"›") == "›" then
            marker = "›"
        end
        if marker then
            prompt_index = index
            prompt_text = line:sub(#marker + 1):gsub("^%s+", "")
        end
    end

    local current_prompt = {}
    if prompt_index then
        if prompt_text ~= "" then
            current_prompt[#current_prompt + 1] = prompt_text
        end
        for index = prompt_index + 1, last do
            current_prompt[#current_prompt + 1] = recent[index]
        end
    end

    -- Regions overlap and each contributes to the observation's byte budget.
    -- Preserve the live regions first, then spend the remaining budget on history.
    local remaining = MAX_SNAPSHOT_LINE_BYTES
    for _, lines in ipairs({ bottom, current_prompt }) do
        for _, line in ipairs(lines) do
            remaining = remaining - #line
        end
    end
    local first_recent = #recent + 1
    while first_recent > 1 and #recent[first_recent - 1] <= remaining do
        first_recent = first_recent - 1
        remaining = remaining - #recent[first_recent]
    end
    local top_lines = {}
    for _, line in ipairs(non_empty_slice(top, 1, #top, MAX_TOP_LINES)) do
        if #line > remaining then
            break
        end
        top_lines[#top_lines + 1] = line
        remaining = remaining - #line
    end

    return {
        bufnr = bufnr,
        changedtick = tick,
        bottom_lines = bottom,
        recent_lines = { unpack(recent, first_recent) },
        current_prompt_lines = current_prompt,
        top_lines = top_lines,
        osc_title = live_title or title,
        complete = true,
        error = nil,
    }
end

---@param bufnr integer
---@return Sess.AgentScreen
function M.snapshot(bufnr)
    local tick, live_title = M.changedtick(bufnr)
    local ok, count = pcall(vim.api.nvim_buf_line_count, bufnr)
    if not ok then
        return failed_snapshot(bufnr, tick, count)
    end

    local function read(first, last)
        local read_ok, lines = pcall(vim.api.nvim_buf_get_lines, bufnr, first, last, false)
        if not read_ok then
            return nil, lines
        end
        if type(lines) ~= "table" then
            return nil, "terminal buffer lines must be a table"
        end
        return lines
    end

    local raw_recent, err = read(math.max(0, count - MAX_READ_LINES), count)
    if not raw_recent then
        return failed_snapshot(bufnr, tick, err)
    end
    local raw_top = raw_recent
    if count > MAX_READ_LINES then
        raw_top, err = read(0, MAX_TOP_LINES)
        if not raw_top then
            return failed_snapshot(bufnr, tick, err)
        end
    end
    return normalize_snapshot(bufnr, tick, live_title, raw_top, raw_recent)
end

local pane_samples = {}
local pane_revision = 0
local pane_completion_revision = 0

function M.pane_sample(pane, run, agent, fresh)
    local process = require("sess.agent.process_probe")
    local server_generation = process.generation(pane.server)
    local pane_generation = process.generation(pane.pid)
    local generation =
        table.concat({ server_generation or pane.server, pane_generation or pane.pid }, "|")
    -- Socket aliases can reach the same server. Only a verified server and
    -- pane generation can share status revisions across those aliases.
    local key = server_generation and pane_generation and (generation .. "|" .. pane.pane)
        or table.concat({ pane.flag, pane.endpoint, pane.pane, generation }, "|")
    local now = vim.uv.hrtime() / 1000000
    local sample = pane_samples[key]
    if
        not fresh
        and sample
        and not sample.capture_failed
        and sample.run == run
        and sample.agent == agent
        and now - sample.time < 250
        and (sample.title == pane.title or sample.request_title == pane.title)
    then
        return sample
    end

    local grid, title, status, name = require("sess.terminal.tmux").capture_live(pane)
    local foreground, verified_run = process.foreground_agent(pane.pid)
    if
        not grid
        or verified_run ~= run
        or foreground ~= agent
        or process.generation(pane.server) ~= server_generation
        or process.generation(pane.pid) ~= pane_generation
    then
        -- Retry capture on the next read while preserving the run's baseline.
        if sample then
            sample.capture_failed = true
        end
        return nil
    end
    local revision = sample and sample.revision
    if not sample or sample.grid ~= grid then
        pane_revision = pane_revision + 1
        revision = pane_revision
    end
    -- Keep only recent grids and cap the number of retained panes.
    local oldest, count
    count = 0
    for id, item in pairs(pane_samples) do
        if now - item.time > 60000 then
            pane_samples[id] = nil
        else
            count = count + 1
            if not oldest or item.time < pane_samples[oldest].time then
                oldest = id
            end
        end
    end
    if not pane_samples[key] and count >= 64 then
        pane_samples[oldest] = nil
    end
    local status_value, reason =
        require("sess.agent.program_status").tmux_status(status, name, foreground)
    local same_run = sample
        and run
        and sample.run == run
        and sample.agent == agent
        and server_generation
        and pane_generation
    local clears = same_run and sample.clears or 0
    local changed = same_run and sample.native ~= status_value
    if changed and sample.native and not status_value then
        clears = clears + 1
    end
    local trusted = status_value ~= nil and same_run and (changed or sample.trusted) or false
    local native_diagnostic
    if run then
        native_diagnostic = reason
        if not native_diagnostic and not trusted then
            native_diagnostic = "ignored inherited tmux program status"
        end
    end
    local completion
    if trusted and status_value == "done" then
        if changed then
            pane_completion_revision = pane_completion_revision + 1
            completion = { revision = pane_completion_revision, dismissed = false }
        else
            -- Reuse the occurrence across grid refreshes and socket aliases.
            -- An old reference can never dismiss the next completion.
            completion = sample.completion
        end
    end
    sample = {
        time = now,
        generation = generation,
        run = run,
        agent = agent,
        run_key = trusted and table.concat({ "tmux", key, run, agent }, "|") or nil,
        -- Screen evidence is independent of native program-status support.
        verified_generation = server_generation and pane_generation and generation or nil,
        grid = grid,
        title = title,
        request_title = pane.title,
        native = status_value,
        trusted = trusted,
        completion = completion,
        completion_revision = completion and completion.revision,
        native_diagnostic = native_diagnostic,
        clears = clears,
        revision = revision,
    }
    pane_samples[key] = sample
    return sample
end

function M.pane_snapshot(bufnr, sample)
    local lines = vim.split(sample.grid, "\n", { plain = true })
    local top = { unpack(lines, 1, math.min(#lines, MAX_TOP_LINES)) }
    local recent = { unpack(lines, math.max(1, #lines - MAX_READ_LINES + 1)) }
    return normalize_snapshot(bufnr, sample.revision, clean_title(sample.title), top, recent)
end

function M.lines(bufnr)
    local snapshot = M.snapshot(bufnr)
    if not snapshot.complete then
        return nil
    end
    return snapshot.bottom_lines
end

return M
