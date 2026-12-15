local M = {}

M.contexts = {
    { key = "ss", label = "Sessions" },
    { key = "term", label = "Terminals" },
    { key = "ws", label = "Workspaces" },
    { key = "trash", label = "Trash" },
    { key = "agent", label = "Agents" },
    { key = "mark", label = "Marks" },
    { key = "wt", label = "Worktrees" },
}

function M.split(query)
    local prefix, rest = query:match("^([%a]+):%s*(.*)$")
    for index, context in ipairs(M.contexts) do
        if context.key == prefix then
            return index, rest
        end
    end
    return nil, query
end

function M.cycle(index, step)
    return (index - 1 + step) % #M.contexts + 1
end

function M.prefixes()
    local prefixes = {}
    for _, context in ipairs(M.contexts) do
        prefixes[#prefixes + 1] = context.key .. ":"
    end
    return prefixes
end

return M
