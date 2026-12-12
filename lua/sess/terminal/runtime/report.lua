local uv = vim.uv
local function run()
    local script = debug.getinfo(1, "S").source:sub(2)
    vim.opt.runtimepath:prepend(vim.fs.dirname(script):match("^(.*)/lua/sess/terminal/runtime$"))
    local root = vim.env.SESS_AGENT_ROOT
    if not root or uv.fs_realpath(root) ~= root then
        return false, "the Sess store is unavailable"
    end
    local storage = require("sess.storage")
    local ready, err = storage.init(root)
    if not ready then
        return false, err
    end
    local reporter = require("sess.terminal.agent_report")
    if arg[1] == "watch" then
        return reporter.watch(
            arg[2],
            arg[3],
            { pid = tonumber(arg[4]), start = arg[5] },
            { pid = tonumber(arg[6]), start = arg[7] }
        )
    end
    if arg[1] == "finish" then
        return reporter.finish(vim.env.SESS_AGENT_SOCKET, arg[2], arg[3] == "shell")
    end
    local input = io.stdin:read(131073)
    if not input or #input > 131072 then
        return false, "missing or oversized provider report"
    end
    local ok, data = pcall(vim.json.decode, input)
    if not ok then
        return false, "invalid provider report JSON"
    end
    return reporter.report(arg[1], data)
end

local called, ok, err = pcall(run)
if not called or not ok or err then
    io.stderr:write("Sess agent recovery: ", tostring(called and err or ok), "\n")
end
if not called or not ok then
    vim.cmd("cquit 1")
end
