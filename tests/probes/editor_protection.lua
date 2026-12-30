-- Count protection work for closing otherwise ordinary splits.
local api = vim.api
local probe_dir = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
vim.opt.runtimepath:prepend(vim.fs.abspath(vim.env.SIDEBAR_PROBE_REPO or (probe_dir .. "/../..")))
vim.o.columns, vim.o.lines = 100, 26
local total = tonumber(vim.env.SIDEBAR_PROBE_PROTECTION_BUFFERS or "201")
local samples = tonumber(vim.env.SIDEBAR_PROBE_SAMPLES or "10")
local editor = require("sess.editor")
local list_bufs = api.nvim_list_bufs
for _ = #list_bufs() + 1, total do
    api.nvim_create_buf(true, false)
end
assert(#list_bufs() == total)

for _ = 1, samples do
    local keep = api.nvim_get_current_win()
    for _ = 1, 7 do
        vim.cmd.split()
    end
    assert(#api.nvim_tabpage_list_wins(0) == 8)
    local scans, visits = 0, 0
    api.nvim_list_bufs = function()
        local buffers = list_bufs()
        scans, visits = scans + 1, visits + #buffers
        return buffers
    end
    local started = vim.uv.hrtime()
    local called, ok, reason = pcall(editor.only_window, keep)
    local elapsed = (vim.uv.hrtime() - started) / 1e6
    api.nvim_list_bufs = list_bufs
    assert(called and ok, reason or ok)
    assert(#api.nvim_tabpage_list_wins(0) == 1 and api.nvim_get_current_win() == keep)
    assert(#list_bufs() == total)
    io.stdout:write(
        vim.json.encode({ buffers = total, scans = scans, visits = visits, ms = elapsed }) .. "\n"
    )
end
