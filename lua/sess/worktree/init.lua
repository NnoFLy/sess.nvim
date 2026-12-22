local git = require("sess.worktree.git")
local state = require("sess.api.state")
local path = require("sess.path")

local M = {}

function M.origin()
    local current = state.current()
    return current and current.metadata.cwd or vim.fn.getcwd()
end

local function annotate(repo)
    local api = require("sess.api")
    local ok, err, sessions, diagnostics = api.session.list()
    vim.list_extend(repo.diagnostics, diagnostics or {})
    if not ok then
        repo.diagnostics[#repo.diagnostics + 1] = "Session lookup: " .. tostring(err)
    end
    local by_root, ambiguous = {}, {}
    local active = {}
    for _, session in ipairs(api.state.active()) do
        active[session.id] = true
    end
    for _, session in ipairs(sessions or {}) do
        local root = path.canonical_absolute(session.metadata.cwd)
        if root then
            ambiguous[root] = by_root[root] ~= nil
            by_root[root] = session
        end
    end
    for _, row in ipairs(repo.worktrees) do
        local root = path.canonical_absolute(row.path)
        if root and not ambiguous[root] then
            row.session = by_root[root]
            if row.session then
                row.active = active[row.session.id] == true
                local listed, detail, agents, _, notes = api.agent.snapshot(row.session)
                if not listed then
                    repo.diagnostics[#repo.diagnostics + 1] = "Agent lookup: " .. tostring(detail)
                end
                vim.list_extend(repo.diagnostics, notes or {})
                row.agents = {}
                for _, agent in ipairs(agents or {}) do
                    row.agents[#row.agents + 1] = agent.name .. " " .. (agent.status or "unknown")
                end
                table.sort(row.agents)
            end
        end
    end
    return repo
end

function M.discover(directory, callback)
    if callback then
        return git.discover(directory, function(repo, err)
            callback(repo and annotate(repo), err)
        end)
    end
    local repo, err = git.discover(directory)
    return repo and annotate(repo), err
end

function M.label(row)
    if row.kind == "remote" then
        return row.remote .. "/" .. row.branch
    elseif row.kind == "new" then
        return "+ Create " .. row.branch
    elseif row.branch then
        return row.branch
    end
    return row.path .. (row.detached and (" @ " .. (row.oid or "?"):sub(1, 8)) or "")
end

function M.status(row)
    if row.kind == "worktree" then
        local location = row.current and "current" or (row.active and "active" or "worktree")
        if row.missing or row.prunable then
            location = "stale"
        elseif row.locked then
            location = location .. " · locked"
        end
        if row.agents and #row.agents > 0 then
            location = location .. " · " .. table.concat(row.agents, ", ")
        end
        return location
    end
    return row.kind == "new" and "new branch" or row.kind
end

function M.rows(repo)
    local groups = { {}, {}, {} }
    for _, row in ipairs(repo.worktrees) do
        local group = groups[row.current and 1 or (row.active and 2 or 3)]
        group[#group + 1] = row
    end
    return vim.list_extend(vim.iter(groups):flatten():totable(), repo.branches)
end

function M.exact(repo, target)
    local root = path.canonical_absolute(target)
    return vim.tbl_filter(function(row)
        return row.branch == target
            or row.ref == target
            or (row.kind == "remote" and M.label(row) == target)
            or (row.path and root and path.canonical_absolute(row.path) == root)
    end, M.rows(repo))
end

function M.new_row(repo, name)
    if
        not git.valid_branch(repo, name)
        or not git.branch_available(repo, name)
        or #M.exact(repo, name) > 0
    then
        return nil
    end
    return { kind = "new", branch = name }
end

function M.destination_root(repo)
    local root = require("sess.api.opts").get().worktree.root
    return root and path.normalize_absolute(root) or (repo.root .. ".worktrees")
end

function M.preview(repo, row)
    local lines = { M.label(row), M.status(row) }
    if row.kind == "worktree" then
        lines[#lines + 1] = "Path: " .. row.path
        lines[#lines + 1] = row.ref or ("Commit: " .. (row.oid or "unknown"))
        if row.session then
            lines[#lines + 1] = "Session: " .. row.session.metadata.name
        end
    else
        lines[#lines + 1] = "Proposed path: " .. M.destination_root(repo) .. "/" .. row.branch
        lines[#lines + 1] = "Start: " .. (row.ref or repo.default_ref or "choose at confirmation")
        if row.kind == "remote" then
            lines[#lines + 1] = "Local tracking branch: " .. row.branch
        end
    end
    return vim.tbl_map(vim.fn.strtrans, lines)
end

function M.open(directory)
    local current = state.current()
    if
        current
        and path.canonical_absolute(current.metadata.cwd) == path.canonical_absolute(directory)
    then
        return true, nil, current
    end
    return require("sess.ui.load_or_create").run_directory(directory)
end

return M
