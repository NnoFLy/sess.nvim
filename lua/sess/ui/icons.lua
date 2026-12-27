local terminal_icons = {
    regular = "", -- nf-oct-terminal
    live = "", -- nf-cod-terminal_tmux
    history = "", -- nf-cod-history
}

local symbols = {
    ellipsis = "…",
    separator = "·",
    focus = ">",
    agent = "󰚩", -- nf-md-robot
    terminal = terminal_icons,
    status = {
        blocked = "!",
        done = "◇",
        idle = "○",
        unknown = "?",
        working = "●",
    },
    state = {
        new = "+",
        current = "●",
        active = "○",
        inactive = "·",
    },
    metadata = {
        pinned = "★",
        previous = "◆",
    },
    tree = {
        expanded = "▾ ",
        collapsed = "▸ ",
        branch = "├─",
        last_branch = "└─",
        empty = "└─ ",
    },
}

local ascii_symbols = {
    ellipsis = ".",
    separator = "|",
    focus = ">",
    agent = "@",
    terminal = { regular = ">", live = ">", history = "~" },
    status = {
        blocked = "!",
        done = "x",
        idle = "o",
        unknown = "?",
        working = "*",
    },
    state = {
        new = "+",
        current = "*",
        active = "o",
        inactive = ".",
    },
    metadata = {
        pinned = "*",
        previous = "<",
    },
    tree = {
        expanded = "v ",
        collapsed = "> ",
        branch = "|-",
        last_branch = "`-",
        empty = "`- ",
    },
}

local M = vim.deepcopy(symbols)

local terminal_titles = {
    regular = "Term",
    live = "Tmux",
    history = "Hist",
}

function M.terminal_label(kind, detail, use_icon)
    local title = use_icon and terminal_icons[kind] or terminal_titles[kind]
    if detail then
        return title .. (use_icon and " " or " · ") .. detail
    end
    return title
end

---@param options table?
---@return table
function M.for_display(options)
    options = options or {}
    if options.icons == false or options.ascii_fallback == true then
        return vim.deepcopy(ascii_symbols)
    end
    return vim.deepcopy(symbols)
end

return M
