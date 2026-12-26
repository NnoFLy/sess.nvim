local state = require("sess.api.state")
local attention = require("sess.agent.attention").default
local scope = require("sess.lifecycle.operation_scope")
local agent_status = require("sess.ui.agent_status")
local display = require("sess.ui.display")
local tab_name = require("sess.tab_name")

local M = {}
local burst_ms = 250
local notices = {
    { status = "blocked", heading = "Agents need input", level = vim.log.levels.WARN },
    { status = "done", heading = "Agents finished", level = vim.log.levels.INFO },
}

local function safe_label(value)
    if type(value) ~= "string" then
        return nil
    end
    value = value:gsub("\27%][^\7\27]*\7", ""):gsub("\27%][^\27]*\27\\", "")
    value = value:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("%c", " ")
    value = vim.trim(value)
    return value ~= "" and display.truncate_end(value, 120) or nil
end

local function notice_label(agent, session, status)
    local parts =
        { safe_label(agent.name) or "Agent", safe_label(session.metadata.name) or "Session" }
    -- Only explicit tab names, never terminal titles, command lines or evidence.
    local target = agent.target or {}
    local win = target.winid
    if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == target.bufnr then
        local ok, name = pcall(
            vim.api.nvim_tabpage_get_var,
            vim.api.nvim_win_get_tabpage(win),
            tab_name.variable
        )
        parts[3] = ok and safe_label(name) or nil
    end
    parts[#parts + 1] = agent_status.label(status)
    return table.concat(parts, " · ")
end

-- A scheduler returns a cancellation function, or nil if it couldn't start.
local function schedule(delay, interval, callback)
    local handle = vim.uv.new_timer()
    if not handle then
        return nil
    end
    if not handle:start(delay, interval, vim.schedule_wrap(callback)) then
        handle:close()
        return nil
    end
    return function()
        handle:stop()
        handle:close()
    end
end

function M.setup(group, opts, start_timer)
    start_timer = start_timer or schedule
    local started, stopped = false, false
    local poll_timer, batch_timer, pending
    local latest, queued = {}, {}

    local function has_ui()
        return #vim.api.nvim_list_uis() > 0
    end

    local function clear_batch()
        if batch_timer then
            batch_timer.cancel()
            batch_timer = nil
        end
        queued = {}
    end

    local function reset()
        clear_batch()
        latest = {}
    end

    local function stop_polling()
        if poll_timer then
            poll_timer.cancel()
            poll_timer = nil
        end
        local request = pending
        pending = nil
        if request and request.cancel then
            pcall(request.cancel)
        end
        reset()
    end

    local function eligible(key, entry)
        local current = attention.query(key, entry.token)
        return current and current.notify and current.state == entry.status
    end

    local function deliver()
        local batch, attachment = queued, poll_timer
        clear_batch()
        for _, notice in ipairs(notices) do
            if poll_timer ~= attachment or stopped or not has_ui() or scope.is_busy() then
                return
            end
            local lines = {}
            for key, entry in pairs(batch) do
                if entry.status == notice.status and eligible(key, entry) then
                    lines[#lines + 1] = entry.label
                end
            end
            if #lines > 0 then
                table.sort(lines)
                local message = #lines == 1 and lines[1]
                    or notice.heading .. "\n- " .. table.concat(lines, "\n- ")
                pcall(vim.notify, message, notice.level, { title = "sess.nvim" })
            end
        end
    end

    local function collect(snapshot)
        -- Forget only runs the reducer itself has retired; partial snapshots
        -- and changes in which aliases are visible must not restart deduplication.
        for key in pairs(latest) do
            if not attention.query(key) then
                latest[key] = nil
            end
        end
        for key, entry in pairs(queued) do
            if not eligible(key, entry) then
                queued[key] = nil
            end
        end
        for _, session in ipairs(snapshot.sessions) do
            for _, agent in ipairs(snapshot.agents_by_id[session.id] or {}) do
                local key, token = agent.attention_key, agent.attention_token
                if type(key) == "string" and not agent.stale and not agent.probe_failed then
                    local previous = latest[key]
                    if not previous then
                        -- Seed each run the first time we can see it, even if a
                        -- partial startup/reconnect snapshot omitted all its views.
                        local current = attention.query(key)
                        if current then
                            latest[key] = current.attention_token or 0
                        end
                    elseif type(token) == "number" and token > previous then
                        local current = attention.query(key, token)
                        if current then
                            latest[key] = token
                            local status = current.state
                            if current.notify and opts[status] then
                                queued[key] = {
                                    token = token,
                                    status = status,
                                    label = notice_label(agent, session, status),
                                }
                            end
                        end
                    end
                end
            end
        end
        if next(queued) and not batch_timer then
            local batch = {}
            batch.cancel = start_timer(burst_ms, 0, function()
                if batch_timer == batch then
                    deliver()
                end
            end)
            if batch.cancel then
                batch_timer = batch
            else
                clear_batch()
            end
        end
    end

    local function poll()
        if stopped or pending or not has_ui() or scope.is_busy() then
            return
        end
        if #state.active() == 0 then
            reset()
            return
        end

        local active = require("sess.api.active")
        local request = {}
        pending = request
        local function finish()
            if pending == request then
                pending = nil
                request.finished = true
                return true
            end
        end
        local ok, cancel = pcall(active.snapshot_async, function(snapshot)
            if finish() and not stopped and has_ui() and not scope.is_busy() then
                collect(snapshot)
            end
        end, { marks = false, cache = false, on_error = finish })
        if ok then
            if pending == request then
                request.cancel = cancel
            elseif not request.finished and cancel then
                pcall(cancel)
            end
        else
            finish()
        end
    end

    local function update_polling()
        if not started or stopped then
            return
        end
        if not has_ui() then
            stop_polling()
        elseif not poll_timer then
            local timer = {}
            timer.cancel = start_timer(0, opts.refresh_interval, function()
                if poll_timer == timer then
                    poll()
                end
            end)
            if timer.cancel then
                poll_timer = timer
            end
        end
    end

    vim.api.nvim_create_autocmd({ "UIEnter", "UILeave" }, {
        group = group,
        callback = update_polling,
    })
    local function stop()
        stopped = true
        stop_polling()
    end
    vim.api.nvim_create_autocmd("VimLeavePre", { group = group, once = true, callback = stop })

    return function()
        started = true
        update_polling()
    end, stop
end

return M
