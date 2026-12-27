local icons = require("sess.ui.icons")
local opts = require("sess.api.opts")
local terminal_views = require("sess.terminal.views")

local M = { variable = "sess_tab_name" }
local max_title_bytes = 200

local function normalize(value)
    if type(value) == "string" then
        local name = vim.trim((value:gsub("[%c]", " ")))
        return name ~= "" and name or nil
    end
end

function M.get(tab)
    local ok, value = pcall(vim.api.nvim_tabpage_get_var, tab, M.variable)
    return ok and normalize(value) or nil
end

function M.set(tab, value)
    vim.api.nvim_tabpage_set_var(tab, M.variable, normalize(value) or "")
end

function M.is_title_request(event)
    local sequence = event.data and event.data.sequence
    return type(sequence) == "string" and sequence:match("^\027%][02];") ~= nil
end

local function terminal_title(value)
    if type(value) ~= "string" or #value <= max_title_bytes then
        return normalize(value)
    end
    local last = max_title_bytes
    local following = value:byte(last + 1)
    while last > 0 and following and following >= 128 and following <= 191 do
        last = last - 1
        following = value:byte(last + 1)
    end
    return normalize(value:sub(1, last))
end

local function terminal_label_parts(buf, name, root)
    local kind, detail, directory = terminal_views.label_parts(buf)
    if kind then
        return kind, detail and (detail:gsub("[%c]", " ")), directory
    end

    local cwd, command = name:match("^term://(.-)//%d+:(.*)$")
    local raw_title = vim.b[buf].term_title
    local title = terminal_title(raw_title)
    if
        title
        and not vim.startswith(title, "term://")
        and (
            not command
            or (
                raw_title ~= command
                and title ~= command
                and title ~= vim.fn.fnamemodify(command, ":t")
            )
        )
    then
        return nil, title
    end
    if cwd and cwd ~= "" then
        cwd = vim.fs.normalize(cwd, { expand_env = false })
        if cwd == root then
            return "regular", "./", cwd
        end
        local directory = normalize(vim.fs.basename(cwd)) or cwd:gsub("[%c]", " ")
        return "regular", directory, cwd
    end
    local basename = not vim.startswith(name, "term://") and normalize(vim.fs.basename(name))
    if basename then
        return nil, basename
    end
    return "regular"
end

--- Return the label and, for terminal directories, the full and display paths.
function M.for_buffer(buf, root)
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
        return "[No Name]"
    end
    local name = vim.api.nvim_buf_get_name(buf)
    if vim.bo[buf].buftype == "terminal" then
        local kind, detail, directory = terminal_label_parts(buf, name, root)
        if kind then
            return icons.terminal_label(kind, detail, opts.terminal_icons_enabled()),
                directory,
                directory and detail or nil
        end
        return detail
    end
    return name == "" and "[No Name]" or (vim.fn.fnamemodify(name, ":t"):gsub("[%c]", " "))
end

return M
