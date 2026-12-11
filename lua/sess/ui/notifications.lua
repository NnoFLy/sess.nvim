local active = require("sess.api.active")
local scope = require("sess.lifecycle.operation_scope")
local state = require("sess.api.state")

local M = {}

local known_statuses = { idle = true, working = true, done = true, blocked = true }
local notices = {
    {
        status = "blocked",
        action = "needs input",
        heading = "Agents need input",
        level = vim.log.levels.WARN,
    },
    {
        status = "done",
        action = "finished",
        heading = "Agents finished",
        level = vim.log.levels.INFO,
    },
}

local function display_name(value)
    return (value:gsub("%c", " "))
end

local function notice_text(notice, entries)
    if #entries == 1 then
        local entry = entries[1]
        return string.format("%s %s in %s", entry.agent, notice.action, entry.session)
    end

    local lines = { notice.heading }
    for _, entry in ipairs(entries) do
        lines[#lines + 1] = string.format("- %s (%s)", entry.agent, entry.session)
    end
    return table.concat(lines, "\n")
end

local function collect(snapshot, previous, opts)
    local current, entries_by_status = {}, { blocked = {}, done = {} }
    for _, session in ipairs(snapshot.sessions) do
        local known = previous[session.id] or {}
        local observed = snapshot.agent_membership_uncertain_by_id[session.id]
                and vim.tbl_extend("force", {}, known)
            or {}
        current[session.id] = observed
        for _, agent in ipairs(snapshot.agents_by_id[session.id] or {}) do
            local target = type(agent) == "table" and agent.target
            if
                type(target) == "table"
                and type(target.bufnr) == "number"
                and type(agent.id) == "string"
                and type(agent.name) == "string"
            then
                local last = known[agent.id]
                if
                    last
                    and (
                        last.bufnr ~= target.bufnr
                        or last.name ~= agent.name
                        or last.epoch ~= agent.status_epoch
                    )
                then
                    last = nil
                end
                local status = agent.status
                if
                    known_statuses[status]
                    and not agent.stale
                    and not agent.probe_failed
                    and not (agent.source == "fallback" and agent.authority == "none")
                then
                    observed[agent.id] = {
                        bufnr = target.bufnr,
                        name = agent.name,
                        status = status,
                        epoch = agent.status_epoch,
                    }
                    local entries = entries_by_status[status]
                    if last and last.status ~= status and entries and opts[status] then
                        entries[#entries + 1] = {
                            agent = display_name(agent.name),
                            session = display_name(session.metadata.name),
                        }
                    end
                else
                    observed[agent.id] = last
                end
            end
        end
    end
    return current, entries_by_status
end

function M.setup(group, opts)
    local started, stopped = false, false
    local timer, pending
    local previous = {}

    local function has_ui()
        return #vim.api.nvim_list_uis() > 0
    end

    local function stop_polling()
        if timer then
            timer:stop()
            timer:close()
            timer = nil
        end
        local request = pending
        pending = nil
        if request and request.cancel then
            request.cancel()
        end
    end

    local function poll()
        if stopped or pending or not has_ui() or scope.is_busy() then
            return
        end
        if #state.active() == 0 then
            previous = {}
            return
        end

        local request = {}
        pending = request
        local function finish()
            if pending == request then
                pending = nil
            end
        end
        local ok, cancel = pcall(active.snapshot_async, function(snapshot)
            if pending ~= request then
                return
            end
            if not stopped and has_ui() and not scope.is_busy() then
                local entries_by_status
                previous, entries_by_status = collect(snapshot, previous, opts)
                for _, notice in ipairs(notices) do
                    if pending ~= request or not has_ui() then
                        break
                    end
                    local entries = entries_by_status[notice.status]
                    if #entries > 0 then
                        pcall(
                            vim.notify,
                            notice_text(notice, entries),
                            notice.level,
                            { title = "sess.nvim" }
                        )
                    end
                end
            end
            finish()
        end, { marks = false, cache = false, include_status_epoch = true, on_error = finish })
        if ok then
            request.cancel = cancel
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
        elseif not timer then
            local handle = vim.uv.new_timer()
            if handle then
                timer = handle
                local ok = handle:start(
                    0,
                    opts.refresh_interval,
                    vim.schedule_wrap(function()
                        if timer == handle then
                            poll()
                        end
                    end)
                )
                if not ok then
                    stop_polling()
                end
            end
        end
    end

    vim.api.nvim_create_autocmd({ "UIEnter", "UILeave" }, {
        group = group,
        callback = vim.schedule_wrap(update_polling),
    })
    local function stop()
        stopped = true
        stop_polling()
    end

    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = group,
        once = true,
        callback = stop,
    })

    return function()
        started = true
        update_polling()
    end, stop
end

return M
