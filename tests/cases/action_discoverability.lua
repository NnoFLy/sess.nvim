fixture.setup()

local next_selections = {}
package.loaded["telescope.actions"] = {
    close = function() end,
    move_selection_next = function(buf)
        next_selections[#next_selections + 1] = buf
    end,
}
local action_state = {
    get_selected_entry = function()
        return nil
    end,
}
package.loaded["telescope.actions.state"] = action_state
package.loaded["telescope.finders"] = {
    new_table = function(value)
        return value
    end,
}
package.loaded["telescope.config"] = {
    values = { generic_sorter = function() end },
}
package.loaded["telescope.previewers"] = {
    new_buffer_previewer = function(options)
        return options
    end,
}

local config = require("telescope._extensions.sess.config")
local actions = require("telescope._extensions.sess.actions")
local help = require("telescope._extensions.sess.help")
local action_help = { action_help = config.values.action_help }

assert(config.values.mappings.i["<C-y>"] == actions.copy_path)
assert(config.values.mappings.n["<C-y>"] == actions.copy_path)
local regular_entries = help.entries(
    "regular",
    "i",
    config.values.mappings,
    action_help,
    { id = "session", metadata = { cwd = "/tmp/session" } }
)
local function has_id(entries, id)
    for _, entry in ipairs(entries) do
        if entry.id == id then
            return true
        end
    end
    return false
end
assert(has_id(regular_entries, "copy_path"))

local global_regular_mappings = {
    i = {
        ["<C-g>"] = actions.toggle_display,
        ["<C-s>"] = actions.cycle_sort,
    },
}
local global_regular_entries = help.entries(
    "regular",
    "i",
    global_regular_mappings,
    action_help,
    { directory = true, path = "/tmp/new" }
)
assert(has_id(global_regular_entries, "density"))
assert(has_id(global_regular_entries, "cycle_sort"))
local copied
local original_setreg = vim.fn.setreg
vim.fn.setreg = function(register, value)
    copied = { register, value }
end
action_state.get_selected_entry = function()
    return { value = { id = "session", metadata = { cwd = "/complete/session/path" } } }
end
actions.copy_path(1)
assert(copied[1] == "+")
assert(copied[2] == "/complete/session/path")
vim.fn.setreg = original_setreg

action_state.get_selected_entry = function()
    return nil
end

assert(help.footer("regular", "i", config.values.mappings, action_help) == "? - help")
assert(help.footer("regular", "n", config.values.mappings, action_help) == "? - help")
assert(help.footer("regular", "i", config.values.mappings, action_help, {
    directory = true,
    path = "/tmp/new",
}) == "? - help")

local custom_action = function() end
local custom_mappings = { i = { ["<C-x>"] = custom_action }, n = {} }
assert(help.footer("regular", "i", custom_mappings, action_help) == "? - help")

assert(help.footer("regular", "i", { i = { ["?"] = actions.mark_session } }, action_help) == nil)

local function line_with(lines, text)
    for _, line in ipairs(lines) do
        if line:find(text, 1, true) then
            return line
        end
    end
    error("missing help text: " .. text)
end

local session_lines =
    help.lines("regular", config.values.mappings, action_help, { id = "session" }, 68, "ss")
assert(session_lines[1]:match("^Actions%s+Insert%s+Normal$"))
assert(session_lines[2]:match("^Load session / open directory%s+<CR> %(both%)$"))
assert(line_with(session_lines, "Copy session path"):match("<C%-y> %(both%)$"))
assert(line_with(session_lines, "Rename"):match("^Rename%s+<C%-r>%s+rr$"))
assert(line_with(session_lines, "agent=pi status=working"))
assert(line_with(session_lines, "ss:  term:  ws:"))
assert(line_with(session_lines, "Contexts"):match("^Contexts%s+Key$"))
assert(line_with(session_lines, "Next context"):match("^Next context%s+<Tab>$"))
assert(line_with(session_lines, "Picker keys"):match("^Picker keys%s+Key$"))
assert(line_with(session_lines, "Select next item"):match("^Select next item%s+<C%-n>$"))
assert(line_with(session_lines, "Complete directory when browsing paths"):match("%s<Tab>, <C%-l>$"))
local function section(lines, title)
    local start
    for i, line in ipairs(lines) do
        if line == title or line:sub(1, #title + 2) == title .. "  " then
            start = i
            break
        end
    end
    assert(start, "missing section: " .. title)
    local result = {}
    for i = start + 1, #lines do
        if lines[i] == "" then
            break
        end
        result[#result + 1] = lines[i]
    end
    return result
end
assert(not table.concat(section(session_lines, "Search"), "\n"):find("<C-u>", 1, true))
assert(
    line_with(section(session_lines, "Picker keys"), "Clear query"):match("^Clear query%s+<C%-u>$")
)

local narrow =
    help.lines("regular", config.values.mappings, action_help, { id = "session" }, 28, "ss")
fixture.equal("Actions", narrow[1])
fixture.equal("  Insert  <C-r>", line_with(narrow, "Insert  <C-r>"))
fixture.equal("  Normal  rr", line_with(narrow, "Normal  rr"))
local narrow_contexts = section(narrow, "Contexts")
fixture.equal("Next context", narrow_contexts[1])
fixture.equal("  <Tab>", narrow_contexts[2])
local narrow_keys = section(narrow, "Picker keys")
fixture.equal("Clear query", narrow_keys[1])
fixture.equal("  <C-u>", narrow_keys[2])
fixture.equal("Select next item", narrow_keys[3])
fixture.equal("  <C-n>", narrow_keys[4])

local directory = table.concat(
    help.lines("regular", config.values.mappings, action_help, { directory = true }, 68, "ss"),
    "\n"
)
assert(directory:find("Copy session path", 1, true))
assert(not directory:find("Rename", 1, true))

local marks_provider = { filters = {}, action = "Jump to marked session" }
local empty_marks = help.lines("regular", {}, action_help, nil, 68, "mark", marks_provider)
assert(line_with(empty_marks, "Clear selected mark (unavailable)"))
assert(not table.concat(empty_marks, "\n"):find("<C-d>", 1, true))
local selected_mark = { provider = "mark", data = {} }
local mark_lines = help.lines("regular", {}, action_help, selected_mark, 68, "mark", marks_provider)
assert(line_with(mark_lines, "Clear selected mark (confirm)"):find("<C-d>", 1, true))

local worktree_lines = help.lines("regular", {}, action_help, nil, 68, "wt", {
    filters = { "branch", "path", "status" },
    action = "Open or create worktree",
})
assert(worktree_lines[1]:match("^Actions%s+Key$"))
assert(worktree_lines[2]:match("^Open or create worktree%s+<CR>$"))
assert(line_with(worktree_lines, "<C-r>"):find("Refresh Git worktrees and branches", 1, true))
assert(line_with(worktree_lines, "branch=  path=  status="))
assert(line_with(worktree_lines, "Picker keys"):match("^Picker keys%s+Key$"))
assert(line_with(worktree_lines, "Select next item"):match("^Select next item%s+<C%-n>$"))
assert(not table.concat(worktree_lines, "\n"):find("<C-l>", 1, true))

local overrides = {
    i = { ["<CR>"] = custom_action, ["<C-n>"] = custom_action, ["<C-p>"] = false },
    n = { ["<CR>"] = false, ["<C-n>"] = false, ["<C-p>"] = custom_action },
}
local overridden_lines = help.lines("regular", overrides, action_help, nil, 68, "ss")
local override_text = table.concat(overridden_lines, "\n")
assert(not override_text:find("Load session", 1, true))
assert(not override_text:find("Select next item", 1, true))
assert(not override_text:find("Select previous item", 1, true))
assert(line_with(overridden_lines, "Run action"):find("<CR>", 1, true))

local workspace_lines = help.lines("regular", overrides, action_help, nil, 68, "ws", {
    filters = { "path", "session" },
    action = "Switch to workspace",
})
assert(line_with(workspace_lines, "Picker keys"):match("^Picker keys%s+Key$"))
assert(line_with(workspace_lines, "Select next item"):match("^Select next item%s+<C%-n>$"))
assert(line_with(workspace_lines, "Select previous item"):match("^Select previous item%s+<C%-p>$"))
assert(line_with(workspace_lines, "Switch to workspace"):match("^Switch to workspace%s+<CR>$"))

local workspace_sort_lines = help.lines(
    "regular",
    {
        i = { ["<C-n>"] = actions.cycle_sort },
        n = { ["<C-n>"] = custom_action },
    },
    action_help,
    nil,
    28,
    "ws",
    {
        filters = { "path", "session" },
        action = "Switch to workspace",
    }
)
local workspace_sort_text = table.concat(workspace_sort_lines, "\n")
assert(workspace_sort_text:find("Select next item\n  Normal  <C-n>", 1, true))
assert(workspace_sort_text:find("Cycle sort mode\n  Insert  <C-n>", 1, true))

local same_label_lines = help.lines("regular", {
    i = { ["<C-x>"] = actions.mark_session },
    n = { ["<C-x>"] = actions.rename_session },
}, { action_help = { descriptions = { ["<C-x>"] = "Same label" } } })
assert(same_label_lines[2]:match("^Same label%s+<C%-x>$"))
assert(same_label_lines[3]:match("^Same label%s+<C%-x>$"))
assert(not same_label_lines[2]:find("(both)", 1, true))
assert(same_label_lines[3]:find("<C-x>", 1, true) > same_label_lines[2]:find("<C-x>", 1, true))

-- Help remains a single, stable hint regardless of the picker width.
local original_columns = vim.o.columns
vim.o.columns = 12
assert(help.footer("regular", "i", config.values.mappings, action_help) == "? - help")
vim.o.columns = original_columns

-- Telescope closes a picker on BufLeave. Sess suspends that ownership before
-- entering the help popup, so the prompt remains available while help is open.
local prompt_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_open_win(prompt_buf, true, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 24,
    height = 3,
})
vim.api.nvim_create_augroup("PickerInsert", { clear = true })
local closed_prompt
package.loaded["telescope.pickers"] = {
    on_close_prompt = function(buf)
        closed_prompt = buf
    end,
}
vim.api.nvim_create_autocmd("BufLeave", {
    group = "PickerInsert",
    buffer = prompt_buf,
    callback = function()
        vim.api.nvim_buf_delete(prompt_buf, { force = true })
    end,
})
help.show(prompt_buf, "regular", {}, action_help, "ws", {
    filters = { "path", "session" },
    action = "Switch to workspace",
})
assert(vim.api.nvim_buf_is_valid(prompt_buf))
local popup = vim.api.nvim_get_current_win()
local popup_config = vim.api.nvim_win_get_config(popup)
fixture.equal(" Workspaces help ", popup_config.title[1][1])
fixture.equal(" q / Esc back to picker ", popup_config.footer[1][1])
assert(vim.wo[popup].wrap)
local help_buf = vim.api.nvim_win_get_buf(popup)
local buffer_lines = vim.api.nvim_buf_get_lines(help_buf, 0, -1, false)
local highlighted = {}
for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(help_buf, -1, 0, -1, { details = true })) do
    if mark[4].line_hl_group == "Title" then
        local line = buffer_lines[mark[2] + 1]
        highlighted[#highlighted + 1] = line:match("^(.-)  ") or line
    end
end
fixture.equal({ "Actions", "Search", "Contexts", "Picker keys" }, highlighted)
vim.fn.maparg("q", "n", false, true).callback()
assert(not vim.api.nvim_win_is_valid(popup))
fixture.equal(prompt_buf, vim.api.nvim_get_current_buf())
vim.api.nvim_buf_delete(prompt_buf, { force = true })
fixture.equal(prompt_buf, closed_prompt)

-- A configured action owns its key in that mode; help is only installed in
-- the mode where the key remains free.
local picker_options = {}
local created_picker
package.loaded["telescope.pickers"] = {
    new = function(options)
        picker_options[#picker_options + 1] = options
        created_picker = { find = function() end }
        return created_picker
    end,
}
local pickers = require("telescope._extensions.sess.pickers")
config.setup({ mappings = { i = { ["?"] = actions.mark_session } } })
pickers.sess()
local mapped = {}
picker_options[1].attach_mappings(1, function(mode, key, callback)
    mapped[mode .. ":" .. key] = callback
end)
assert(type(mapped["i:?"]) == "function")
assert(type(mapped["n:?"]) == "function")
mapped["i:<C-n>"](11)
mapped["n:<C-n>"](12)
fixture.equal({ 11, 12 }, next_selections)

-- Keep the context/help hint visible alongside an operation failure.
created_picker.manager = {
    num_results = function()
        return 3
    end,
}
created_picker._sess_search_options = vim.tbl_deep_extend(
    "force",
    {},
    created_picker._sess_search_options or {},
    { sort = "name" }
)
created_picker._sess_action_status = "Failed: write failed"
assert(picker_options[1].get_status_text():find("Failed: write failed", 1, true))
assert(picker_options[1].get_status_text():find("<Tab> contexts", 1, true))

-- Input and action refreshes must agree on which status messages are sticky.
for _, case in ipairs({
    { "Done", false },
    { "Working...", false },
    { "Sort: name", false },
    { "Failed: write failed", true },
    { "operation error", true },
    { "Done with diagnostics", true },
}) do
    local status = case[1]
    local expected = case[2] and status or nil
    local action_picker = { _sess_action_status = status }
    actions.clear_transient_action_status(action_picker)
    fixture.equal(expected, action_picker._sess_action_status)
    created_picker._sess_action_status = status
    picker_options[1].on_input_filter_cb("sessions")
    fixture.equal(expected, created_picker._sess_action_status)
end
-- Missing pickers/statuses are valid during initialization and teardown.
actions.clear_transient_action_status(nil)
actions.clear_transient_action_status({})
local non_string_status = { _sess_action_status = false }
actions.clear_transient_action_status(non_string_status)
assert(non_string_status._sess_action_status == false)

config.setup({ action_help = { key = false, footer = false } })
assert(help.help_key({ action_help = config.values.action_help }) == nil)
assert(help.footer("regular", "i", config.values.mappings, {
    action_help = config.values.action_help,
}) == nil)

config.setup({ action_help = false })
assert(help.help_key({ action_help = false }) == nil)
assert(help.footer("regular", "i", config.values.mappings, { action_help = false }) == nil)

local replacement = function() end
config.setup({ mappings = { i = { ["<C-y>"] = replacement } } })
assert(config.values.mappings.i["<C-y>"] == replacement)

-- Sort cycling is generated for the session picker without replacing configured
-- mappings or explicit disablement.
config.setup({ search = { cycle_sort = true } })
pickers.sess()
local sort_picker_options = picker_options[#picker_options]
local sort_mapped = {}
sort_picker_options.attach_mappings(1, function(mode, key, callback)
    sort_mapped[mode .. ":" .. key] = callback
end)
assert(type(sort_mapped["i:<C-s>"]) == "function")
assert(type(sort_mapped["n:<C-s>"]) == "function")
local sort_footer = help.footer(
    "regular",
    "i",
    { i = { ["<C-s>"] = actions.cycle_sort } },
    { action_help = { enabled = true, footer = true, key = "?" } }
)
assert(sort_footer == "? - help")
config.setup({
    search = { cycle_sort = true },
    mappings = { i = { ["<C-s>"] = false } },
})
pickers.sess()
local disabled_sort_options = picker_options[#picker_options]
local disabled_mapped = {}
disabled_sort_options.attach_mappings(1, function(mode, key, callback)
    disabled_mapped[mode .. ":" .. key] = callback
end)
assert(disabled_mapped["i:<C-s>"] == nil)
assert(type(disabled_mapped["n:<C-s>"]) == "function")

-- A failed regular sort refresh must leave the displayed finder and status
-- state describing the previous sort mode.
local finders = require("telescope._extensions.sess.finders")
local original_generate_new = finders.generate_new_finder
local old_finder = { results = { "old" } }
local cycle_picker = {
    finder = old_finder,
    _sess_help_kind = "regular",
    _sess_search_options = { sort = "default" },
    _sess_sort_mode = "default",
    _sess_action_status = "Sort: default",
    prompt = "sort prompt",
    refresh = function(self, finder)
        -- Telescope adapters may partially commit the candidate before raising.
        self.finder = finder
        self._sess_search_options = { sort = "candidate" }
        self._sess_sort_mode = "candidate"
        self._sess_action_status = "candidate status"
        error("injected sort refresh failure")
    end,
}
action_state.get_current_picker = function()
    return cycle_picker
end
finders.generate_new_finder = function()
    return { results = { "new" } }
end
actions.cycle_sort(1)
assert(cycle_picker._sess_search_options.sort == "default")
assert(cycle_picker._sess_sort_mode == "default")
assert(cycle_picker.finder == old_finder)
assert(cycle_picker._sess_action_status == "Sort: default")
finders.generate_new_finder = original_generate_new

-- A failed density refresh must restore the mode describing the committed rows.
local display_picker = {
    finder = old_finder,
    _sess_display_mode = "detailed",
    refresh = function()
        error("injected density refresh failure")
    end,
}
action_state.get_current_picker = function()
    return display_picker
end
actions.toggle_display(1)
assert(display_picker._sess_display_mode == "detailed")

-- Workspace bindings keep the picker in its own context after a mutation.
local anchor = fixture.directory("managed-workspace")
local storage = require("sess.storage")
assert(storage.write_workspace(anchor, { version = 1, anchor = anchor, active_ids = {} }))
local workspace_query = "managed-workspace"
pickers.sess({ default_text = "ws: " .. workspace_query, search = { cycle_sort = { i = "<C-n>" } } })
created_picker.finder = created_picker._sess_workspace_finder()
created_picker.prompt = workspace_query
created_picker.refresh = function(self, finder, opts)
    assert(opts.reset_prompt == false)
    self.finder = finder
end
action_state.get_current_picker = function()
    return created_picker
end
action_state.get_selected_entry = function()
    local finder = created_picker.finder
    return finder.results[1] and finder.entry_maker(finder.results[1])
end
local workspace_mapped = {}
picker_options[#picker_options].attach_mappings(1, function(mode, key, callback)
    workspace_mapped[mode .. ":" .. key] = callback
end)
local stale_error = "Failed: saved workspace changed or is no longer available"
local function replace_workspace()
    local previous = created_picker.finder.results[1].identity
    assert(storage.write_workspace(anchor, { version = 1, anchor = anchor, active_ids = {} }))
    local ok, _, _, identity = storage.read_workspace(anchor)
    assert(ok and not vim.deep_equal(previous, identity))
    return identity
end
local function expect_rejected_mutation(identity)
    fixture.equal(stale_error, created_picker._sess_action_status)
    fixture.equal(false, created_picker._sess_action_pending)
    fixture.equal(workspace_query, created_picker.prompt)
    fixture.equal("ws", created_picker._sess_context)
    assert(vim.deep_equal(identity, created_picker.finder.results[1].identity))
    local ok, _, _, stored_identity = storage.read_workspace(anchor)
    assert(
        ok and vim.deep_equal(identity, stored_identity),
        "rejection must not retry the mutation"
    )
end
local replacement_identity = replace_workspace()
workspace_mapped["i:<M-p>"](1)
expect_rejected_mutation(replacement_identity)
workspace_mapped["i:<M-p>"](1)
assert(created_picker.finder.results[1].record.pinned)
workspace_mapped["i:<C-n>"](1)
assert(created_picker._sess_sort_mode == "recent")
workspace_mapped["n:<C-n>"](13)
fixture.equal({ 11, 12, 13 }, next_selections)
assert(created_picker.finder.results[1].record.anchor == anchor)
local confirm = vim.fn.confirm
vim.fn.confirm = function()
    return 2
end
workspace_mapped["i:<C-d>"](1)
assert(created_picker.finder.results[1].record.anchor == anchor)
local confirmations = 0
vim.fn.confirm = function()
    confirmations = confirmations + 1
    return 1
end
replacement_identity = replace_workspace()
workspace_mapped["n:dd"](1)
expect_rejected_mutation(replacement_identity)
fixture.equal(1, confirmations)
workspace_mapped["n:dd"](1)
fixture.equal(2, confirmations)
assert(#created_picker.finder.results == 0)
assert(not vim.uv.fs_stat(fixture.workspace_path(anchor)))

-- Invalid workspace payloads are ignored before taking the action lock.
local status = created_picker._sess_action_status
for _, data in ipairs({
    false,
    true,
    { record = { anchor = anchor } },
    { record = true, identity = {} },
    { record = { anchor = "" }, identity = {} },
}) do
    action_state.get_selected_entry = function()
        return { value = { provider = "ws", data = data or nil } }
    end
    workspace_mapped["i:<M-p>"](1)
    workspace_mapped["i:<C-d>"](1)
    fixture.equal(false, created_picker._sess_action_pending)
    fixture.equal(status, created_picker._sess_action_status)
    fixture.equal(2, confirmations)
end
vim.fn.confirm = confirm
