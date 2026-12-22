local root = fixture.root
local main = fixture.directory("main repo")
local function git(...)
    local result = vim.system(vim.list_extend({ "git", "-C", main }, { ... }), { text = true })
        :wait()
    assert(result.code == 0, result.stderr)
    return vim.trim(result.stdout)
end

git("init", "-b", "main")
git(
    "-c",
    "user.name=Sess Test",
    "-c",
    "user.email=test@example.invalid",
    "commit",
    "--allow-empty",
    "-m",
    "initial"
)
vim.fn.writefile({ "original" }, main .. "/file.txt")
git("add", "file.txt")
local proc_available = vim.uv.fs_stat("/proc/self/stat") ~= nil
if proc_available then
    assert(vim.uv.fs_copyfile(vim.fn.exepath("sleep"), main .. "/run-fixture"))
    assert(vim.uv.fs_chmod(main .. "/run-fixture", 493))
    git("add", "run-fixture")
end
git("-c", "user.name=Sess Test", "-c", "user.email=test@example.invalid", "commit", "-m", "file")
local initial = git("rev-parse", "HEAD")
git("remote", "add", "origin", main)
git("update-ref", "refs/remotes/origin/main", initial)
git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
git("branch", "feat/authentication")
git("branch", "remove")
git("remote", "add", "upstream", main)
for _, remote in ipairs({ "origin", "upstream" }) do
    git("update-ref", "refs/remotes/" .. remote .. "/feat/shared", initial)
end
local saved_path = root .. "/clean snapshot"
git("worktree", "add", "-b", "saved", saved_path)

local store_tree = root .. "/store checkout"
git("worktree", "add", "-b", "store", store_tree)

local veto, before_calls
local destinations = root .. "/worktree root"
assert(require("sess").setup({
    store_path = store_tree .. "/store",
    auto_resume = false,
    auto_save = false,
    sidebar = { enabled = false },
    worktree = { root = destinations },
    hooks = {
        before_transition = function(event)
            before_calls = (before_calls or 0) + 1
            if veto and event.session and event.session.metadata.cwd == veto then
                error("fixture worktree transition veto")
            end
        end,
    },
}))

package.preload["telescope"] = function()
    error("Telescope must not be loaded by native worktree commands")
end
require("sess.ui.command").setup()
local api, state = require("sess.api"), require("sess.state")
local log = require("sess.log")
local errors = {}
log.error = function(err)
    errors[#errors + 1] = err
end
vim.api.nvim_set_current_dir(main)
assert(api.resume.switch(main))
local main_id = api.state.current().id
fixture.equal(main, state.get_workspace_anchor())
local before = before_calls
vim.cmd("Sess worktree main")
fixture.equal(before, before_calls) -- already current is a no-op

local ok, _, saved = api.session.create(saved_path)
assert(ok)
assert(api.session.load(main_id))
assert(api.session.unload(saved.id))
assert(require("sess.storage").validate_snapshot(saved.id))

local completed = vim.fn.getcompletion("Sess worktree feat/", "cmdline")
assert(vim.tbl_contains(completed, "feat/authentication"), vim.inspect(completed))
assert(vim.tbl_contains(completed, "feat/shared"), vim.inspect(completed))
local selected
vim.ui.select = function(rows, _, callback)
    selected = rows
    callback(nil)
end
vim.cmd("Sess worktree feat/shared")
assert(#selected == 2 and selected[1].remote ~= selected[2].remote)

local prompts = 0
vim.ui.input = function(options, callback)
    prompts = prompts + 1
    assert(options.prompt:find("refs/heads/main", 1, true))
    fixture.equal(destinations .. "/feat/auth", options.default)
    callback(nil)
end
vim.cmd("Sess worktree feat/auth")
assert(prompts == 1 and not vim.uv.fs_stat(destinations))

vim.cmd.edit(main .. "/file.txt")
local file = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(file, 0, -1, false, { "unsaved" })
local terminal = vim.api.nvim_create_buf(true, false)
vim.api.nvim_set_current_buf(terminal)
local job = vim.fn.jobstart({ "sh", "-c", "read -r line" }, { term = true, cwd = main })
assert(job > 0)
veto = destinations .. "/feat/auth"
vim.ui.input = function(options, callback)
    callback(options.default)
end
vim.cmd("Sess worktree feat/auth")
assert(vim.uv.fs_stat(veto) and errors[#errors]:find("fixture worktree transition veto", 1, true))
assert(errors[#errors]:find(veto, 1, true))
fixture.equal(main_id, api.state.current().id)
veto = nil
vim.ui.input = function()
    error("a successfully registered worktree should be opened without asking again")
end
vim.cmd("Sess worktree feat/auth")
assert(api.state.current().metadata.cwd == destinations .. "/feat/auth")
fixture.equal(main, state.get_workspace_anchor())
assert(vim.bo[file].modified and vim.api.nvim_buf_get_lines(file, 0, -1, false)[1] == "unsaved")
fixture.equal(-1, vim.fn.jobwait({ job }, 0)[1])
vim.cmd("Sess worktree main")
fixture.equal(main_id, api.state.current().id)
assert(vim.fn.jobstop(job) == 1)
assert(vim.wait(1000, function()
    return vim.fn.jobwait({ job }, 0)[1] ~= -1
end))
vim.api.nvim_buf_delete(terminal, { force = false })

local removal_path = store_tree
vim.ui.select = function(rows, _, callback)
    for _, row in ipairs(rows) do
        if row.path == removal_path then
            callback(row)
            return
        end
    end
    error("missing clean linked worktree")
end
local confirm_calls, confirm = 0, vim.fn.confirm
vim.fn.confirm = function(_, _, default)
    fixture.equal(1, default)
    confirm_calls = confirm_calls + 1
    return 1
end
git("-C", store_tree, "add", "store")
git(
    "-C",
    store_tree,
    "-c",
    "user.name=Sess Test",
    "-c",
    "user.email=test@example.invalid",
    "commit",
    "-m",
    "snapshot"
)
fixture.equal("", git("-C", store_tree, "status", "--porcelain", "--ignored"))
vim.cmd("Sess worktree remove")
assert(confirm_calls == 0 and errors[#errors]:find("session store", 1, true), errors[#errors])
assert(require("sess.storage").validate_snapshot(saved.id))

removal_path = saved_path
vim.cmd("Sess worktree remove")
assert(confirm_calls == 1 and vim.uv.fs_stat(saved_path))

local blocker
vim.fn.confirm = function()
    blocker = vim.fn.bufadd(saved_path .. "/not-written.txt")
    return 2
end
vim.cmd("Sess worktree remove")
assert(vim.uv.fs_stat(saved_path) and errors[#errors]:find("uses the worktree", 1, true))
vim.api.nvim_buf_delete(blocker, { force = false })

local function check_running_job(argv, inspect_path, expected_path, reason)
    local source_win = vim.api.nvim_get_current_win()
    local external = vim.api.nvim_create_buf(false, false)
    local win = vim.api.nvim_open_win(external, true, { split = "right" })
    local cross_root_job = vim.fn.jobstart(argv, { term = true, cwd = main })
    assert(cross_root_job > 0)
    local pid = vim.fn.jobpid(cross_root_job)
    vim.api.nvim_win_close(win, false)
    vim.api.nvim_set_current_win(source_win)
    assert(vim.wait(1000, function()
        return vim.uv.fs_readlink("/proc/" .. pid .. "/" .. inspect_path) == expected_path
    end))
    vim.fn.confirm = function()
        error("a terminal outside the root session uses this worktree")
    end
    vim.cmd("Sess worktree remove")
    assert(errors[#errors]:find(reason .. " uses the worktree", 1, true), errors[#errors])
    fixture.equal(-1, vim.fn.jobwait({ cross_root_job }, 0)[1])
    assert(vim.fn.jobstop(cross_root_job) == 1)
    assert(vim.wait(1000, function()
        return vim.fn.jobwait({ cross_root_job }, 0)[1] ~= -1
    end))
    vim.api.nvim_buf_delete(external, { force = false })
end

if proc_available then
    check_running_job(
        { "sh", "-c", 'cd "$1" && exec sleep 30', "sh", saved_path },
        "cwd",
        saved_path,
        "working directory"
    )
    local executable = saved_path .. "/run-fixture"
    check_running_job({ executable, "30" }, "exe", executable, "executable")
end

local scratch = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_name(scratch, saved_path .. "/[Cmd]")
vim.api.nvim_buf_set_lines(scratch, 0, -1, false, { "command UI" })
vim.bo[scratch].modified = true
local clean = vim.fn.bufadd(saved_path .. "/not-written.txt")
vim.fn.bufload(clean)

local function answer_removal(second_choice, before_second)
    local calls = 0
    vim.fn.confirm = function(message, _, default)
        fixture.equal(1, default)
        calls = calls + 1
        if calls == 1 then
            return 2
        end
        assert(calls == 2 and message:find("Unmodified", 1, true), message)
        if before_second then
            before_second()
        end
        return second_choice
    end
    vim.cmd("Sess worktree remove")
    fixture.equal(2, calls)
end

local bound = vim.fn.bufadd(saved_path .. "/file.txt")
vim.fn.bufload(bound)
assert(not vim.bo[bound].modified)
answer_removal(2, function()
    assert(api.agent.register(main_id, { id = "linked", name = "codex", bufnr = bound }))
end)
assert(errors[#errors]:find("registered agent buffer", 1, true), errors[#errors])
assert(vim.uv.fs_stat(saved_path .. "/file.txt") and vim.api.nvim_buf_is_valid(bound))
assert(api.agent.unregister(main_id, "linked"))
vim.api.nvim_buf_delete(bound, { force = false })

local function during_status(inject)
    local system, waits = vim.system, 0
    answer_removal(2, function()
        vim.system = function(argv, opts, ...)
            local proc = system(argv, opts, ...)
            if opts and opts.cwd == saved_path and vim.tbl_contains(argv, "--ignored=matching") then
                return {
                    wait = function()
                        local result = proc:wait()
                        waits = waits + 1
                        if waits == 1 then
                            inject()
                        end
                        return result
                    end,
                }
            end
            return proc
        end
    end)
    vim.system = system
    fixture.equal(1, waits)
end

local terminal, job
during_status(function()
    terminal = vim.api.nvim_create_buf(false, false)
    job = vim.api.nvim_buf_call(terminal, function()
        return vim.fn.jobstart({ "sleep", "30" }, { term = true, cwd = saved_path })
    end)
end)
assert(job > 0 and vim.uv.fs_stat(saved_path .. "/file.txt"))
assert(errors[#errors]:find("terminal buffers changed", 1, true), errors[#errors])
fixture.equal(-1, vim.fn.jobwait({ job }, 0)[1])
assert(vim.fn.jobstop(job) == 1)
assert(vim.fn.jobwait({ job }, 1000)[1] ~= -1)
vim.api.nvim_buf_delete(terminal, { force = false })

local late
during_status(function()
    late = vim.fn.bufadd(saved_path .. "/late.txt")
    vim.fn.bufload(late)
    vim.api.nvim_buf_set_lines(late, 0, -1, false, { "unsaved" })
end)
assert(
    vim.uv.fs_stat(saved_path) and errors[#errors]:find("modified buffer", 1, true),
    errors[#errors]
)
assert(vim.bo[late].modified)
vim.api.nvim_buf_delete(late, { force = true })

answer_removal(1)
assert(vim.uv.fs_stat(saved_path))
answer_removal(2, function()
    vim.api.nvim_buf_set_lines(clean, 0, -1, false, { "keep these edits" })
end)
assert(vim.uv.fs_stat(saved_path) and errors[#errors]:find("modified buffer", 1, true))
assert(vim.bo[clean].modified)
fixture.equal({ "keep these edits" }, vim.api.nvim_buf_get_lines(clean, 0, -1, false))
vim.bo[clean].modified = false

local views = require("sess.terminal.views")
local is_managed = views.is_managed
local scrollback = vim.api.nvim_create_buf(false, true)
vim.api.nvim_open_term(scrollback, {})
assert(vim.b[scrollback].terminal_job_id == nil and vim.api.nvim_buf_get_name(scrollback) == "")
views.is_managed = function(buf)
    return buf == scrollback or is_managed(buf)
end
answer_removal(2)
views.is_managed = is_managed
vim.api.nvim_buf_delete(scrollback, { force = true })
vim.fn.confirm = confirm
assert(not vim.uv.fs_stat(saved_path), errors[#errors])
assert(vim.api.nvim_buf_is_loaded(clean) and vim.api.nvim_buf_is_loaded(scratch))
vim.api.nvim_buf_delete(clean, { force = false })
fixture.equal({ "command UI" }, vim.api.nvim_buf_get_lines(scratch, 0, -1, false))
vim.bo[scratch].modified = false
vim.api.nvim_buf_delete(scratch, { force = false })
assert(git("rev-parse", "refs/heads/saved") == initial)
assert(require("sess.storage").validate_snapshot(saved.id))
fixture.equal(main_id, api.state.current().id)
assert(vim.bo[file].modified)

local occupied = destinations .. "/topic=one"
vim.fn.mkdir(occupied, "p")
vim.fn.writefile({ "keep" }, occupied .. "/unrelated")
local edited = root .. "/edited destination"
vim.ui.input = function(options, callback)
    fixture.equal(occupied, options.default)
    assert(options.prompt:find("already exists", 1, true), options.prompt)
    callback(edited)
end
vim.cmd("Sess worktree topic=one")
fixture.equal(edited, api.state.current().metadata.cwd)
fixture.equal(initial, git("rev-parse", "refs/heads/topic=one"))
fixture.equal({ "keep" }, vim.fn.readfile(occupied .. "/unrelated"))
vim.cmd("Sess worktree main")

if vim.fn.has("win32") == 0 then
    local checkout = root .. "/literal\\path"
    local sibling = root .. "/literalpath"
    local moved = checkout .. " moved"
    vim.fn.mkdir(sibling, "p")
    git("worktree", "add", "-b", "literal", checkout)
    local worktree = require("sess.worktree")
    local repo = assert(worktree.discover(main))
    local row = assert(worktree.exact(repo, "literal")[1])
    local activated = require("sess.ui.worktree").activate(repo, row, {
        before_open = function()
            git("worktree", "move", checkout, moved)
            vim.fn.mkdir(checkout, "p")
        end,
    })
    assert(not activated and errors[#errors]:find("registration changed", 1, true), errors[#errors])
    fixture.equal(main_id, api.state.current().id)
    assert(vim.uv.fs_rmdir(checkout))
    git("worktree", "move", moved, checkout)
    vim.cmd("Sess worktree literal")
    fixture.equal(checkout, api.state.current().metadata.cwd)
end
