local log = require("sess.log")
local worktree = require("sess.worktree")
local ui = require("sess.ui.worktree")

local function label(row)
    if row.kind == "prompt" then
        return "+ Create a new branch…"
    end
    return vim.fn.strtrans(
        worktree.label(row)
            .. " · "
            .. worktree.status(row)
            .. (row.path and (" · " .. row.path) or "")
    )
end

local function select_row(prompt, rows, action)
    if #rows == 0 then
        log.error("No Git worktrees found in this repository")
        return false
    end
    vim.ui.select(rows, { prompt = prompt, format_item = label }, function(row)
        if row then
            action(row)
        end
    end)
    return true
end

return function(context)
    local repo, err = worktree.discover(worktree.origin())
    if not repo then
        log.error(err)
        return false
    end
    log.diagnostics(repo.diagnostics)
    local target = context.args[1]
    if target == "remove" then
        return select_row("Remove Git worktree", repo.worktrees, function(row)
            ui.remove(repo, row)
        end)
    elseif target then
        local matches = worktree.exact(repo, target)
        if #matches > 1 then
            return select_row("Choose the exact Git target", matches, function(row)
                ui.activate(repo, row)
            end)
        end
        local row = matches[1] or worktree.new_row(repo, target)
        if not row then
            log.error("Not an existing target or a valid new Git branch: " .. target)
            return false
        end
        return ui.activate(repo, row)
    end
    local rows = worktree.rows(repo)
    rows[#rows + 1] = { kind = "prompt" }
    return select_row("Git worktrees and branches", rows, function(row)
        if row.kind ~= "prompt" then
            return ui.activate(repo, row)
        end
        vim.ui.input({ prompt = "New Git branch: " }, function(branch)
            if not branch then
                return
            end
            local new_row = worktree.new_row(repo, branch)
            if not new_row then
                log.error("Branch name is invalid or already exists: " .. branch)
                return
            end
            ui.activate(repo, new_row)
        end)
    end)
end
