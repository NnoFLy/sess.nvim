if vim.fn.exists("##TermRequest") == 0 then
    return
end

fixture.setup()
local directory = assert(package.loaded["sess.terminal.direct_directory"])
local views = require("sess.terminal.views")
local opts = require("sess.api.opts")
assert(not opts.terminal_follow_cwd_enabled())

local requests, refreshes = {}, {}
vim.api.nvim_create_autocmd("TermRequest", {
    callback = function(event)
        requests[event.buf] = (requests[event.buf] or 0) + 1
    end,
})
vim.api.nvim_create_autocmd("User", {
    pattern = "SessDirectTerminalDirectoryChanged",
    callback = function(event)
        local buf = event.data.buf
        refreshes[buf] = (refreshes[buf] or 0) + 1
    end,
})

local function terminal()
    local buf = vim.api.nvim_create_buf(true, false)
    local job = vim.api.nvim_buf_call(buf, function()
        return vim.fn.jobstart({
            "sh",
            "-c",
            [[while IFS= read -r uri; do
                case "$uri" in
                    st:*) printf '\033]7;%s\033\\' "${uri#st:}" ;;
                    *) printf '\033]7;%s\007' "$uri" ;;
                esac
            done]],
        }, { term = true })
    end)
    assert(job > 0)
    return buf, job
end

local function report(buf, job, uri, expected)
    local before = requests[buf] or 0
    vim.api.nvim_chan_send(job, uri .. "\n")
    assert(
        vim.wait(2000, function()
            return (requests[buf] or 0) > before
        end),
        "missing TermRequest for " .. uri
    )
    fixture.equal(expected, directory.get(buf))
end

local cwd = fixture.directory("global")
local tab_cwd = fixture.directory("tab")
local window_cwd = fixture.directory("window")
vim.cmd.cd(cwd)
vim.cmd.tcd(tab_cwd)
vim.cmd.lcd(window_cwd)
local cwd_scopes = function()
    return { vim.fn.getcwd(-1), vim.fn.getcwd(-1, 0), vim.fn.getcwd() }
end
local before_cwd = cwd_scopes()

local first, first_job = terminal()
local second, second_job = terminal()
fixture.equal(nil, directory.get(first))
fixture.equal(nil, directory.get(second))

report(
    first,
    first_job,
    "file:///not-required-to-exist/a%20b%3F%23%25",
    "/not-required-to-exist/a b?#%"
)
assert(vim.wait(2000, function()
    return refreshes[first] == 1
end))
local first_path = directory.get(first)
report(first, first_job, "file:///not-required-to-exist/a%20b%3F%23%25", first_path)

local old_is_managed = views.is_managed
views.is_managed = function(buf)
    return buf == second or old_is_managed(buf)
end
report(second, second_job, "file:///managed-view", nil)
views.is_managed = old_is_managed
fixture.equal(nil, directory.get(second))
report(second, second_job, "st:file://LOCALHOST/another%20directory", "/another directory")
assert(vim.wait(2000, function()
    return refreshes[second] == 1
end))
fixture.equal(first_path, directory.get(first))

for _, uri in ipairs({
    "file://remote.invalid/path",
    "file://localhost:123/path",
    "file://user@localhost/path",
    "file://localhost",
    "file:///%GG",
    "file:///%a",
    "file:///%",
    "file:///a b",
    "file:///path?query",
    "file:///path#fragment",
    "file:///path%00",
    "file:///path%1F",
    "file:///path%7F",
    "file:///path%C2%85",
    "file:relative/path",
    "file:///path\\with-backslash",
}) do
    report(first, first_job, uri, first_path)
end
vim.wait(30, function()
    return refreshes[first] ~= 1
end)
fixture.equal(1, refreshes[first])
fixture.equal(first_path, directory.get(first))
fixture.equal(before_cwd, cwd_scopes())

local hostname = assert(vim.uv.os_gethostname())
report(first, first_job, "FILE://" .. hostname:upper() .. "/new-directory", "/new-directory")
assert(vim.wait(2000, function()
    return refreshes[first] == 2
end))

-- A changed terminal identity must invalidate the old path, not just hide it.
vim.b[first].terminal_job_id = second_job
fixture.equal(nil, directory.get(first))
vim.b[first].terminal_job_id = first_job
fixture.equal(nil, directory.get(first))
report(first, first_job, "file:///after-identity-check", "/after-identity-check")
assert(vim.wait(2000, function()
    return refreshes[first] > 2
end))

local first_refreshes = refreshes[first]
vim.api.nvim_buf_delete(first, { force = true })
assert(vim.wait(2000, function()
    return refreshes[first] > first_refreshes
end))
fixture.equal(nil, directory.get(first))
fixture.equal("/another directory", directory.get(second))

local second_refreshes = refreshes[second]
assert(vim.fn.jobstop(second_job) == 1)
assert(vim.wait(2000, function()
    return refreshes[second] > second_refreshes
end))
fixture.equal(nil, directory.get(second))
fixture.equal(before_cwd, cwd_scopes())
