local M = {}
local uv = vim.uv

function M.process(pid)
    local file, err, code = uv.fs_open("/proc/" .. pid .. "/stat", "r", 0)
    if not file then
        return nil, code ~= "ENOENT" and code ~= "ESRCH" and err or nil
    end
    local raw, read_err, read_code = uv.fs_read(file, 8192, 0)
    uv.fs_close(file)
    if not raw then
        return nil, read_code ~= "ESRCH" and read_err or nil
    end
    local command, fields = raw:match("^%d+ %((.+)%) (.+)$")
    fields = fields and vim.split(fields, " ", { plain = true, trimempty = true })
    if not fields or not fields[20] then
        return nil, "cannot read the identity of process " .. pid
    end
    return {
        pid = pid,
        command = command,
        state = fields[1],
        parent = tonumber(fields[2]),
        group = tonumber(fields[3]),
        tty = tonumber(fields[5]),
        foreground = tonumber(fields[6]),
        session = tonumber(fields[4]),
        start = fields[20],
    }
end

function M.scan_jobs(leader, visit)
    local scan, scan_err = uv.fs_scandir("/proc")
    if not scan then
        return false, scan_err
    end
    while true do
        local name = uv.fs_scandir_next(scan)
        if not name then
            return true
        end
        local pid = tonumber(name)
        if pid and pid ~= leader.pid then
            local entry, err = M.process(pid)
            if err then
                return false, err
            end
            if
                entry
                and entry.session == leader.pid
                and entry.state ~= "Z"
                and entry.state ~= "X"
            then
                local ok, visit_err = visit(entry)
                if not ok then
                    return false, visit_err
                end
            end
        end
    end
end

return M
