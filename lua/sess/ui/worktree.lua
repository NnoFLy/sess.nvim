local git = require("sess.worktree.git")
local worktree = require("sess.worktree")
local log = require("sess.log")
local scope = require("sess.lifecycle.operation_scope")

local M = {}

local function valid(options)
    return not options.valid or options.valid()
end

local function finish(options, status, err)
    if err then
        log.error(err)
    end
    if options.done then
        options.done(status)
    end
    return status ~= "failed"
end

local function open(options, repo, row, created)
    local directory = row.path
    local ok, err = git.check_existing(repo, row)
    if ok and options.before_open then
        options.before_open()
        -- Closing Telescope can run autocmds that change the checkout.
        ok, err = git.check_existing(repo, row)
    end
    local item, diagnostics
    if ok then
        ok, err, item, diagnostics = worktree.open(directory)
        log.diagnostics(diagnostics)
    end
    if not ok then
        if created then
            err = "Created Git worktree at "
                .. directory
                .. ", but could not open its Sess session: "
                .. tostring(err)
                .. ". The worktree and branch were kept; select the existing worktree to retry."
        end
        return finish(options, "failed", err)
    end
    log.info("Current session: " .. item.metadata.name)
    return finish(options, "opened")
end

local function input(options, fields, callback)
    local used = false
    local ok, err = pcall(vim.ui.input, fields, function(value)
        if used then
            return
        end
        used = true
        if not valid(options) or value == nil then
            finish(options, "cancelled")
            return
        end
        callback(value)
    end)
    if not ok then
        -- A UI provider can fail before or during a synchronous callback.
        used = true
        return finish(options, "failed", "Worktree confirmation failed: " .. tostring(err))
    end
    return true
end

local create = scope.wrap(git.create, true)

function M.activate(repo, row, options)
    options = options or {}
    if not valid(options) then
        return finish(options, "cancelled")
    end
    if scope.is_busy() then
        return finish(options, "failed", "session transition already in progress")
    end
    if row.kind == "worktree" then
        return open(options, repo, row)
    end

    local function confirm(starting_ref)
        local plan, err = git.plan_create(repo, row, starting_ref, worktree.destination_root(repo))
        if not plan then
            return finish(options, "failed", err)
        end
        local action
        if row.kind == "new" then
            action = ("Create branch %s from %s"):format(row.branch, plan.ref)
        elseif row.kind == "remote" then
            action = ("Create tracking branch %s from %s"):format(row.branch, row.ref)
        else
            action = "Create worktree for " .. row.ref
        end
        local unavailable = plan.path_error and (" (" .. vim.fn.strtrans(plan.path_error) .. ")")
            or ""
        return input(options, {
            prompt = action .. "; destination" .. unavailable .. ": ",
            default = plan.path,
        }, function(directory)
            local created, detail, checkout = create(plan, directory)
            if not created then
                return finish(options, "failed", detail)
            end
            return open(options, repo, checkout, true)
        end)
    end

    if row.kind == "new" and not repo.default_ref then
        return input(
            options,
            { prompt = "Starting ref for " .. row.branch .. " (e.g. refs/heads/main): " },
            confirm
        )
    end
    return confirm()
end

local function check_resources(row, approved_buffers)
    return require("sess.worktree.safety").check(row, approved_buffers)
end

local remove = scope.wrap(function(repo, row, approved_buffers)
    local ok, err, _, terminals = check_resources(row, approved_buffers)
    if not ok then
        return nil, err
    end
    return git.remove(repo, row, nil, function()
        return require("sess.worktree.safety").check_editor(row, approved_buffers, terminals)
    end)
end, true)

function M.remove(repo, row, options)
    options = options or {}
    if not valid(options) then
        return finish(options, "cancelled")
    end
    if scope.is_busy() then
        return finish(options, "failed", "session transition already in progress")
    end
    local ok, err = git.check_remove(repo, row)
    local clean_buffers
    if ok then
        ok, err, clean_buffers = check_resources(row)
    end
    if not ok then
        return finish(options, "failed", err)
    end
    local choice = vim.fn.confirm(
        ("Remove the Git worktree at %s?\nThe branch and any saved Sess snapshot will remain."):format(
            vim.fn.strtrans(row.path)
        ),
        "&Cancel\n&Remove",
        1,
        "Warning"
    )
    if choice ~= 2 or not valid(options) then
        return finish(options, "cancelled")
    end
    if next(clean_buffers) then
        choice = vim.fn.confirm(
            "Unmodified file buffers still refer to this worktree.\n"
                .. "They will stay open, but the checkout files will be removed from disk.\n"
                .. "Remove the worktree anyway?",
            "&Cancel\n&Remove anyway",
            1,
            "Warning"
        )
        if choice ~= 2 or not valid(options) then
            return finish(options, "cancelled")
        end
    end
    ok, err = remove(repo, row, clean_buffers)
    if not ok then
        return finish(options, "failed", err)
    end
    log.info(
        "Removed Git worktree at "
            .. row.path
            .. "; the branch and any saved Sess snapshot were kept."
    )
    return finish(options, "removed")
end

return M
