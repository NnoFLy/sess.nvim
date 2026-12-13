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
    return require("sess.terminal.agent_report").finish(
        vim.env.SESS_AGENT_SOCKET,
        arg[2],
        arg[3] == "shell"
    )
end

local called, ok, err = pcall(run)
if not called or not ok or err then
    io.stderr:write("Sess agent recovery: ", tostring(called and err or ok), "\n")
end
if not called or not ok then
    vim.cmd("cquit 1")
end
