local M = {}
local path = require("sess.path")
local uv = vim.uv
local heads = "refs/heads/"
local remotes = "refs/remotes/"

local function git_result(args, result)
    if result.code == 0 then
        return result.stdout or ""
    end
    local detail = vim.trim(result.stderr or "")
    return nil,
        "Git " .. args[1] .. " failed: " .. (detail ~= "" and detail or "exit " .. result.code),
        result.stdout
end

local function git_runner(await)
    local env = vim.fn.environ()
    -- Explicit cwd must control repository, index, and worktree selection.
    for _, key in ipairs({
        "GIT_DIR",
        "GIT_COMMON_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_NAMESPACE",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_GRAFT_FILE",
        "GIT_SHALLOW_FILE",
        "GIT_QUARANTINE_PATH",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",
        "GIT_PREFIX",
        "GIT_IMPLICIT_WORK_TREE",
    }) do
        env[key] = nil
    end
    env.GIT_NO_REPLACE_OBJECTS = "1"
    return function(cwd, args)
        local argv = { "git", "--no-optional-locks" }
        if args[1] == "status" then
            vim.list_extend(
                argv,
                { "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false" }
            )
        end
        vim.list_extend(argv, args)
        local result, err = await(argv, { cwd = cwd, env = env, clear_env = true })
        if not result then
            return nil, "Cannot run Git: " .. tostring(err)
        end
        return git_result(args, result)
    end
end

local function sync_runner()
    return git_runner(function(argv, opts)
        local ok, proc = pcall(vim.system, argv, opts)
        if not ok then
            return nil, proc
        end
        return proc:wait()
    end)
end

local function directory_identity(stat)
    if stat and stat.type == "directory" then
        return stat.dev .. ":" .. stat.ino
    end
end

local function resolve(run, directory)
    local output, discovery_err, partial = run(directory, {
        "rev-parse",
        "--path-format=absolute",
        "--git-common-dir",
        "--show-toplevel",
    })
    -- Bare repositories print the common directory before --show-toplevel fails.
    -- If discovery never got that far (e.g. not a repository), do not retry it.
    if not output and (not partial or partial == "") then
        return nil, discovery_err
    end
    local common, current
    if output then
        -- Git does not escape newlines in these paths. Only exactly two lines are unambiguous.
        common, current = output:match("^([^\n]+)\n([^\n]+)\n$")
    end
    if not path.is_absolute(common) or not path.is_absolute(current) then
        local err
        common, err = run(directory, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
        if not common then
            return nil, err
        end
        current, err = run(directory, { "rev-parse", "--show-toplevel" })
        if not current then
            -- A bare repository has no checkout, but may own linked worktrees.
            local bare = run(directory, { "rev-parse", "--is-bare-repository" })
            if bare ~= "true\n" then
                return nil, err
            end
            current = common
        end
        common, current = common:gsub("\n$", ""), current:gsub("\n$", "")
    end
    common = uv.fs_realpath(common)
    current = uv.fs_realpath(current)
    if not common or not current then
        return nil, "Cannot resolve Git repository paths"
    end
    return {
        common_dir = common,
        current = current,
        _common_identity = directory_identity(uv.fs_stat(common)),
    }
end

local function worktree_rows(output, repo)
    local rows, row = {}, nil
    local has_current = false
    if output:sub(-2) ~= "\0\0" then
        return nil, "Incomplete Git worktree list"
    end
    for field in output:gmatch("([^%z]*)%z") do
        local key, value = field:match("^(%S+) ?(.*)$")
        if key == "worktree" and not row and path.is_absolute(value) then
            row = { kind = "worktree", path = value }
        elseif field == "" and row then
            if not row.bare and (not row.oid or (not row.detached and not row.ref)) then
                return nil, "Incomplete Git worktree record"
            end
            local real = uv.fs_realpath(row.path)
            local stat = real and uv.fs_stat(real)
            row.main = #rows == 0
            row.current = real == repo.current
            row._identity = directory_identity(stat)
            row.missing = not row._identity
            row.detached = row.detached == true
            row.locked = row.lock_reason ~= nil
            row.prunable = row.prune_reason ~= nil
            row.bare = row.bare == true
            has_current = has_current or row.current
            if row.missing or row.prunable then
                repo.diagnostics[#repo.diagnostics + 1] = "Stale Git worktree: " .. row.path
            end
            rows[#rows + 1] = row
            row = nil
        elseif not row or key == "worktree" then
            return nil, "Invalid Git worktree record"
        elseif key == "HEAD" then
            row.oid = value
        elseif key == "branch" and vim.startswith(value, heads) then
            row.ref, row.branch = value, value:sub(#heads + 1)
        elseif key == "locked" then
            row.lock_reason = value
        elseif key == "prunable" then
            row.prune_reason = value
        elseif key == "detached" or key == "bare" then
            row[key] = true
        end
    end
    if row or #rows == 0 or not has_current then
        return nil, "Git did not list the current worktree"
    end
    return rows
end

local function split_remote(ref, remote_names)
    local suffix = ref:sub(#remotes + 1)
    for _, name in ipairs(remote_names) do
        if vim.startswith(suffix, name .. "/") then
            return name, suffix:sub(#name + 2)
        end
    end
    -- Keep locally known refs even if the corresponding remote is no longer configured.
    return suffix:match("^([^/]+)/(.+)$")
end

local function branch_rows(output, remote_output, repo)
    local rows, locals, checked_out, remote_refs, remote_heads = {}, {}, {}, {}, {}
    local remote_names = vim.split(remote_output, "\n", { trimempty = true })
    table.sort(remote_names, function(a, b)
        return #a > #b
    end)
    repo._known_branches = {}
    for _, row in ipairs(repo.worktrees) do
        if row.ref then
            checked_out[row.ref] = true
            repo._known_branches[row.branch] = true
        end
    end
    for line in output:gmatch("[^\n]+") do
        local ref, oid, symref = line:match("^([^%z]+)%z([0-9a-f]+)%z([^%z]*)$")
        if not ref then
            return nil, "Invalid Git branch record"
        end
        if vim.startswith(ref, heads) then
            local branch = ref:sub(#heads + 1)
            repo._known_branches[branch] = true
            locals[branch] = symref == "" and ref or false
            -- Git can check out a symbolic local branch even if its target is in use.
            if symref ~= "" then
                repo.diagnostics[#repo.diagnostics + 1] = "Skipping symbolic local branch: " .. ref
            elseif not checked_out[ref] then
                rows[#rows + 1] = { kind = "local", branch = branch, ref = ref, oid = oid }
            end
        elseif vim.startswith(ref, remotes) then
            local remote, branch = split_remote(ref, remote_names)
            if remote and symref == "" then
                repo._known_branches[branch] = true
                remote_refs[ref] = branch
                if locals[branch] == nil and not checked_out[heads .. branch] then
                    rows[#rows + 1] = {
                        kind = "remote",
                        branch = branch,
                        ref = ref,
                        oid = oid,
                        remote = remote,
                    }
                end
            elseif branch == "HEAD" and vim.startswith(symref, remotes .. remote .. "/") then
                remote_heads[symref] = true
            end
        end
    end
    local default_branch, default_remote, multiple_remotes
    for ref in pairs(remote_heads) do
        local branch = remote_refs[ref]
        if branch then
            if default_branch and default_branch ~= branch then
                return rows
            end
            multiple_remotes = default_remote ~= nil
            default_branch, default_remote = branch, ref
        end
    end
    if default_branch then
        repo.default_ref = locals[default_branch]
            or (not multiple_remotes and default_remote or nil)
    end
    return rows
end

local function discover(run, directory, registrations_only)
    if not directory or (uv.fs_stat(directory) or {}).type ~= "directory" then
        return nil, "Git discovery requires an existing directory"
    end
    local repo, err = resolve(run, directory)
    if not repo then
        return nil, err
    end
    repo.diagnostics = {}
    local output
    output, err = run(repo.current, { "worktree", "list", "--porcelain", "-z" })
    if not output then
        return nil, err
    end
    repo.worktrees, err = worktree_rows(output, repo)
    if not repo.worktrees then
        return nil, err
    end
    repo.root = repo.worktrees[1].path
    if registrations_only then
        return repo
    end
    output, err = run(repo.current, {
        "for-each-ref",
        "--sort=refname",
        "--format=%(refname)%00%(objectname)%00%(symref)",
        heads,
        remotes,
    })
    if not output then
        return nil, err
    end
    local remote_output
    remote_output, err = run(repo.current, { "remote" })
    if not remote_output then
        return nil, err
    end
    repo.branches, err = branch_rows(output, remote_output, repo)
    if not repo.branches then
        return nil, err
    end
    if not repo.default_ref then
        repo.diagnostics[#repo.diagnostics + 1] = "No unambiguous default branch is known locally"
    end
    return repo
end

--- Async discovery returns a cancel function and delivers results on Neovim's main loop.
--- Cancelled discovery does not call the callback.
function M.discover(directory, callback)
    directory = path.identity(directory)
    if not callback then
        return discover(sync_runner(), directory)
    end
    local thread, process
    local function resume(result)
        -- Cancellation may race with a completion that has already been queued.
        if thread then
            assert(coroutine.resume(thread, result))
        end
    end
    local run = git_runner(function(argv, opts)
        local ok, proc = pcall(vim.system, argv, opts, function(result)
            process = nil
            vim.schedule(function()
                resume(result)
            end)
        end)
        if not ok then
            return nil, proc
        end
        process = proc
        return coroutine.yield()
    end)
    thread = coroutine.create(function()
        local repo, err = discover(run, directory)
        thread = nil
        callback(repo, err)
    end)
    vim.schedule(resume)
    return function()
        thread = nil
        if process then
            local proc = process
            process = nil
            pcall(proc.kill, proc, 15)
        end
    end
end

--- Pure picker prefilter. Git also checks the exact name before any write.
function M.valid_branch(_, name)
    if
        type(name) ~= "string"
        or name == ""
        or name == "HEAD"
        or name == "@"
        or name:sub(1, 1) == "-"
        or name:match("[%z\1-\32\127~^:?*%[\\]")
        or name:find("..", 1, true)
        or name:find("@{", 1, true)
        or name:sub(-1) == "."
    then
        return false
    end
    for _, part in ipairs(vim.split(name, "/", { plain = true })) do
        if part == "" or part:sub(1, 1) == "." or part:sub(-5) == ".lock" then
            return false
        end
    end
    return true
end

local function fresh_repo(run, repo, registrations_only)
    local fresh, err = discover(run, repo.current, registrations_only)
    if not fresh then
        return nil, err
    end
    if
        fresh.common_dir ~= repo.common_dir
        or fresh._common_identity ~= repo._common_identity
        or not fresh._common_identity
        or fresh.root ~= repo.root
        or fresh.current ~= repo.current
    then
        return nil, "Git repository or worktree changed; refresh and select again"
    end
    return fresh
end

local function same_path_or_child(candidate, root)
    return candidate == root
        or vim.startswith(candidate, root:sub(-1) == "/" and root or root .. "/")
end

local function absolute_path(value)
    if not path.is_absolute(value) then
        return nil
    end
    -- Do not normalize traversal across a symlink before validating the path.
    local separators = vim.fn.has("win32") == 1 and "[/\\]" or "/"
    local separated = value:gsub(separators, "/")
    if (separated .. "/"):find("/%.%./") then
        return nil
    end
    return path.normalize_absolute(separated)
end

local function inspect_path(value, allow_links)
    local parent = vim.fs.dirname(value)
    local canonical_parent, exists
    if parent and parent ~= value then
        local err
        canonical_parent, exists, err = inspect_path(parent, allow_links)
        if not canonical_parent then
            return nil, nil, err
        end
        if not exists then
            return canonical_parent .. "/" .. vim.fs.basename(value), false
        end
    end
    local stat, err, code = uv.fs_lstat(value)
    if not stat then
        if code == "ENOENT" and canonical_parent then
            return canonical_parent
                .. (canonical_parent:sub(-1) == "/" and "" or "/")
                .. vim.fs.basename(value),
                false
        end
        return nil, nil, "Cannot inspect worktree path: " .. tostring(err)
    end
    if stat.type == "link" and not allow_links then
        return nil, nil, "Worktree path contains a symlink: " .. value
    end
    local real = uv.fs_realpath(value)
    if not real or (uv.fs_stat(real) or {}).type ~= "directory" then
        return nil, nil, "Worktree path is not a resolvable directory: " .. value
    end
    return real, true
end

local function destination(repo, value, root)
    local normalized = absolute_path(value)
    if not normalized then
        return nil, "Worktree destination must be an absolute path without parent traversal"
    end
    local canonical, exists, err = inspect_path(normalized, false)
    if not canonical then
        return nil, err
    end
    if exists then
        return nil, "Worktree destination already exists: " .. normalized
    end
    if root then
        local canonical_root
        canonical_root, _, err = inspect_path(root, false)
        if not canonical_root then
            return nil, err
        end
        if canonical == canonical_root or not same_path_or_child(canonical, canonical_root) then
            return nil, "Generated worktree destination escapes its root"
        end
    end
    local function overlaps(other)
        return same_path_or_child(canonical, other) or same_path_or_child(other, canonical)
    end
    if overlaps(repo.common_dir) then
        return nil, "Worktree destination overlaps the Git directory"
    end
    for _, row in ipairs(repo.worktrees) do
        local registered
        registered, _, err = inspect_path(row.path, true)
        if not registered then
            return nil, err
        end
        if overlaps(registered) then
            return nil, "Worktree destination overlaps a registered worktree: " .. row.path
        end
    end
    return canonical
end

local function selected_branch(repo, row)
    for _, candidate in ipairs(repo.branches) do
        if
            candidate.kind == row.kind
            and candidate.ref == row.ref
            and candidate.branch == row.branch
            and candidate.oid == row.oid
        then
            return true
        end
    end
    return nil, "Selected Git branch changed or is no longer available; refresh and select again"
end

function M.branch_available(repo, branch)
    if repo._known_branches[branch] then
        return nil, "Git branch already exists: " .. branch .. "; refresh and select again"
    end
    return true
end

local function starting_oid(run, repo, ref)
    if type(ref) ~= "string" or not vim.startswith(ref, "refs/") or ref:find("\0", 1, true) then
        return nil, "Select a full starting ref (for example refs/heads/main)"
    end
    local ok, err = run(repo.current, { "check-ref-format", ref })
    if not ok then
        return nil, err
    end
    local hash
    hash, err = run(repo.current, { "show-ref", "--verify", "--hash", "--", ref })
    if not hash then
        return nil, err
    end
    hash = hash:match("^([0-9a-f]+)\n$")
    if not hash then
        return nil, "Invalid Git starting object ID"
    end
    local commit
    commit, err =
        run(repo.current, { "rev-parse", "--verify", "--end-of-options", hash .. "^{commit}" })
    if not commit then
        return nil, err
    end
    return commit:match("^([0-9a-f]+)\n$"), nil, hash
end

function M.plan_create(repo, row, starting_ref, destination_root)
    if
        (row.kind ~= "local" and row.kind ~= "remote" and row.kind ~= "new")
        or not M.valid_branch(repo, row.branch)
    then
        return nil, "Invalid Git branch selection"
    end
    local plan = vim.deepcopy(row)
    plan.repo = repo
    if row.kind == "new" then
        local available, err = M.branch_available(repo, row.branch)
        if not available then
            return nil, err
        end
        plan.starting_ref = starting_ref or repo.default_ref
        plan.ref = plan.starting_ref
        plan.oid, err, plan.ref_oid = starting_oid(sync_runner(), repo, plan.ref)
        if not plan.oid then
            return nil, err or "Invalid Git starting commit ID"
        end
    else
        local selected, err = selected_branch(repo, row)
        if not selected then
            return nil, err
        end
    end
    if destination_root == nil then
        destination_root = repo.root .. ".worktrees"
    end
    plan.destination_root = absolute_path(destination_root)
    if not plan.destination_root then
        return nil, "Worktree root must be an absolute path without parent traversal"
    end
    plan.path = vim.fs.joinpath(plan.destination_root, row.branch)
    local _
    _, plan.path_error = destination(repo, plan.path, plan.destination_root)
    return plan
end

local function registered_at(run, repo, target)
    local fresh, err = fresh_repo(run, repo, true)
    if not fresh then
        return nil, err
    end
    for _, row in ipairs(fresh.worktrees) do
        if row.path == target then
            return row
        end
    end
    return nil, "Git did not list the new worktree"
end

function M.create(plan, edited_path)
    local run = sync_runner()
    local fresh, err = fresh_repo(run, plan.repo)
    if not fresh then
        return nil, err
    end
    if not M.valid_branch(fresh, plan.branch) then
        return nil, "Invalid Git branch name"
    end
    local checked
    checked, err = run(fresh.current, { "check-ref-format", "--branch", plan.branch })
    if not checked then
        return nil, err
    end
    if checked ~= plan.branch .. "\n" then
        return nil, "Git did not validate the exact branch name"
    end
    local kind = plan.kind
    if kind == "new" then
        checked, err = M.branch_available(fresh, plan.branch)
        if not checked then
            return nil, err
        end
        local oid, ref_oid
        oid, err, ref_oid = starting_oid(run, fresh, plan.ref)
        if oid ~= plan.oid or ref_oid ~= plan.ref_oid then
            return nil,
                "Git starting ref changed; refresh and select again" .. (err and ": " .. err or "")
        end
    else
        checked, err = selected_branch(fresh, plan)
        if not checked then
            return nil, err
        end
    end
    local value = edited_path == nil and plan.path or edited_path
    local root
    if absolute_path(value) == plan.path then
        if plan.path_error then
            return nil, plan.path_error .. "; choose a different destination or refresh"
        end
        root = plan.destination_root
    end
    local target
    target, err = destination(fresh, value, root)
    if not target then
        return nil, err
    end
    local args = { "worktree", "add", "--no-guess-remote" }
    if kind == "local" then
        vim.list_extend(args, { "--", target, plan.branch })
    elseif kind == "remote" then
        vim.list_extend(args, { "--track", "-b", plan.branch, "--", target, plan.ref })
    else
        vim.list_extend(args, { "--no-track", "-b", plan.branch, "--", target, plan.oid })
    end
    local output
    output, err = run(fresh.current, args)
    local row, registration_err = registered_at(run, fresh, target)
    if not output then
        if row then
            err = err
                .. ". A worktree is registered at "
                .. target
                .. "; select it to retry opening."
        elseif uv.fs_lstat(target) then
            err = err
                .. ". The destination remains at "
                .. target
                .. "; inspect it before retrying."
        end
        return nil, err
    end
    if not row or row.ref ~= heads .. plan.branch or row.oid ~= plan.oid then
        return nil,
            "Git added a worktree at "
                .. target
                .. ", but Sess could not verify the checkout: "
                .. (registration_err or "the selected ref or commit changed")
                .. ". The destination was kept; refresh before retrying."
    end
    return target, nil, row
end

local function existing(run, repo, row)
    local fresh, err = fresh_repo(run, repo, true)
    if not fresh then
        return nil, err
    end
    local target
    for _, candidate in ipairs(fresh.worktrees) do
        if
            row.kind == "worktree"
            and row.path == candidate.path
            and row.ref == candidate.ref
            and row.oid == candidate.oid
            and row.detached == candidate.detached
            and row._identity == candidate._identity
        then
            target = candidate
            break
        end
    end
    if not target then
        return nil, "Git worktree registration changed; refresh and select again"
    end
    if target.bare or target.missing or target.prunable then
        return nil, "Git worktree is bare or stale: " .. target.path
    end
    local canonical
    canonical, _, err = inspect_path(target.path, false)
    if not canonical then
        return nil, err
    end
    local owner
    owner, err = resolve(run, target.path)
    if not owner then
        return nil, err
    end
    if
        owner.current ~= canonical
        or owner.common_dir ~= fresh.common_dir
        or owner._common_identity ~= fresh._common_identity
    then
        return nil, "Worktree path no longer resolves to the registered checkout"
    end
    return target, nil, fresh, canonical
end

function M.check_existing(repo, row)
    local target, err = existing(sync_runner(), repo, row)
    return target and true or nil, err
end

local operation_markers = {
    "MERGE_HEAD",
    "rebase-merge",
    "rebase-apply",
    "REBASE_HEAD",
    "sequencer",
    "CHERRY_PICK_HEAD",
    "REVERT_HEAD",
    "BISECT_START",
}

local function removable(run, repo, row)
    local target, err, fresh, canonical = existing(run, repo, row)
    if not target then
        return nil, err
    end
    if row.main or row.current or row.locked or target.main or target.current or target.locked then
        return nil, "Cannot remove a main, current, or locked worktree"
    end
    for _, other in ipairs(fresh.worktrees) do
        if other ~= target then
            local registered
            registered, _, err = inspect_path(other.path, true)
            if not registered then
                return nil, err
            end
            if same_path_or_child(registered, canonical) then
                return nil, "Worktree contains another registered worktree: " .. other.path
            end
        end
    end
    local entries
    entries, err = run(target.path, { "ls-files", "-v", "-z" })
    if not entries then
        return nil, err
    end
    for entry in entries:gmatch("([^%z]+)%z") do
        if entry:match("^[a-zS] ") then
            return nil, "Cannot verify worktree files marked skip-worktree or assume-unchanged"
        end
    end
    local gitdir
    gitdir, err = run(target.path, { "rev-parse", "--absolute-git-dir" })
    if not gitdir then
        return nil, err
    end
    gitdir = gitdir:gsub("\n$", "")
    if not path.is_absolute(gitdir) then
        return nil, "Cannot resolve worktree Git directory"
    end
    local status
    status, err = run(target.path, {
        "status",
        "--porcelain=v1",
        "-z",
        "--untracked-files=all",
        "--ignored=matching",
        "--ignore-submodules=none",
    })
    if not status then
        return nil, err
    end
    if status ~= "" then
        return nil, "Worktree is dirty (tracked, untracked, or ignored files): " .. target.path
    end
    -- A pending operation can leave porcelain empty. Check after the last Git wait.
    for _, marker in ipairs(operation_markers) do
        local entry, detail, code = uv.fs_lstat(vim.fs.joinpath(gitdir, marker))
        if entry then
            return nil, "Git operation in progress (" .. marker .. "): " .. target.path
        elseif code ~= "ENOENT" then
            return nil, "Cannot inspect Git operation marker " .. marker .. ": " .. tostring(detail)
        end
    end
    return target, nil, fresh
end

function M.check_remove(repo, row)
    local target, err = removable(sync_runner(), repo, row)
    return target and true or nil, err
end

local function verify_resources(check)
    local ok, allowed, reason = pcall(check)
    if not ok then
        return nil, "Cannot verify worktree resources: " .. tostring(allowed)
    end
    if not allowed then
        return nil, reason or "Worktree resources block removal"
    end
    return true
end

function M.remove(repo, row, check_resources, check_editor)
    local run = sync_runner()
    local target, err, fresh = removable(run, repo, row)
    if not target then
        return nil, err
    end
    if check_resources then
        local allowed, reason = verify_resources(check_resources)
        if not allowed then
            return nil, reason
        end
        -- Git's non-forced removal does not protect ignored files.
        target, err, fresh = removable(run, repo, row)
        if not target then
            return nil, err
        end
    end
    -- Git waits can dispatch callbacks that change buffers or working directories.
    if check_editor then
        local allowed, reason = verify_resources(check_editor)
        if not allowed then
            return nil, reason
        end
    end
    local output
    output, err = run(fresh.current, { "worktree", "remove", "--", target.path })
    if not output then
        return nil, err
    end
    return true
end

return M
