local backend = require("sess.worktree.git")
local uv = vim.uv
local equal = fixture.equal
local main = fixture.directory("repo with spaces")
local unrelated = fixture.directory("unrelated repo")
local linked = fixture.root .. "/linked\ncheckout"
local stale = fixture.root .. "/missing checkout"

vim.env.GIT_CONFIG_NOSYSTEM = "1"
local function git(cwd, ...)
    local result = vim.system({ "git", ... }, { cwd = cwd }):wait()
    assert(result.code == 0, (result.stderr or "") .. (result.stdout or ""))
    return (result.stdout:gsub("\n$", ""))
end

local function initialize(cwd)
    git(cwd, "init", "-b", "main")
    git(cwd, "config", "user.name", "Sess fixture")
    git(cwd, "config", "user.email", "sess@example.invalid")
    git(cwd, "config", "commit.gpgsign", "false")
    vim.fn.writefile({ "fixture" }, cwd .. "/README")
    vim.fn.writefile({ "ignored" }, cwd .. "/.gitignore")
    git(cwd, "add", "--", "README", ".gitignore")
    git(cwd, "commit", "-m", "initial")
end

local function discover(cwd)
    return assert(backend.discover(cwd))
end

local function match(rows, kind, key)
    for _, row in ipairs(rows) do
        if row.kind == kind and (row.path == key or row.ref == key) then
            return row
        end
    end
end

local function fail(expected, result, err)
    equal(nil, result)
    assert(type(err) == "string" and err:find(expected, 1, true), tostring(err))
end

initialize(main)
initialize(unrelated)
local initial = git(main, "rev-parse", "HEAD")
git(main, "branch", "feature/local")
git(main, "branch", "feature/stale-local")
git(main, "branch", "reserved")
git(main, "worktree", "add", "--detach", linked, initial)
git(main, "worktree", "lock", "--reason", "fixture\nlock", linked)
git(main, "worktree", "add", stale, "reserved")
assert(uv.fs_rename(stale, stale .. " moved"))
for _, remote in ipairs({ "origin", "team/backup" }) do
    git(main, "remote", "add", remote, fixture.root .. "/not contacted")
    git(main, "update-ref", "refs/remotes/" .. remote .. "/feature/remote", initial)
end
git(main, "update-ref", "refs/remotes/origin/feature/local", initial)
git(main, "update-ref", "refs/remotes/origin/main", initial)
git(main, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
git(main, "symbolic-ref", "refs/heads/main-alias", "refs/heads/main")
git(main, "update-ref", "refs/remotes/offline/known", initial)

local nested = fixture.directory("repo with spaces/discovery subdirectory")
local system = vim.system
local rev_parse_calls = {}
vim.system = function(argv, ...)
    if argv[3] == "rev-parse" then
        rev_parse_calls[#rev_parse_calls + 1] = vim.list_slice(argv, 4)
    end
    return system(argv, ...)
end
local nested_repo, nested_err = backend.discover(nested)
vim.system = system
assert(nested_repo, nested_err)
equal(main .. "/.git", nested_repo.common_dir)
equal(main, nested_repo.current)
equal({ { "--path-format=absolute", "--git-common-dir", "--show-toplevel" } }, rev_parse_calls)
assert(uv.fs_rmdir(nested))

vim.env.GIT_DIR = unrelated .. "/.git"
vim.env.GIT_COMMON_DIR = unrelated .. "/.git"
vim.env.GIT_WORK_TREE = unrelated
local repo = discover(linked)
vim.env.GIT_DIR, vim.env.GIT_COMMON_DIR, vim.env.GIT_WORK_TREE = nil, nil, nil
equal(main, repo.root)
equal(main .. "/.git", repo.common_dir)
equal(linked, repo.current)
equal("refs/heads/main", repo.default_ref)
equal(3, #repo.worktrees)
local main_row = assert(match(repo.worktrees, "worktree", main))
assert(main_row.main and not main_row.current)
equal("refs/heads/main", main_row.ref)
local linked_row = assert(match(repo.worktrees, "worktree", linked))
assert(linked_row.detached and linked_row.locked and linked_row.current)
equal(initial, linked_row.oid)
equal("fixture\nlock", linked_row.lock_reason)
local stale_row = assert(match(repo.worktrees, "worktree", stale))
assert(stale_row.missing and stale_row.prunable)
assert(#repo.diagnostics > 0)
assert(not match(repo.branches, "local", "refs/heads/reserved"))
assert(not match(repo.branches, "local", "refs/heads/main"))
assert(not match(repo.branches, "local", "refs/heads/main-alias"))
assert(match(repo.branches, "remote", "refs/remotes/offline/known"))
fail("already exists", backend.plan_create(repo, { kind = "new", branch = "main-alias" }))
assert(not match(repo.branches, "remote", "refs/remotes/origin/feature/local"))
assert(not match(repo.branches, "remote", "refs/remotes/origin/HEAD"))
local local_row = assert(match(repo.branches, "local", "refs/heads/feature/local"))
local remote_row = assert(match(repo.branches, "remote", "refs/remotes/origin/feature/remote"))
local other_remote =
    assert(match(repo.branches, "remote", "refs/remotes/team/backup/feature/remote"))
equal("team/backup", other_remote.remote)
equal(remote_row.branch, other_remote.branch)
assert(backend.check_existing(repo, linked_row))
fail("bare or stale", backend.check_existing(repo, stale_row))
fail("main, current, or locked", backend.remove(repo, linked_row))
fail("main, current, or locked", backend.remove(repo, main_row))
local fs_before = git(main, "worktree", "list", "--porcelain", "-z")
local async_repo, async_error, finished
backend.discover("linked\ncheckout", function(value, err)
    async_repo, async_error, finished = value, err, true
end)
assert(not finished)
vim.fn.chdir(unrelated)
assert(vim.wait(5000, function()
    return finished == true
end))
equal(nil, async_error)
equal(repo, async_repo)
vim.fn.chdir(fixture.root)
equal(fs_before, git(main, "worktree", "list", "--porcelain", "-z"))

-- Cancel both before the first spawn and after a child has finished but its
-- continuation is still queued. Neither cancellation reports a Git failure.
local commands, callbacks, kills = 0, 0, 0
local done
vim.system = function(_, _, on_exit)
    commands = commands + 1
    done = assert(on_exit)
    return {
        kill = function()
            kills = kills + 1
        end,
    }
end
local function flush_scheduled()
    local flushed = false
    vim.schedule(function()
        flushed = true
    end)
    assert(vim.wait(1000, function()
        return flushed
    end))
end
local function on_discover()
    callbacks = callbacks + 1
end
local cancel = backend.discover(main, on_discover)
cancel()
cancel()
flush_scheduled()
equal(0, commands)
cancel = backend.discover(main, on_discover)
flush_scheduled()
equal(1, commands)
done({ code = 0, stdout = main .. "/.git\n" .. main .. "\n" })
cancel()
flush_scheduled()
vim.system = system
equal(1, commands)
equal(0, kills)
equal(0, callbacks)

local non_repo_calls = 0
vim.system = function(...)
    non_repo_calls = non_repo_calls + 1
    return system(...)
end
local non_repo, non_repo_err = backend.discover(fixture.root)
vim.system = system
fail("Git rev-parse failed", non_repo, non_repo_err)
equal(1, non_repo_calls)
fail("Git rev-parse failed", backend.discover(main .. "/.git"))
local old_path = vim.env.PATH
vim.env.PATH = fixture.root .. "/missing executable search path"
fail("Cannot run Git", backend.discover(main))
vim.env.PATH = old_path

local bare = fixture.root .. "/bare repo\n"
git(fixture.root, "clone", "--bare", main, bare)
local bare_linked = fixture.root .. "/bare linked checkout"
git(bare, "worktree", "add", "--detach", bare_linked, initial)
local bare_repo = discover(bare)
equal(bare, bare_repo.common_dir)
equal(bare, bare_repo.current)
assert(bare_repo.worktrees[1].bare and bare_repo.worktrees[1].current)
local bare_linked_repo = discover(bare_linked)
equal(bare_repo.common_dir, bare_linked_repo.common_dir)
equal(bare_linked, bare_linked_repo.current)
assert(match(bare_linked_repo.worktrees, "worktree", bare_linked).current)

for _, bad in ipairs({
    "",
    "-force",
    "@{-1}",
    "@",
    "HEAD",
    "a..b",
    "a//b",
    "b.lock",
    "a/.b",
    "a b",
    "a\n",
    "a:b",
    "a\\b",
    "a[b",
    "a?",
    "a*",
    "a~",
    "a^",
}) do
    assert(not backend.valid_branch(repo, bad), bad)
end
assert(backend.valid_branch(repo, "feature/new"))
local plan_local = assert(backend.plan_create(repo, local_row))
equal(main .. ".worktrees/feature/local", plan_local.path)
equal(initial, plan_local.oid)
equal(fs_before, git(main, "worktree", "list", "--porcelain", "-z"))
local made = assert(backend.create(plan_local))
equal(plan_local.path, made)
equal(local_row.ref, git(made, "symbolic-ref", "HEAD"))
local made_repo = discover(made)
equal(repo.common_dir, made_repo.common_dir)
equal(made, made_repo.current)
assert(match(made_repo.worktrees, "worktree", made).current)
fail("changed", backend.create(plan_local, fixture.root .. "/second local"))
local plan_remote = assert(backend.plan_create(repo, remote_row))
local remote_path = fixture.root .. "/custom checkout/remote"
assert(backend.create(plan_remote, remote_path))
equal("refs/heads/feature/remote", git(remote_path, "symbolic-ref", "HEAD"))
equal("origin", git(main, "config", "branch.feature/remote.remote"))
equal("refs/heads/feature/remote", git(main, "config", "branch.feature/remote.merge"))
fail("changed", backend.create(assert(backend.plan_create(repo, other_remote))))

local new_row = { kind = "new", branch = "feature/new" }
local configured_root = fixture.root .. "/separate worktrees"
local plan_new = assert(backend.plan_create(repo, new_row, nil, configured_root))
equal("refs/heads/main", plan_new.starting_ref)
equal(configured_root .. "/feature/new", plan_new.path)
equal(configured_root, plan_new.destination_root)
local existing = fixture.directory("unrelated directory")
fail("already exists", backend.create(plan_new, existing))
fail("absolute path", backend.create(plan_new, "relative"))
fail("parent traversal", backend.create(plan_new, fixture.root .. "/..//outside"))
fail("overlaps", backend.create(plan_new, main .. "/nested"))
fail("overlaps", backend.create(plan_new, stale))
local symlink = fixture.root .. "/symlink directory"
assert(uv.fs_symlink(existing, symlink, { dir = true }))
fail("symlink", backend.create(plan_new, symlink .. "/nested"))
local blocked_default = assert(backend.plan_create(repo, new_row, nil, symlink))
fail("symlink", backend.create(blocked_default, blocked_default.path))
local file = fixture.root .. "/file parent"
vim.fn.writefile({ "keep" }, file)
fail("not a resolvable directory", backend.create(plan_new, file .. "/nested"))
equal({ "keep" }, vim.fn.readfile(file))
assert(uv.fs_symlink(existing, configured_root, { dir = true }))
fail("symlink", backend.create(plan_new))
assert(uv.fs_unlink(configured_root))
local new_path = assert(backend.create(plan_new))
equal(plan_new.path, new_path)
equal(initial, git(new_path, "rev-parse", "HEAD"))

local stale_local = assert(match(repo.branches, "local", "refs/heads/feature/stale-local"))
local stale_plan = assert(backend.plan_create(repo, stale_local))
local stale_new = assert(backend.plan_create(repo, { kind = "new", branch = "stale-start" }))
git(main, "commit", "--allow-empty", "-m", "new starting commit")
local changed = git(main, "rev-parse", "HEAD")
git(main, "update-ref", stale_local.ref, changed)
fail("changed", backend.create(stale_plan))
fail("starting ref changed", backend.create(stale_new))
assert(not uv.fs_stat(stale_plan.path))
assert(not uv.fs_stat(stale_new.path))
fail("already exists", backend.plan_create(discover(main), { kind = "new", branch = "reserved" }))

git(main, "update-ref", "refs/remotes/team/backup/other", changed)
git(main, "symbolic-ref", "refs/remotes/team/backup/HEAD", "refs/remotes/team/backup/other")
local ambiguous = discover(main)
equal(nil, ambiguous.default_ref)
local explicit = { kind = "new", branch = "explicit" }
fail("full starting ref", backend.plan_create(ambiguous, explicit))
fail("full starting ref", backend.plan_create(ambiguous, explicit, "main"))
fail("Git show-ref failed", backend.plan_create(ambiguous, explicit, "refs/heads/absent"))
git(main, "tag", "-a", "fixture", "-m", "starting tag", initial)
local tag_plan = assert(backend.plan_create(ambiguous, explicit, "refs/tags/fixture"))
equal(initial, tag_plan.oid)
local hook_dir = fixture.directory("hooks")
vim.fn.writefile({ "#!/bin/sh", "exit 1" }, hook_dir .. "/post-checkout")
assert(uv.fs_chmod(hook_dir .. "/post-checkout", 493))
git(main, "config", "core.hooksPath", hook_dir)
local partial, partial_err = backend.create(tag_plan)
fail("Git worktree failed", partial, partial_err)
assert(partial_err:find(tag_plan.path, 1, true))
assert(partial_err:find("select it to retry opening", 1, true))
assert(uv.fs_stat(tag_plan.path))
equal(initial, git(tag_plan.path, "rev-parse", "HEAD"))
assert(match(discover(main).worktrees, "worktree", tag_plan.path))
git(main, "config", "--unset", "core.hooksPath")

local removing_repo = discover(main)
local removing = assert(match(removing_repo.worktrees, "worktree", made))
vim.fn.writefile({ "dirty" }, made .. "/README")
fail("dirty", backend.check_remove(removing_repo, removing))
fail("dirty", backend.remove(removing_repo, removing))
git(made, "restore", "--", "README")
vim.fn.writefile({ "keep" }, made .. "/untracked")
git(made, "config", "status.showUntrackedFiles", "no")
fail("dirty", backend.remove(removing_repo, removing))
assert(uv.fs_unlink(made .. "/untracked"))
vim.fn.writefile({ "keep" }, made .. "/ignored")
fail("dirty", backend.remove(removing_repo, removing))
assert(uv.fs_unlink(made .. "/ignored"))
git(made, "update-index", "--assume-unchanged", "README")
fail("assume-unchanged", backend.remove(removing_repo, removing))
git(made, "update-index", "--no-assume-unchanged", "README")
git(main, "worktree", "lock", made)
fail("locked", backend.remove(removing_repo, removing))
git(main, "worktree", "unlock", made)
git(made, "commit", "--allow-empty", "-m", "invalidate old row")
fail("registration changed", backend.check_existing(removing_repo, removing))
fail("registration changed", backend.remove(removing_repo, removing))
removing_repo = discover(main)
removing = assert(match(removing_repo.worktrees, "worktree", made))
git(main, "commit", "--allow-empty", "-m", "divergent main")
local merge_head = git(main, "rev-parse", "HEAD")
git(made, "merge", "--no-ff", "--no-commit", merge_head)
equal("", git(made, "status", "--porcelain"))
fail("MERGE_HEAD", backend.check_remove(removing_repo, removing))
fail("MERGE_HEAD", backend.remove(removing_repo, removing))
equal(merge_head, git(made, "rev-parse", "MERGE_HEAD"))
git(made, "merge", "--abort")
assert(backend.check_remove(removing_repo, removing))
fail(
    "fixture resource",
    backend.remove(removing_repo, removing, function()
        return nil, "fixture resource blocks removal"
    end)
)
assert(uv.fs_stat(made))
fail(
    "dirty",
    backend.remove(removing_repo, removing, function()
        vim.fn.writefile({ "keep" }, made .. "/ignored")
        return true
    end)
)
equal({ "keep" }, vim.fn.readfile(made .. "/ignored"))
assert(uv.fs_unlink(made .. "/ignored"))
assert(backend.remove(removing_repo, removing, function()
    return true
end))
assert(not uv.fs_stat(made))
assert(git(main, "show-ref", "--verify", removing.ref) ~= "")
assert(uv.fs_stat(existing))
assert(uv.fs_stat(stale .. " moved"))
