local M = {}

local actions = require("telescope._extensions.sess.actions")
local query = require("sess.ui.picker_query")
local terminals = require("sess.ui.terminal")
local headings = vim.api.nvim_create_namespace("sess_telescope_help")

local descriptors = {
    regular = {
        [actions.enter] = {
            id = "enter",
            short = "switch",
            label = "Load session / open directory",
        },
        [actions.toggle_pin_session] = {
            id = "pin",
            short = "pin",
            label = "Toggle pin",
        },
        [actions.mark_session] = {
            id = "mark",
            short = "mark",
            label = "Assign mark",
        },
        [actions.rename_session] = {
            id = "rename",
            short = "rename",
            label = "Rename",
        },
        [actions.unload_session] = {
            id = "unload",
            short = "unload",
            label = "Unload safely",
        },
        [actions.delete_session] = {
            id = "delete",
            short = "delete",
            label = "Delete with confirmation",
        },
        [actions.toggle_display] = {
            id = "density",
            short = "density",
            label = "Toggle compact/detailed rows",
        },
        [actions.copy_path] = {
            id = "copy_path",
            short = "copy path",
            label = "Copy session path",
        },
        [actions.cycle_sort] = {
            id = "cycle_sort",
            short = "sort",
            label = "Cycle sort mode",
        },
    },
}

local function mode_name(mode)
    if mode == "i" or mode == "ic" or mode == "ix" then
        return "i"
    end
    return "n"
end

local function current_mode()
    local ok, mode = pcall(vim.fn.mode, 1)
    if ok then
        return mode_name(mode)
    end
    return "i"
end

local function display_width(value)
    local ok, width = pcall(vim.fn.strdisplaywidth, value)
    if ok then
        return width
    end
    return #value
end

local function custom_description(custom, kind, mode, key, action, fallback)
    if type(custom) ~= "table" then
        return fallback
    end

    local value = custom[action]
    if value == nil then
        value = custom[key]
    end
    if value == nil and type(custom[kind]) == "table" then
        value = custom[kind][mode] and custom[kind][mode][key] or custom[kind][key]
    end
    if type(value) == "table" then
        value = value.label or value.help or value.short
    end
    return type(value) == "string" and value ~= "" and value or fallback
end

local function descriptor(kind, mode, key, action, custom)
    local known = descriptors[kind] and descriptors[kind][action]
    local fallback = known and known.label or "Run action"
    local label = custom_description(custom, kind, mode, key, action, fallback)
    local short = known and known.short or label
    if type(custom) == "table" then
        local value = custom[action] or custom[key]
        if type(value) == "table" and type(value.short) == "string" then
            short = value.short
        elseif type(value) == "string" then
            short = value
        end
    end
    return {
        id = known and known.id or key,
        key = key,
        action = action,
        short = short,
        label = label,
    }
end

local function selected_value()
    local ok, action_state = pcall(require, "telescope.actions.state")
    if not ok or type(action_state.get_selected_entry) ~= "function" then
        return nil
    end
    local selected_ok, selected = pcall(action_state.get_selected_entry)
    return selected_ok and selected and selected.value or nil
end

local function available(kind, item, value)
    if not value then
        return true
    end
    if kind == "regular" then
        if item.id == "density" or item.id == "cycle_sort" then
            return true
        end
        if item.id == "enter" or item.id == "copy_path" then
            return value.directory or value.id ~= nil
        end
        return value.id ~= nil
    elseif kind == "restore" then
        if item.id == "density" then
            return true
        end
        return value.id ~= nil or value.key ~= nil
    end
    return true
end

local function entries(kind, mode, mappings, custom, value, include_unavailable)
    local result = {}
    local mode_mappings = mappings and mappings[mode] or {}
    for key, action in pairs(mode_mappings) do
        if vim.is_callable(action) or type(action) == "string" then
            local item = descriptor(kind, mode, key, action, custom)
            if include_unavailable or available(kind, item, value) then
                item.available = available(kind, item, value)
                result[#result + 1] = item
            end
        end
    end
    table.sort(result, function(left, right)
        return left.key < right.key
    end)
    return result
end

local function get_action_help(options)
    if not options or options.action_help == nil then
        return {}
    end
    return options.action_help
end

local function help_key(options)
    local action_help = get_action_help(options)
    if
        action_help == false
        or action_help.enabled == false
        or action_help.key == false
        or action_help.key == nil
    then
        return nil
    end
    return action_help.key
end

function M.entries(kind, mode, mappings, options, value)
    local action_help = get_action_help(options)
    local descriptions = type(action_help) == "table" and action_help.descriptions or nil
    return entries(kind, mode_name(mode), mappings, descriptions, value, false)
end

function M.footer(kind, mode, mappings, options)
    local action_help = get_action_help(options)
    if action_help == false or action_help.enabled == false or action_help.footer == false then
        return nil
    end

    mode = mode_name(mode or current_mode())
    local key = help_key(options)
    if not key or (mappings and mappings[mode] and mappings[mode][key] ~= nil) then
        return nil
    end
    return key .. " - help"
end

local action_order = {
    enter = 1,
    pin = 2,
    mark = 3,
    copy_path = 4,
    rename = 5,
    unload = 6,
    delete = 7,
    density = 8,
    cycle_sort = 9,
}

local function shared(label, ...)
    local keys = { ... }
    return { label = label, i = keys, n = keys }
end

M.inspect_key = "<C-o>"
M.acknowledge_key = "<C-a>"
M.completed_key = "<C-e>"
M.terminal_actions_key = "<C-]>"

function M.term_binding(mappings, options, mode, key)
    local mode_mappings = mappings and mappings[mode]
    return help_key(options) ~= key and not (mode_mappings and mode_mappings[key] ~= nil)
end

local function terminal_shortcut(mappings, options, label, key)
    local result = shared(label)
    for _, mode in ipairs({ "i", "n" }) do
        if M.term_binding(mappings, options, mode, key) then
            result[mode] = { key }
        end
    end
    return result
end

local function attention_row(mappings, options, action, key, configurable)
    local row =
        shared(action.available and action.label or (action.label .. " (" .. action.reason .. ")"))
    if action.available and (not configurable or help_key(options) ~= key) then
        for _, mode in ipairs({ "i", "n" }) do
            if
                not configurable
                or not mappings
                or not mappings[mode]
                or mappings[mode][key] == nil
            then
                row[mode] = { key }
            end
        end
    end
    return row
end

local function action_rows(kind, mappings, options, value, context, provider)
    local rows = {}
    if context == "term" then
        local data = value and value.data
        local bindings = { open = "<CR>", history = "<CR>", remove = "<C-d>" }
        local has_action = false
        for _, action in ipairs(terminals.actions(data)) do
            if action.available then
                has_action = true
                if action.id == "inspect" then
                    rows[#rows + 1] = terminal_shortcut(
                        mappings,
                        options,
                        terminals.action_text(action),
                        M.inspect_key
                    )
                else
                    rows[#rows + 1] = shared(terminals.action_text(action), bindings[action.id])
                end
            elseif data and data.kind == "persistent" and action.id == "remove" then
                rows[#rows + 1] =
                    shared(terminals.action_text(action) .. " (" .. action.reason .. ")")
            end
        end
        if has_action then
            rows[#rows + 1] =
                terminal_shortcut(mappings, options, "Terminal actions", M.terminal_actions_key)
        end
        if data and (not data.terminal or data.terminal.running ~= false) then
            rows[#rows + 1] = shared("Refresh selected terminal directory", "<C-r>")
        end
        local visibility = options and options.show_completed and "Hide completed"
            or "Show completed"
        rows[#rows + 1] = terminal_shortcut(mappings, options, visibility, M.completed_key)
        if value and value.agent_entry then
            local action = require("sess.ui.attention").actions(value.agent_entry).acknowledge
            rows[#rows + 1] = attention_row(mappings, options, action, M.acknowledge_key, true)
        end
        return rows
    end
    if provider and context ~= "ws" then
        local agent_actions = (context == "agent" or provider.can_inspect)
            and require("sess.ui.attention").actions(
                value and (value.agent_entry or (context == "agent" and value.data))
            )
        rows[1] = context == "agent"
                and attention_row(mappings, options, agent_actions.focus, "<CR>")
            or shared(provider.action, "<CR>")
        if context == "mark" then
            rows[2] = value
                    and value.provider == "mark"
                    and value.data
                    and shared("Clear selected mark (confirm)", "<C-d>")
                or shared("Clear selected mark (unavailable)")
        elseif context == "wt" then
            local reason = value and value.data and value.data.removal_restriction
            rows[2] = reason and shared("Remove unavailable (" .. reason .. ")")
                or shared("Remove selected worktree (confirm)", "<C-d>")
            rows[3] = shared("Refresh Git worktrees and branches", "<C-r>")
        end
        if agent_actions then
            rows[#rows + 1] =
                attention_row(mappings, options, agent_actions.inspect, M.inspect_key, true)
            rows[#rows + 1] =
                attention_row(mappings, options, agent_actions.acknowledge, M.acknowledge_key, true)
        end
        return rows
    end

    if context == "ws" and provider then
        rows[1] = shared(provider.action, "<CR>")
        rows[1].order = action_order.enter
    end
    local by_action = {}
    for _, mode in ipairs({ "i", "n" }) do
        local mode_mappings = mappings and mappings[mode] or {}
        if context == "ws" then
            local workspace_mappings = {}
            for key, action in pairs(mode_mappings) do
                if key ~= "<CR>" and actions.allows_context_mapping(context, action) then
                    workspace_mappings[key] = action
                end
            end
            mode_mappings = workspace_mappings
        elseif context == "ss" and mode_mappings["<CR>"] == nil then
            mode_mappings = vim.tbl_extend("keep", mode_mappings, { ["<CR>"] = actions.enter })
        end
        for _, item in ipairs(M.entries(kind, mode, { [mode] = mode_mappings }, options, value)) do
            local labels = by_action[item.action] or {}
            by_action[item.action] = labels
            local row = labels[item.label]
            if not row then
                row = {
                    label = item.label,
                    i = {},
                    n = {},
                    order = action_order[item.id] or math.huge,
                }
                rows[#rows + 1] = row
                labels[item.label] = row
            end
            row[mode][#row[mode] + 1] = item.key
        end
    end
    table.sort(rows, function(a, b)
        if a.order ~= b.order then
            return a.order < b.order
        end
        if a.label ~= b.label then
            return a.label < b.label
        end
        return (a.i[1] or a.n[1]) < (b.i[1] or b.n[1])
    end)
    return rows
end

local function pad(text, width)
    return text .. string.rep(" ", width - display_width(text))
end

local function shortcut_lines(title, rows, width)
    local label_width = display_width(title)
    local insert_width, normal_width, shared_width = 6, 6, 3
    local split_modes = false
    for _, row in ipairs(rows) do
        row.insert = table.concat(row.i, ", ")
        row.normal = table.concat(row.n, ", ")
        label_width = math.max(label_width, display_width(row.label))
        if row.insert == row.normal then
            shared_width = math.max(shared_width, display_width(row.insert))
        else
            split_modes = true
            insert_width = math.max(insert_width, display_width(row.insert))
            normal_width = math.max(normal_width, display_width(row.normal))
        end
    end

    local key_width = split_modes and math.max(shared_width + 7, insert_width + 2 + normal_width)
        or shared_width
    local columns = label_width + 2 + key_width <= width
    local lines = { title }
    if columns then
        local header = split_modes and (pad("Insert", insert_width) .. "  Normal") or "Key"
        lines[1] = pad(title, label_width) .. "  " .. header
    end
    for _, row in ipairs(rows) do
        if row.insert == row.normal then
            local key = split_modes and (row.insert .. " (both)") or row.insert
            if columns then
                lines[#lines + 1] = pad(row.label, label_width) .. "  " .. key
            else
                lines[#lines + 1] = row.label
                lines[#lines + 1] = "  " .. key
            end
        elseif columns then
            local keys = row.normal == "" and row.insert
                or (pad(row.insert, insert_width) .. "  " .. row.normal)
            lines[#lines + 1] = pad(row.label, label_width) .. "  " .. keys
        else
            lines[#lines + 1] = row.label
            if row.insert ~= "" then
                lines[#lines + 1] = "  Insert  " .. row.insert
            end
            if row.normal ~= "" then
                lines[#lines + 1] = "  Normal  " .. row.normal
            end
        end
    end
    return lines
end

function M.lines(kind, mappings, options, value, width, context, provider)
    width = width or 68
    local rows = action_rows(kind, mappings, options, value, context, provider)
    local lines = #rows > 0 and shortcut_lines("Actions", rows, width)
        or { "Actions", "  No actions available for this row" }
    local headings = { 1 }
    if not context then
        return lines, headings
    end

    local function append_section(section)
        lines[#lines + 1] = ""
        headings[#headings + 1] = #lines + 1
        vim.list_extend(lines, section)
    end

    if context == "term" and value and value.provider == "term" and value.data and provider then
        local details = { "Selected terminal" }
        for _, line in
            ipairs(provider.details(value.data, value.reported_directory, value.agent_entry))
        do
            details[#details + 1] = "  " .. line
        end
        details[#details + 1] = ""
        headings = { 1, #details + 1 }
        lines = vim.list_extend(details, lines)
    end

    append_section({ "Search" })
    if provider then
        lines[#lines + 1] = "  " .. table.concat(provider.filters, "=  ") .. "="
    else
        vim.list_extend(lines, {
            "  name=  path=  cwd=  mark=  pinned=  last=",
            "  current=  active=  agent=  status=  info=  @a",
            "  e.g. agent=pi status=working",
        })
    end
    if not (options and options.attention) then
        append_section(shortcut_lines("Contexts", {
            shared("Next context", "<Tab>"),
            shared("Previous context", "<S-Tab>"),
            shared("Return to Sessions if query is empty", "<BS>"),
        }, width))
        lines[#lines + 1] = "  Prefixes: " .. table.concat(query.prefixes(), "  ")
    end

    local picker_keys = { shared("Clear query", "<C-u>") }
    for _, binding in ipairs({
        { "Select next item", "<C-n>" },
        { "Select previous item", "<C-p>" },
    }) do
        local item = shared(binding[1], binding[2])
        for _, mode in ipairs({ "i", "n" }) do
            local action = mappings and mappings[mode] and mappings[mode][binding[2]]
            if action ~= nil and actions.allows_context_mapping(context, action) then
                item[mode] = {}
            end
        end
        if #item.i > 0 or #item.n > 0 then
            picker_keys[#picker_keys + 1] = item
        end
    end
    if context == "ss" or context == "ws" then
        picker_keys[#picker_keys + 1] =
            shared("Complete directory when browsing paths", "<Tab>", "<C-l>")
    end
    append_section(shortcut_lines("Picker keys", picker_keys, width))
    return lines, headings
end

local open_popups = {}

local function suspend_picker_close(prompt_bufnr)
    local ok, autocmds = pcall(vim.api.nvim_get_autocmds, {
        group = "PickerInsert",
        event = "BufLeave",
        buffer = prompt_bufnr,
    })
    if not ok or #autocmds == 0 then
        return false
    end
    pcall(vim.api.nvim_clear_autocmds, {
        group = "PickerInsert",
        event = "BufLeave",
        buffer = prompt_bufnr,
    })
    return true
end

local function restore_picker_close(prompt_bufnr)
    if not vim.api.nvim_buf_is_valid(prompt_bufnr) then
        return
    end
    pcall(vim.api.nvim_create_autocmd, "BufLeave", {
        buffer = prompt_bufnr,
        group = "PickerInsert",
        nested = true,
        once = true,
        callback = function()
            require("telescope.pickers").on_close_prompt(prompt_bufnr)
        end,
    })
end

local function close_popup(prompt_bufnr, resume_insert)
    local popup = open_popups[prompt_bufnr]
    if not popup then
        return
    end
    open_popups[prompt_bufnr] = nil
    if popup.win and vim.api.nvim_win_is_valid(popup.win) then
        vim.api.nvim_win_close(popup.win, true)
    end
    if popup.buf and vim.api.nvim_buf_is_valid(popup.buf) then
        vim.api.nvim_buf_delete(popup.buf, { force = true })
    end
    if popup.origin and vim.api.nvim_win_is_valid(popup.origin) then
        pcall(vim.api.nvim_set_current_win, popup.origin)
    end
    if popup.picker_close_suspended then
        restore_picker_close(prompt_bufnr)
    end
    local insert_col = popup.insert_col
    if not resume_insert or not insert_col or vim.api.nvim_get_current_buf() ~= prompt_bufnr then
        return
    end
    -- Normal mode clamps a cursor that was past the last character.
    if insert_col >= #vim.api.nvim_get_current_line() then
        vim.cmd.startinsert({ bang = true })
    else
        local row = vim.api.nvim_win_get_cursor(0)[1]
        vim.api.nvim_win_set_cursor(0, { row, insert_col })
        vim.cmd.startinsert()
    end
end

local function show_popup(prompt_bufnr, title, lines, section_headings, max_width)
    close_popup(prompt_bufnr)
    local width = 24
    for _, line in ipairs(lines) do
        width = math.max(width, display_width(line))
    end
    width = math.min(width, max_width)
    local height = math.min(#lines, math.max(1, vim.o.lines - 4))
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    for _, index in ipairs(section_headings) do
        vim.api.nvim_buf_set_extmark(buf, headings, index - 1, 0, { line_hl_group = "Title" })
    end
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].modifiable = false
    local origin = vim.api.nvim_get_current_win()
    local popup = {
        buf = buf,
        origin = origin,
        insert_col = current_mode() == "i" and vim.api.nvim_win_get_cursor(origin)[2] or nil,
        picker_close_suspended = suspend_picker_close(prompt_bufnr),
    }
    open_popups[prompt_bufnr] = popup
    vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
        buffer = prompt_bufnr,
        once = true,
        callback = function()
            close_popup(prompt_bufnr)
        end,
    })
    local win = vim.api.nvim_open_win(buf, true, {
        relative = "editor",
        row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
        col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
        width = width,
        height = height,
        border = "rounded",
        title = width >= #title + 2 and (" " .. title .. " ") or " Sess ",
        footer = width >= 24 and " q / Esc back to picker " or " q/Esc ",
        style = "minimal",
    })
    popup.win = win
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
    if popup.insert_col then
        vim.cmd.stopinsert()
    end
    local function dismiss()
        close_popup(prompt_bufnr, true)
    end
    for _, key in ipairs({ "q", "<Esc>" }) do
        vim.keymap.set({ "n", "i" }, key, dismiss, { buffer = buf, silent = true, nowait = true })
    end
    return popup
end

function M.show(prompt_bufnr, kind, mappings, options, context, provider, value)
    if not context then
        value = selected_value()
    end
    local max_width = math.min(68, math.max(1, vim.o.columns - 4))
    local lines, section_headings =
        M.lines(kind, mappings, options, value, max_width, context, provider)
    local title = "Sessions help"
    for _, item in ipairs(query.contexts) do
        if item.key == context then
            title = item.label .. " help"
            break
        end
    end
    show_popup(prompt_bufnr, title, lines, section_headings, max_width)
end

function M.show_terminal_actions(prompt_bufnr, descriptors, choose)
    local lines, choices = {}, {}
    for _, action in ipairs(descriptors) do
        if action.available then
            lines[#lines + 1], choices[#choices + 1] = terminals.action_text(action), action.id
        end
    end
    if #choices == 0 then
        return
    end
    local popup = show_popup(
        prompt_bufnr,
        "Terminal actions",
        lines,
        {},
        math.min(68, math.max(1, vim.o.columns - 4))
    )
    vim.keymap.set("n", "<CR>", function()
        local choice = choices[vim.api.nvim_win_get_cursor(popup.win)[1]]
        close_popup(prompt_bufnr, true)
        if choice then
            choose(choice)
        end
    end, { buffer = popup.buf, silent = true, nowait = true })
end

function M.show_inspect(prompt_bufnr, lines, title)
    show_popup(
        prompt_bufnr,
        title or "Inspect agent status",
        lines,
        {},
        math.min(68, math.max(1, vim.o.columns - 4))
    )
end

function M.help_key(options)
    return help_key(options)
end

return M
