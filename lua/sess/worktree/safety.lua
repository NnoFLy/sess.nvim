local api = require("sess.api")
local linux = require("sess.terminal.linux")
local path = require("sess.path")
local state = require("sess.state")
local storage = require("sess.storage")
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")
local uv = vim.uv

local M = {}

local function below(candidate, root)
    return candidate == root or vim.startswith(candidate, root .. "/")
end

-- Resolve even a not-yet-written buffer through the nearest existing ancestor.
-- A dangling link or unreadable ancestor is uncertainty, not a clean result.
local function physical(value)
    local real = uv.fs_realpath(value)
    if real then
        return real
    end
    local entry, _, code = uv.fs_lstat(value)
    local parent = vim.fs.dirname(value)
    if entry or code ~= "ENOENT" or parent == value then
        return nil
    end
    local resolved = physical(parent)
    return resolved and vim.fs.joinpath(resolved, vim.fs.basename(value))
end

local function fail(message)
    error(message, 0)
end

local function resource_inspector(root, registered_path)
    return function(value, resource, on_use)
        if value == nil then
            return
        end
        local lexical = path.normalize_absolute(value)
        if not lexical then
            fail("cannot verify the path of " .. resource)
        end
        local uses_worktree = below(lexical, root) or below(lexical, registered_path)
        if not uses_worktree then
            local real = physical(value)
            if not real then
                fail("cannot verify the path of " .. resource .. ": " .. value)
            end
            uses_worktree = below(real, root)
        end
        if not uses_worktree then
            return
        elseif on_use then
            on_use()
        else
            fail(resource .. " uses the worktree: " .. value)
        end
    end
end

local function terminal_identity(buf, name)
    local managed = views.is_managed(buf)
    local job = vim.b[buf].terminal_job_id
    if not managed and (type(job) ~= "number" or job <= 0 or name == "") then
        fail("cannot verify terminal " .. buf)
    end
    return { job = job, name = name, managed = managed }
end

-- Keep this pass free of event-pumping waits so it can run just before Git starts.
local function check_editor(inspect, approved_buffers, verified)
    local terminals = {}
    local clean_buffers = {}
    inspect(storage.root(), "session store")
    local current = api.state.current()
    if current then
        inspect(current.metadata.cwd, "current session")
    end
    for _, session in ipairs(api.state.active()) do
        inspect(session.metadata.cwd, "active session " .. session.metadata.name)
    end
    inspect(state.get_workspace_anchor(), "current workspace")
    for _, view in pairs(state.get_views()) do
        inspect(view.cwd, "parked session")
        for _, tab in ipairs(view.tabs or {}) do
            inspect(tab.cwd, "parked tab")
            for _, win in pairs(tab.windows or {}) do
                inspect(win.cwd, "parked window")
            end
            for _, float in ipairs(tab.floats or {}) do
                inspect(float.saved.cwd, "parked floating window")
            end
        end
    end
    inspect(vim.fn.getcwd(-1, -1), "editor working directory")
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
        local tabnr = vim.api.nvim_tabpage_get_number(tab)
        inspect(vim.fn.getcwd(-1, tabnr), "tab working directory")
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
            local _, winnr = unpack(vim.fn.win_id2tabwin(win))
            inspect(vim.fn.getcwd(winnr, tabnr), "window working directory")
        end
    end

    local agent_buffers = {}
    for _, owner in ipairs(state.get_agent_owners()) do
        for _, agent in pairs(state.get_agents(owner)) do
            local buf = agent.target and agent.target.bufnr
            if buf and vim.api.nvim_buf_is_valid(buf) then
                agent_buffers[buf] = true
            end
        end
    end

    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        local name = vim.api.nvim_buf_get_name(buf)
        local buftype = vim.bo[buf].buftype
        if buftype == "terminal" then
            if verified then
                terminals[buf] = terminal_identity(buf, name)
            end
        elseif buftype ~= "nofile" then
            local resource = "buffer " .. buf
            if buftype == "" and path.is_absolute(name) then
                inspect(name, resource, function()
                    if vim.bo[buf].modified then
                        fail("modified " .. resource .. " uses the worktree: " .. name)
                    end
                    if agent_buffers[buf] then
                        fail("registered agent " .. resource .. " uses the worktree: " .. name)
                    end
                    if approved_buffers and approved_buffers[buf] ~= name then
                        fail(resource .. " uses the worktree and was not confirmed: " .. name)
                    end
                    clean_buffers[buf] = name
                end)
            else
                local file = path.is_absolute(name) and name or name:match("^[%w+.-]+://(/.*)$")
                inspect(file, resource)
            end
        end
    end

    if verified and not vim.deep_equal(terminals, verified) then
        fail("terminal buffers changed; retry removal")
    end
    return clean_buffers
end

local function check_resources(inspect, approved_buffers)
    local clean_buffers = check_editor(inspect, approved_buffers)

    local function inspect_process(entry, resource)
        local proc = "/proc/" .. entry.pid
        local exe = uv.fs_readlink(proc .. "/exe")
        if not exe or vim.fs.basename(exe):gsub(" %(deleted%)$", "") == "tmux" then
            fail("cannot verify external terminal workload: " .. resource)
        end
        inspect(exe:gsub(" %(deleted%)$", ""), resource .. " executable")
        local cwd, err = uv.fs_readlink(proc .. "/cwd")
        if not cwd then
            fail("cannot inspect " .. resource .. " working directory: " .. tostring(err))
        end
        inspect(cwd, resource .. " working directory")
        local fd, fd_err = uv.fs_scandir(proc .. "/fd")
        if not fd then
            fail("cannot inspect " .. resource .. " files: " .. tostring(fd_err))
        end
        while true do
            local name = uv.fs_scandir_next(fd)
            if not name then
                break
            end
            local value, detail, code = uv.fs_readlink(proc .. "/fd/" .. name)
            if value and path.is_absolute(value) then
                inspect(value:gsub(" %(deleted%)$", ""), resource .. " open file")
            elseif not value and code ~= "ENOENT" then
                fail("cannot inspect " .. resource .. " file: " .. tostring(detail))
            end
        end
        local fresh = linux.process(entry.pid)
        if not fresh or fresh.start ~= entry.start then
            fail(resource .. " process changed; retry removal")
        end
    end

    local function inspect_job(pid, resource)
        local entry, err = pid and linux.process(pid)
        if not entry or entry.session ~= pid then
            fail(
                "cannot establish the process scope for "
                    .. resource
                    .. ": "
                    .. tostring(err or "unknown")
            )
        end
        inspect_process(entry, resource)
        local ok, detail = linux.scan_jobs(entry, function(child)
            inspect_process(child, resource)
            return true
        end)
        if not ok then
            fail("cannot inspect " .. resource .. ": " .. tostring(detail))
        end
    end

    local terminals = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[buf].buftype == "terminal" then
            local identity = terminal_identity(buf, vim.api.nvim_buf_get_name(buf))
            if not identity.managed then
                local job = identity.job
                local status = vim.fn.jobwait({ job }, 0)[1]
                if status == -1 then
                    local cwd = identity.name:match("^term://(.*)//%d+:")
                    if not cwd then
                        fail("cannot determine where terminal " .. buf .. " was started")
                    end
                    local resource = "terminal " .. buf
                    inspect(cwd, resource .. " launch directory")
                    local pid = vim.fn.jobpid(job)
                    inspect_job(pid, resource)
                    if vim.b[buf].terminal_job_id ~= job or vim.fn.jobwait({ job }, 0)[1] ~= -1 then
                        fail(resource .. " changed; retry removal")
                    end
                elseif not status or status < 0 then
                    fail("cannot verify whether terminal " .. buf .. " is still running")
                end
            end
            terminals[buf] = identity
        end
    end

    local panes, err, diagnostics = tmux.discover()
    if not panes or #(diagnostics or {}) > 0 then
        fail("cannot inspect managed terminals: " .. tostring(err or diagnostics[1]))
    end
    for _, pane in ipairs(panes) do
        if pane.running then
            local resource = "persistent terminal " .. pane.id
            local live, detail = tmux.resolve(pane)
            if not live or not live.running or not live.cwd or not pane.start_cwd then
                fail(
                    "cannot verify " .. resource .. ": " .. tostring(detail or "unknown directory")
                )
            end
            inspect(pane.start_cwd, resource .. " launch directory")
            inspect(live.cwd, resource .. " working directory")
            inspect_job(live.pid, resource)
        end
    end

    local owners = state.get_agent_owners()
    if #owners > 0 then
        local ok, detail, sessions = api.session.list()
        if not ok then
            fail("cannot verify registered agents: " .. tostring(detail))
        end
        local by_id = {}
        for _, session in ipairs(sessions) do
            by_id[session.id] = session.metadata.cwd
        end
        for _, id in ipairs(owners) do
            if not by_id[id] then
                fail("cannot verify the session of a registered agent: " .. id)
            end
            inspect(by_id[id], "registered agent's session")
        end
    end
    return clean_buffers, terminals
end

local function check(row, approved_buffers, scan, verified)
    local root = uv.fs_realpath(row.path)
    local registered_path = path.normalize_absolute(row.path)
    if not root or not registered_path then
        return nil, "cannot inspect the worktree directory: " .. row.path
    end
    local ok, result, terminals =
        pcall(scan, resource_inspector(root, registered_path), approved_buffers, verified)
    if not ok then
        return nil, tostring(result)
    end
    return true, nil, result, terminals
end

function M.check(row, approved_buffers)
    return check(row, approved_buffers, check_resources)
end

function M.check_editor(row, approved_buffers, verified)
    return check(row, approved_buffers, check_editor, verified or {})
end

return M
