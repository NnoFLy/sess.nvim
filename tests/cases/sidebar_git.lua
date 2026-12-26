local git = require("sess.git")
local repo = fixture.directory("repo")
local subdir = fixture.directory("repo/subdir")
local plain = fixture.directory("plain")

local function command(...)
    local result = vim.system(vim.list_extend({ "git" }, { ... }), {
        cwd = repo,
        text = true,
    }):wait(3000)
    assert(result.code == 0, result.stderr)
end

local function read(cwd)
    local complete, status
    git.read(cwd, function(result)
        complete, status = true, result
    end)
    assert(vim.wait(4000, function()
        return complete
    end))
    return status
end

if vim.fn.executable("git") == 1 then
    command("init", "--initial-branch=main")
    fixture.equal({ branch = "main", staged = 0, unstaged = 0, untracked = 0 }, read(subdir))
    command("config", "user.name", "Test")
    command("config", "user.email", "test@example.invalid")
    vim.fn.writefile({ "base" }, repo .. "/tracked")
    vim.fn.writefile({ "to rename" }, repo .. "/old")
    command("add", "tracked", "old")
    command("commit", "-m", "Base")
    command("branch", "upstream")
    command("branch", "--set-upstream-to=upstream")
    fixture.equal(
        { branch = "main", ahead = 0, staged = 0, unstaged = 0, untracked = 0 },
        read(subdir)
    )
    command("commit", "--allow-empty", "-m", "Ahead")
    vim.fn.writefile({ "staged" }, repo .. "/tracked")
    command("add", "tracked")
    vim.fn.writefile({ "unstaged" }, repo .. "/tracked")
    command("mv", "old", "new")
    vim.fn.writefile({ "new" }, subdir .. "/untracked\nfile")
    fixture.equal(
        { branch = "main", ahead = 1, staged = 2, unstaged = 1, untracked = 1 },
        read(subdir)
    )
    command("checkout", "--detach")
    fixture.equal({ branch = "detached HEAD", staged = 2, unstaged = 1, untracked = 1 }, read(repo))
    fixture.equal(nil, read(plain))
end

local api = require("sess.api")
local sidebar = require("sess.ui.sidebar")
local storage = require("sess.storage")
local setup, err = api.opts.setup({ integrations = { git = { enabled = "yes" } } })
assert(not setup and err:find("integrations.git.enabled", 1, true))
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
}))
sidebar.configure({ width = 60, mode = "agents", refresh_interval = 60000 })
local repo_agents
api.active.snapshot_async = function(done)
    local snapshot = api.active.initial_snapshot()
    if repo_agents then
        snapshot.agents_by_id = { repo = repo_agents }
        snapshot.agents_loaded_by_id = { repo = true }
    end
    done(snapshot)
end
local probes = {}
git.read = function(cwd, done)
    local probe = { cwd = cwd, done = done }
    probes[#probes + 1] = probe
    return function()
        probe.cancelled = true
    end
end

local function wait_probe(index, cwd)
    assert(vim.wait(1000, function()
        return probes[index] ~= nil
    end))
    fixture.equal(cwd, probes[index].cwd)
end

assert(api.session.create(subdir, { id = "repo", name = "Repo" }))
wait_probe(1, subdir)
assert(api.session.create(plain, { id = "plain", name = "Plain" }))
wait_probe(2, plain)
assert(not probes[1].cancelled)
probes[1].done({ branch = "last-seen", ahead = 1, staged = 0, unstaged = 0, untracked = 0 })
fixture.equal("last-seen", storage.read_git_status("repo", subdir).branch)
assert(api.session.load("repo"))
wait_probe(3, subdir)

assert(sidebar.open())
local buf = vim.api.nvim_get_current_buf()
local function find(fragment)
    for line, text in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if text:find(fragment, 1, true) then
            return line
        end
    end
end

assert(find("last-seen ↑1"))
assert(api.session.load("plain"))
wait_probe(4, plain)
assert(probes[2].cancelled)
probes[2].done({ branch = "stale-second" })
probes[4].done(nil)
assert(not find("stale-"))
repo_agents = { { id = "agent", name = "worker", status = "blocked" } }
assert(sidebar.refresh())
assert(vim.wait(1000, function()
    return find("! 1") ~= nil
end))
fixture.equal(find("last-seen ↑1"), find("! 1"))
probes[3].done({ branch = "feature/topic", ahead = 2, staged = 1, unstaged = 3, untracked = 4 })
local label = "feature/topic ↑2 +1 ~3 ?4"
assert(vim.wait(1000, function()
    return find(label) ~= nil
end))
local detail = assert(find(label))
fixture.equal(detail, find("! 1"))
fixture.equal(find("Plain") + 1, find("agents: loading"))
fixture.equal(find("Plain") + 1, find(plain))
fixture.equal(detail - 1, find("Repo"))
fixture.equal(detail - 1, find("subdir"))
local namespace = vim.api.nvim_get_namespaces()["sess-sidebar"]
local highlights = vim.api.nvim_buf_get_extmarks(
    buf,
    namespace,
    { detail - 1, 0 },
    { detail - 1, -1 },
    { details = true }
)
local text_highlights = {}
for _, mark in ipairs(highlights) do
    if mark[4].hl_group then
        text_highlights[#text_highlights + 1] = mark[4].hl_group
    end
end
fixture.equal({
    "SessSidebarGitBranch",
    "SessSidebarGitAhead",
    "SessSidebarGitStaged",
    "SessSidebarGitUnstaged",
    "SessSidebarGitUntracked",
    "SessSidebarBlocked",
}, text_highlights)
repo_agents = { { id = "agent", name = "worker", status = "done", seen = false } }
assert(sidebar.refresh())
assert(vim.wait(1000, function()
    return find("◇ 1") ~= nil
end))
fixture.equal(detail, find(label))
fixture.equal(detail, find("◇ 1"))
assert(not find("! 1"))

local win = vim.fn.bufwinid(buf)
vim.api.nvim_set_current_win(win)
vim.api.nvim_win_set_cursor(win, { detail, 0 })
local setreg = vim.fn.setreg
local copied
vim.fn.setreg = function(register, value)
    fixture.equal("+", register)
    copied = value
    return 0
end
vim.fn.maparg("yp", "n", false, true).callback()
vim.fn.setreg = setreg
fixture.equal(subdir, copied)

assert(sidebar.refresh())
assert(sidebar.close())
assert(sidebar.open())
buf = vim.api.nvim_get_current_buf()
assert(find(label))
assert(api.session.load("plain"))
vim.wait(30, function()
    return #probes > 4
end)
fixture.equal(4, #probes)

vim.api.nvim_win_set_width(vim.fn.bufwinid(buf), 14)
assert(sidebar.refresh())
assert(vim.wait(1000, function()
    local text = vim.api.nvim_buf_get_lines(buf, detail - 1, detail, false)[1]
    return text
        and vim.fn.strdisplaywidth(text) <= 14
        and text:find("↑2", 1, true) ~= nil
        and text:find("◇ 1", 1, true) ~= nil
end))

assert(sidebar.close())
sidebar.configure({ mode = "tabs" })
assert(sidebar.open())
buf = vim.api.nvim_get_current_buf()
win = vim.fn.bufwinid(buf)
vim.api.nvim_win_set_width(win, 60)
assert(sidebar.refresh())
assert(vim.wait(1000, function()
    return find(label) and find("◇ 1") and find("worker")
end))
detail = assert(find(label))
fixture.equal(find("Repo") + 1, detail)
fixture.equal(detail, find("◇ 1"))
vim.api.nvim_win_set_cursor(win, { detail, 0 })
vim.fn.maparg("<Tab>", "n", false, true).callback()
assert(not find("worker"))
fixture.equal(find("Repo") + 1, find(label))
fixture.equal(find(label), find("◇ 1"))

fixture.startup([[
check(function()
    local root = vim.env.SESS_TEST_ROOT
    assert(require("sess").setup({
        store_path = root .. "/store",
        auto_resume = false,
    }))
    local item = assert(require("sess.session").get("repo"))
    require("sess.state").add_active_session(item)
    require("sess.git").read = function()
        error("reading a saved Git summary started a probe")
    end
    local sidebar = require("sess.ui.sidebar")
    sidebar.configure({ width = 60, mode = "agents" })
    assert(sidebar.open())
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    assert(table.concat(lines, "\n"):find("feature/topic ↑2 +1 ~3 ?4", 1, true))
end)
]])

assert(sidebar.close())
assert(api.session.load("repo"))
wait_probe(5, subdir)

fixture.startup([[
check(function()
    local root = vim.env.SESS_TEST_ROOT
    assert(require("sess").setup({
        store_path = root .. "/store",
        auto_resume = false,
        integrations = { git = { enabled = false } },
    }))
    local probed = false
    require("sess.git").read = function()
        probed = true
    end
    local session = require("sess.api").session
    assert(session.delete("repo"))
    assert(session.create(root .. "/repo/subdir", { id = "repo", name = "Replacement" }))
    vim.wait(20, function()
        return probed
    end)
    assert(not probed, "the disabled integration probed Git")
end)
]])

local status = { branch = "stale", staged = 0, unstaged = 0, untracked = 0 }
probes[5].done(status)
fixture.equal(nil, storage.read_git_status("repo", subdir))

local summary = fixture.root .. "/store/sessions/repo/git.json"
vim.fn.writefile({ "broken" }, summary)
local written, write_err =
    storage.write_git_status("repo", subdir, assert(storage.session_identity("repo")), status)
assert(not written and write_err:find("invalid JSON", 1, true))
fixture.equal({ "broken" }, vim.fn.readfile(summary))
