local linux = require("sess.terminal.linux")

local M = {}
local shells = {
    ash = true,
    bash = true,
    csh = true,
    dash = true,
    elvish = true,
    fish = true,
    ksh = true,
    mksh = true,
    nu = true,
    pwsh = true,
    sh = true,
    tcsh = true,
    yash = true,
    zsh = true,
}

function M.is_shell(command)
    return shells[command] == true
end

local prompt_flags = {
    ["-i"] = true,
    ["-l"] = true,
    ["-il"] = true,
    ["-li"] = true,
    ["--interactive"] = true,
    ["--login"] = true,
    ["--noprofile"] = true,
    ["--norc"] = true,
}

local function idle_shell(pid, known_interactive)
    if type(pid) ~= "number" or pid <= 0 then
        return nil
    end
    local process = linux.process(pid)
    if not process then
        return nil
    end
    if
        not process.tty
        or process.tty == 0
        or not process.foreground
        or process.foreground <= 0
        or process.foreground ~= process.group
    then
        return false
    end
    local exe = vim.uv.fs_readlink("/proc/" .. pid .. "/exe")
    if not exe then
        return nil
    end
    if not M.is_shell(vim.fs.basename(exe)) then
        return false
    end
    if known_interactive then
        return true
    end
    -- A shell may be executing a script or -c string in its own group.
    -- Only infer idle when argv is consistent with launching a prompt.
    local info = require("sess.agent.process_probe").process(pid)
    if not info or type(info.cmdline) ~= "table" or info.cmdline_diagnostic then
        return nil
    end
    for index = 2, #info.cmdline do
        if not prompt_flags[info.cmdline[index]] then
            return false
        end
    end
    return #info.cmdline > 0
end

local function builtin_pid(entry)
    if type(entry.job) == "number" then
        local ok, pid = pcall(vim.fn.jobpid, entry.job)
        return ok and type(pid) == "number" and pid > 0 and pid or nil
    end
end

function M.process_name(entry)
    local record = entry.terminal or {}
    if record.running then
        local pid = entry.kind == "persistent" and record.pid or builtin_pid(entry)
        local leader = type(pid) == "number" and pid > 0 and linux.process(pid)
        if leader and leader.foreground and leader.foreground > 0 then
            local foreground = leader.foreground == leader.group and leader
                or linux.process(leader.foreground)
            if
                foreground
                and foreground.tty == leader.tty
                and foreground.session == leader.session
            then
                return foreground.command
            end
        end
    end
    if entry.kind == "builtin" and type(entry.name) == "string" then
        local executable = entry.name:match("^term://.-//%d+:([%w_./+-]+)")
        return executable and vim.fs.basename(executable)
    end
    return record.command
end

--- Display-only hint. An idle shell is still a live terminal workload.
function M.is_idle(entry)
    local record = entry.terminal
    if not record or record.running ~= true then
        return false
    end
    if entry.kind == "persistent" and record.interactive then
        local idle = idle_shell(record.pid, true)
        if idle ~= nil then
            return idle
        end
        -- tmux also reports the foreground command without Linux /proc.
        return M.is_shell(record.command)
    elseif entry.kind == "builtin" then
        return idle_shell(builtin_pid(entry)) == true
    end
    return false
end

return M
