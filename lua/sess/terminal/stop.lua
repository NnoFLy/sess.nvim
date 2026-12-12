local linux = require("sess.terminal.linux")
local tmux = require("sess.terminal.tmux")

local M = {}
local uv = vim.uv
local signals = uv.constants
local ESRCH, ENOSYS = 3, 38

local function pidfds()
    if uv.os_uname().sysname ~= "Linux" then
        return nil, "safe persistent terminal Stop requires Linux pidfds"
    end
    local ok, api = pcall(function()
        local ffi = require("ffi")
        ffi.cdef([[
            int pidfd_open(int pid, unsigned int flags);
            int pidfd_send_signal(int pidfd, int sig, void *info, unsigned int flags);
        ]])
        return { open = ffi.C.pidfd_open, send = ffi.C.pidfd_send_signal, errno = ffi.errno }
    end)
    if not ok then
        return nil, "safe persistent terminal Stop requires pidfd support in the system C library"
    end
    return api
end

local function open(api, entry)
    local fd = api.open(entry.pid, 0)
    if fd < 0 then
        local err = api.errno()
        if err == ENOSYS then
            return nil, "safe persistent terminal Stop requires pidfd support in the Linux kernel"
        end
        return nil,
            err ~= ESRCH and ("cannot open a process descriptor (errno " .. err .. ")") or nil
    end
    local actual, err = linux.process(entry.pid)
    if not actual or actual.start ~= entry.start or actual.session ~= entry.session then
        uv.fs_close(fd)
        return nil, err
    end
    return fd
end

local function signal(api, fd, number)
    if api.send(fd, number, nil, 0) == 0 then
        return true, nil, true
    end
    local err = api.errno()
    if err == ESRCH then
        return true, nil, false
    end
    return false, "cannot signal terminal process (errno " .. err .. ")"
end

local function same_leader(expected)
    local actual, err = linux.process(expected.pid)
    if not actual or actual.start ~= expected.start then
        return false, err
    end
    if actual.parent ~= expected.parent or actual.session ~= expected.session then
        return false, "the pane leader no longer belongs to the managed tmux server"
    end
    return true
end

function M.run(expected)
    local actual, err = tmux.resolve(expected)
    if not actual then
        return false, err
    end
    if not actual.running then
        return true, nil, false
    end

    local api, api_err = pidfds()
    if not api then
        return false, api_err
    end
    local leader, leader_err = linux.process(actual.pid)
    if not leader or leader.session ~= leader.pid or leader.parent ~= actual.server then
        return false, leader_err or "cannot establish the tmux workload process identity"
    end
    local fd, open_err = open(api, leader)
    if not fd then
        return false, open_err or "terminal workload process changed before Stop"
    end

    local jobs, sent = {}, false
    local called, ok, reason = pcall(function()
        local collected, collect_err = linux.scan_jobs(leader, function(entry)
            local job, job_err = open(api, entry)
            if job then
                jobs[#jobs + 1] = { fd = job, entry = entry }
            end
            return not job_err, job_err
        end)
        if not collected then
            return false, collect_err
        end
        local verified, verify_err = tmux.resolve(actual)
        if not verified or not verified.running then
            return verified ~= nil, verify_err
        end
        local current, identity_err = same_leader(leader)
        if not current then
            return false, identity_err or "terminal workload process changed before Stop"
        end

        if verified.interactive and not verified.agent_terminal and not verified.legacy then
            -- Explicit Stop and unload keep the result even for a disposable shell.
            local retained, retain_err = tmux.retain_on_exit(verified)
            if not retained then
                return false, retain_err
            end
        end

        -- Pin jobs while the pane leader establishes session ownership. Signal
        -- the leader first so a supervising shell cannot replace killed jobs.
        local stopped, stop_err, leader_signalled = signal(api, fd, signals.SIGKILL)
        if not stopped then
            return false, stop_err
        end
        sent = leader_signalled
        local job_error
        for _, job in ipairs(jobs) do
            local entry, read_err = linux.process(job.entry.pid)
            job_error = job_error or read_err
            if entry and entry.start == job.entry.start and entry.session == leader.pid then
                local killed, kill_err, job_signalled = signal(api, job.fd, signals.SIGKILL)
                sent = sent or job_signalled
                if not killed then
                    job_error = job_error or kill_err
                end
            end
        end
        return not job_error, job_error
    end)
    uv.fs_close(fd)
    for _, job in ipairs(jobs) do
        uv.fs_close(job.fd)
    end
    if not called or not ok then
        local failure = called and reason or tostring(ok)
        return false, (sent and "Stop signals sent; " or "") .. failure
    end

    local status_err
    local complete = vim.wait(750, function()
        local status
        status, status_err = tmux.resolve(actual)
        if not status or status.running then
            return false
        end
        if sent then
            -- A process could have forked during Stop. Report it rather than
            -- guessing ownership after the original session leader is gone.
            local drained
            drained, status_err = linux.scan_jobs(leader, function()
                return false, "processes remain in the workload's numeric session"
            end)
            return drained
        end
        return true
    end, 25)
    if not complete then
        return false,
            "Stop was sent but terminal completion could not be verified: "
                .. (status_err or "timed out")
    end
    return true, nil, sent
end

return M
