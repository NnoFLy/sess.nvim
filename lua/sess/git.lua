local log = require("sess.log")
local storage = require("sess.storage")

local M = {}

local summaries, probes = {}, {}

function M.read(cwd, done)
    local env = vim.fn.environ()
    for name in pairs(env) do
        if name:match("^GIT_") then
            env[name] = nil
        end
    end
    env.GIT_NO_LAZY_FETCH = "1"
    env.GIT_ALLOW_PROTOCOL = ""
    -- Git runs from the session directory. Resolve its executable without
    -- interpreting relative PATH entries against that directory.
    local path, executable = {}, nil
    for directory in (env.PATH or ""):gmatch("[^:]+") do
        if directory:sub(1, 1) == "/" then
            path[#path + 1] = directory
            local candidate = vim.fs.joinpath(directory, "git")
            if not executable and vim.fn.executable(candidate) == 1 then
                executable = candidate
            end
        end
    end
    env.PATH = table.concat(path, ":")
    if not executable then
        vim.schedule(function()
            done(nil)
        end)
        return
    end

    local status = { staged = 0, unstaged = 0, untracked = 0 }
    local remainder = ""
    local skip_source, failed, cancelled
    local function stdout(err, data)
        if err then
            failed = true
        end
        if not data or cancelled then
            return
        end
        local buffer = remainder .. data
        local start = 1
        while true do
            local stop = buffer:find("\0", start, true)
            if not stop then
                remainder = buffer:sub(start)
                return
            end
            local record = buffer:sub(start, stop - 1)
            start = stop + 1
            local kind = record:sub(1, 1)
            if skip_source then
                skip_source = false
            elseif kind == "#" then
                local branch = record:match("^# branch%.head ([^%c]+)$")
                if branch then
                    status.branch = branch == "(detached)" and "detached HEAD" or branch
                end
                local ahead = record:match("^# branch%.ab %+(%d+) %-%d+$")
                if ahead then
                    status.ahead = tonumber(ahead)
                end
            elseif kind == "?" then
                status.untracked = status.untracked + 1
            elseif kind == "u" then
                status.unstaged = status.unstaged + 1
            elseif kind == "1" or kind == "2" then
                skip_source = kind == "2"
                if record:sub(3, 3) ~= "." then
                    status.staged = status.staged + 1
                end
                if record:sub(4, 4) ~= "." then
                    status.unstaged = status.unstaged + 1
                end
            end
        end
    end
    local on_exit = vim.schedule_wrap(function(result)
        if not cancelled then
            local complete = result.code == 0 and not failed and remainder == "" and not skip_source
            done(complete and status.branch and status or nil)
        end
    end)
    -- Skip optional index writes, configured FSMonitor hooks and scanning inside
    -- submodules. NUL-delimited records keep paths out of status interpretation.
    local command = {
        executable,
        "--no-optional-locks",
        "-c",
        "core.fsmonitor=false",
        "status",
        "--porcelain=v2",
        "--branch",
        "--ahead-behind",
        "--renames",
        "-z",
        "--untracked-files=all",
        "--ignore-submodules=dirty",
    }
    local options = {
        cwd = cwd,
        env = env,
        clear_env = true,
        timeout = 3000,
        stdout = stdout,
        stderr = false,
    }
    local ok, process = pcall(vim.system, command, options, on_exit)
    if not ok then
        on_exit({ code = -1 })
    end
    return function()
        cancelled = true
        if ok then
            pcall(process.kill, process, 15)
        end
    end
end

function M.saved(session)
    local id, cwd = session.id, session.metadata.cwd
    local cached = summaries[id]
    if not cached or cached.cwd ~= cwd then
        local status, err = storage.read_git_status(id, cwd)
        if err then
            log.record("sidebar Git status: " .. err)
        end
        cached = { cwd = cwd, status = status }
        summaries[id] = cached
    end
    return cached.status
end

function M.forget(id)
    local probe = probes[id]
    probes[id], summaries[id] = nil, nil
    if probe and probe.cancel then
        probe.cancel()
    end
end

function M.clear_cache()
    summaries = {}
end

-- Live requests coalesce behind a running probe and recheck sidebar ownership
-- before starting or publishing a result.
function M.refresh(session, on_change, is_current)
    local id, cwd = session.id, session.metadata.cwd
    local pending = probes[id]
    if is_current and not is_current() then
        return
    end
    if is_current and pending and pending.cwd == cwd then
        pending.follow_up = function()
            M.refresh(session, on_change, is_current)
        end
        return
    end
    if pending or not is_current then
        M.forget(id)
    end
    local identity, err = storage.session_identity(id)
    if not identity then
        log.record("sidebar Git status: " .. err)
        return
    end
    local probe = { cwd = cwd }
    probes[id] = probe
    local function is_latest()
        return probes[id] == probe and vim.v.exiting == vim.NIL
    end
    local function finish(status)
        if not is_latest() then
            return
        end
        probes[id] = nil
        if status and (not is_current or is_current()) then
            local previous = M.saved(session)
            local written, write_err, record = storage.write_git_status(id, cwd, identity, status)
            if write_err then
                log.record("sidebar Git status: " .. write_err)
            end
            if written then
                summaries[id] = { cwd = cwd, status = record }
                if not vim.deep_equal(previous, record) then
                    on_change()
                end
            end
        end
        if probe.follow_up then
            probe.follow_up()
        end
    end
    vim.schedule(function()
        if not is_latest() then
            return
        end
        if is_current and not is_current() then
            finish(nil)
            return
        end
        probe.cancel = M.read(cwd, finish)
    end)
end

return M
