local M = {}

local actions = require("telescope.actions")
local action_state = require("telescope.actions.state")

local api = require("sess.api")
local log = require("sess.log")
local path = require("sess.path")
local finders = require("telescope._extensions.sess.finders")
local layout = require("telescope._extensions.sess.layout")
local load_or_create = require("sess.ui.load_or_create")
local marks = require("sess.ui.marks")
local selection = require("telescope._extensions.sess.selection")
local preview = require("telescope._extensions.sess.preview")
local search = require("telescope._extensions.sess.search")
local clipboard = require("sess.ui.clipboard")
local session_delete = require("sess.ui.session_delete")
local switch_feedback = require("sess.ui.switch_feedback")

-- Telescope callbacks can outlive the keypress that started them (notably
-- vim.ui.input). Keep the guard in this adapter so a second mapping cannot
-- start a competing lifecycle operation while the first one is pending.
local pending_actions = {}
local pending_resume

function M.offer_resume(resume)
    if resume then
        pending_resume = resume
        log.info("Run :SessPickerResume to resume the search")
    end
end

function M.resume()
    if not pending_resume then
        log.info("No failed Sess picker search to resume")
        return false
    end
    local resume = pending_resume
    pending_resume = nil
    resume()
    return true
end

-- Capture before Telescope tears down the prompt and restores the editor.
function M.close_for_transition(prompt_bufnr, picker, value)
    local resume = picker and picker._sess_capture_resume and picker._sess_capture_resume(value)
    actions.close(prompt_bufnr)
    return resume
end

function M.transition_result(resume, ok, err, diagnostics)
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
        M.offer_resume(resume)
    end
end

-- Input, hydration, and lifecycle refreshes share the same sticky-error policy.
function M.clear_transient_action_status(picker)
    local status = picker and picker._sess_action_status
    if
        type(status) == "string"
        and not status:match("^Failed:")
        and not status:find("error", 1, true)
        and not status:find("diagnostic", 1, true)
    then
        picker._sess_action_status = nil
    end
end

-- Telescope refresh normally swaps its manager on the next input-loop turn,
-- but adapters and test doubles can mutate it before raising. Keep the
-- committed manager and rendered result rows available for rollback without
-- depending on private fields being present on every picker implementation.
local function capture_manager_fields(manager)
    if type(manager) ~= "table" then
        return nil
    end
    local ok, fields = pcall(function()
        local captured = {}
        for key, value in pairs(manager) do
            if type(value) == "table" then
                -- Keep row/entry identity intact while still copying manager
                -- containers that may be mutated in place during refresh.
                local array = true
                for child_key in pairs(value) do
                    if type(child_key) ~= "number" then
                        array = false
                        break
                    end
                end
                if array then
                    local copy = {}
                    for child_key, child_value in pairs(value) do
                        copy[child_key] = child_value
                    end
                    captured[key] = copy
                else
                    local copied, copy = pcall(vim.deepcopy, value)
                    captured[key] = copied and copy or value
                end
            else
                captured[key] = value
            end
        end
        return captured
    end)
    return ok and fields or nil
end

local function restore_manager_fields(manager, fields)
    if type(manager) ~= "table" or type(fields) ~= "table" then
        return
    end
    pcall(function()
        for key in pairs(manager) do
            manager[key] = nil
        end
        for key, value in pairs(fields) do
            manager[key] = value
        end
    end)
end

local function capture_refresh_prompt(picker)
    if not picker then
        return nil
    end
    if type(picker.get_prompt) == "function" then
        local ok, prompt = pcall(picker.get_prompt, picker)
        if ok and type(prompt) == "string" then
            return prompt
        end
    end
    if type(action_state.get_current_line) == "function" then
        local ok, prompt = pcall(action_state.get_current_line)
        if ok and type(prompt) == "string" then
            return prompt
        end
    end
    -- Keep lightweight picker fakes usable when they do not implement either
    -- Telescope prompt API.
    if type(picker.prompt) == "string" then
        return picker.prompt
    end
    local prompt_bufnr = picker.prompt_bufnr
    if type(prompt_bufnr) == "number" then
        local ok, prompt = pcall(function()
            if not vim.api.nvim_buf_is_valid(prompt_bufnr) then
                return nil
            end
            return vim.api.nvim_buf_get_lines(prompt_bufnr, 0, 1, false)[1]
        end)
        if ok and type(prompt) == "string" then
            return prompt
        end
    end
    return nil
end

local function capture_refresh_state(picker)
    local pending_selection = picker and picker._sess_pending_selection_restore
    local state = {
        finder = picker and picker.finder,
        manager = picker and picker.manager,
        manager_fields = capture_manager_fields(picker and picker.manager),
        multi = picker and picker._multi,
        selection_entry = picker and picker._selection_entry,
        selection_row = picker and picker._selection_row,
        pending_selection_restore = pending_selection,
        prompt_title = picker and picker.prompt_title,
        path_mode = picker and picker._sess_path_mode,
        prompt = capture_refresh_prompt(picker),
    }
    local literal = picker._sess_literal_prompt
    if
        literal
        and picker.prompt_bufnr
        and vim.api.nvim_buf_is_valid(picker.prompt_bufnr)
        and literal.tick == vim.api.nvim_buf_get_changedtick(picker.prompt_bufnr)
    then
        state.literal_prompt = literal.text
        state.prompt = literal.text
    end
    if pending_selection then
        state.pending_selection_fields = {
            finder = pending_selection.finder,
            key = vim.deepcopy(pending_selection.key),
        }
    end
    local prompt_border = picker
        and picker.layout
        and picker.layout.prompt
        and picker.layout.prompt.border
    if prompt_border then
        -- A nil title is meaningful: rollback must clear a candidate title
        -- introduced by a partially failed refresh.
        state.border_title_present = true
        state.border_title = prompt_border.title
    end
    if picker and type(picker.get_selection) == "function" then
        local ok, selected = pcall(picker.get_selection, picker)
        if ok then
            state.selected = selected
        end
    end
    local results_bufnr = picker and picker.results_bufnr
    if type(results_bufnr) == "number" then
        local valid, is_valid = pcall(vim.api.nvim_buf_is_valid, results_bufnr)
        if valid and is_valid then
            local ok, rows = pcall(vim.api.nvim_buf_get_lines, results_bufnr, 0, -1, false)
            if ok then
                state.rows = rows
            end
        end
    end
    local results_win = picker and picker.results_win
    if type(results_win) == "number" then
        local valid, is_valid = pcall(vim.api.nvim_win_is_valid, results_win)
        if valid and is_valid then
            local ok, cursor = pcall(vim.api.nvim_win_get_cursor, results_win)
            if ok then
                state.cursor = cursor
            end
        end
    end
    return state
end

local function restore_refresh_state(picker, state)
    if not picker or not state then
        return
    end
    picker.finder = state.finder
    if state.manager ~= nil or picker.manager ~= nil then
        picker.manager = state.manager
    end
    restore_manager_fields(state.manager, state.manager_fields)
    picker._multi = state.multi
    picker._selection_entry = state.selection_entry
    picker._selection_row = state.selection_row
    picker._sess_pending_selection_restore = state.pending_selection_restore
    if state.pending_selection_restore and state.pending_selection_fields then
        state.pending_selection_restore.finder = state.pending_selection_fields.finder
        state.pending_selection_restore.key = state.pending_selection_fields.key
    end
    picker.prompt_title = state.prompt_title
    picker._sess_path_mode = state.path_mode
    local prompt_border = picker.layout and picker.layout.prompt and picker.layout.prompt.border
    if prompt_border and state.border_title_present then
        pcall(prompt_border.change_title, prompt_border, state.border_title)
    end
    if state.prompt ~= nil then
        local restored = false
        if type(picker.set_prompt) == "function" then
            restored = pcall(picker.set_prompt, picker, state.prompt)
        end
        if not restored and picker.prompt ~= nil then
            -- Lightweight picker fakes may expose only a prompt field.
            restored = pcall(function()
                picker.prompt = state.prompt
            end)
        end
        if not restored and type(picker.prompt_bufnr) == "number" then
            pcall(function()
                if vim.api.nvim_buf_is_valid(picker.prompt_bufnr) then
                    vim.api.nvim_buf_set_lines(picker.prompt_bufnr, 0, 1, false, { state.prompt })
                end
            end)
        end
        if state.literal_prompt and vim.api.nvim_buf_is_valid(picker.prompt_bufnr) then
            -- Rollback rewrites the buffer without making the query new input.
            picker._sess_literal_prompt = {
                text = state.literal_prompt,
                tick = vim.api.nvim_buf_get_changedtick(picker.prompt_bufnr),
            }
        end
    end

    if state.rows ~= nil and type(picker.results_bufnr) == "number" then
        pcall(function()
            if vim.api.nvim_buf_is_valid(picker.results_bufnr) then
                vim.api.nvim_buf_set_lines(picker.results_bufnr, 0, -1, false, state.rows)
            end
        end)
    end
    if state.cursor ~= nil and type(picker.results_win) == "number" then
        pcall(function()
            if vim.api.nvim_win_is_valid(picker.results_win) then
                vim.api.nvim_win_set_cursor(picker.results_win, state.cursor)
            end
        end)
    end

    local key = selection.key(state.selected and (state.selected.value or state.selected))
    if key then
        pcall(selection.restore, picker, state.finder, key)
    end
    -- Preserve the exact Telescope entry object when an adapter exposed one;
    -- selection.restore above is still needed to redraw real picker rows.
    picker._selection_entry = state.selection_entry
    picker._selection_row = state.selection_row
    if state.selection_entry ~= nil then
        pcall(function()
            require("telescope.state").set_global_key("selected_entry", state.selection_entry)
        end)
    end
end

local function current_picker(prompt_bufnr)
    local ok, picker = pcall(action_state.get_current_picker, prompt_bufnr)
    return ok and picker or nil
end

local function begin_action(prompt_bufnr)
    local picker = current_picker(prompt_bufnr)
    if pending_actions[prompt_bufnr] or (picker and picker._sess_action_pending) then
        return nil, false
    end
    local token = {}
    pending_actions[prompt_bufnr] = token
    if picker then
        picker._sess_action_pending = true
        picker._sess_action_status = "Working..."
    end
    return picker, true, token
end

local function finish_action(prompt_bufnr, picker, status)
    pending_actions[prompt_bufnr] = nil
    if picker then
        picker._sess_action_pending = false
        local current_status = picker._sess_action_status
        -- report_result records the actionable operation error (or diagnostic
        -- summary); generic completion labels must not erase it.
        if
            (
                status == "Failed"
                and type(current_status) == "string"
                and current_status:match("^Failed:")
            )
            or (status == "Done" and type(current_status) == "string" and current_status ~= "Working..." and current_status ~= "Done")
            or (status == "Focused agent" and current_status == "Done with diagnostics")
        then
            return
        end
        picker._sess_action_status = status
    end
end

-- Refreshes shared by picker hydration, resize, and lifecycle actions must not
-- leave Telescope half-switched when a finder or renderer raises after mutating
-- its manager. Keep this transaction independent of prompt-buffer lookup so
-- background hydration can use the same rollback path.
function M.transactional_refresh(picker, next_finder, key)
    if not picker or type(picker.refresh) ~= "function" or picker._sess_refreshing then
        return false
    end
    local rollback = capture_refresh_state(picker)
    picker._sess_refreshing = true
    selection.queue(picker, next_finder, key)
    local ok = pcall(function()
        picker:refresh(next_finder, { reset_prompt = false })
        if not selection.is_attached(picker) then
            selection.restore_pending(picker)
        end
    end)
    if not ok then
        selection.cancel(picker)
        restore_refresh_state(picker, rollback)
    end
    picker._sess_refreshing = false
    return ok
end

---@param prompt_bufnr number
---@param finder table|nil
---@param key table|nil
---@return boolean
local function refresh(prompt_bufnr, finder, key)
    local picker = current_picker(prompt_bufnr)
    if not picker or type(picker.refresh) ~= "function" or picker._sess_refreshing then
        return false
    end
    if type(picker._sess_invalidate_finder_hydration) == "function" then
        picker._sess_invalidate_finder_hydration()
    end
    M.clear_transient_action_status(picker)
    if not key then
        local ok, selected = pcall(action_state.get_selected_entry)
        key = ok and selection.key(selected and selected.value)
    end
    preview.invalidate(picker)
    local display_opts = {
        available_width = layout.available_width(picker),
        result_width = layout.result_width(picker),
        mode = picker._sess_display_mode,
    }
    local next_finder = finder
    if not next_finder and picker._sess_context == "ws" and picker._sess_workspace_finder then
        next_finder = picker._sess_workspace_finder()
    end
    if picker._sess_path_mode then
        -- Path rows reuse their session/mark index while typing. Lifecycle
        -- actions may change that index, so force the next path refresh to
        -- take a fresh snapshot.
        picker._sess_directory_context = nil
    end
    if not next_finder and picker._sess_path_mode then
        local ok, prompt = pcall(action_state.get_current_line)
        next_finder = finders.generate_directory_finder(
            ok and prompt or "",
            display_opts,
            nil,
            nil,
            picker._sess_search_options
        )
    end
    next_finder = next_finder
        or finders.generate_new_finder(display_opts, nil, nil, picker._sess_search_options)
    -- Mutations redraw the preview and rows without discarding user input. The
    -- shared transaction also protects background hydration and resize paths.
    return M.transactional_refresh(picker, next_finder, key)
end

function M.cancel_action(picker)
    if picker and picker.prompt_bufnr and pending_actions[picker.prompt_bufnr] then
        finish_action(picker.prompt_bufnr, picker, "Cancelled")
    end
end

local function action_is_current(prompt_bufnr, picker, token)
    return pending_actions[prompt_bufnr] == token
        and (
            not picker
            or not picker._sess_picker_closed and current_picker(prompt_bufnr) == picker
        )
end

local function report_result(picker, ok, err, diagnostics)
    if not ok then
        log.error(err)
        if picker then
            picker._sess_action_status = "Failed: " .. tostring(err)
        end
        return false
    end
    log.diagnostics(diagnostics)
    if picker then
        picker._sess_action_status = #(diagnostics or {}) > 0 and "Done with diagnostics" or "Done"
    end
    return true
end

---@return Sess.TelescopeSessionEntry | nil
local function selected_value()
    local selected = action_state.get_selected_entry()
    if not selected then
        return nil
    end

    return selected.value
end

local function resolve_session(value)
    local ok, err, item = api.session.get(value)
    if not ok then
        return nil, err
    end
    if
        item.metadata.created_at ~= value.metadata.created_at
        or item.metadata.cwd ~= value.metadata.cwd
    then
        return nil, "selected session changed"
    end
    return item
end

local function selected_path(value)
    if not value then
        return nil
    end
    if value.directory then
        return value.path
    end
    return value.metadata and value.metadata.cwd or nil
end

---@param prompt_bufnr number
---@param value? Sess.TelescopeSessionEntry
---@return nil
function M.enter(prompt_bufnr, value)
    value = value or selected_value()
    if not value then
        return
    end
    local picker, started = begin_action(prompt_bufnr)
    if not started then
        return
    end

    local resume = M.close_for_transition(prompt_bufnr, picker, value)

    local ok, err, item, diagnostics, created
    if value.directory then
        ok, err, item, diagnostics, created = load_or_create.run(value.path)
    elseif value.id == nil then
        ok, err, item, diagnostics = api.session.create(value.metadata.cwd)
        created = ok
    else
        ok, err, item, diagnostics = api.session.load(value.id)
    end

    M.transition_result(resume, ok, err, diagnostics)
    if ok and created then
        log.info("Current session: " .. item.metadata.name)
    elseif ok then
        switch_feedback.session(item)
    end
    finish_action(prompt_bufnr, picker, ok and "Done" or "Failed")
end

---@param prompt_bufnr number
---@return nil
function M.cycle_sort(prompt_bufnr)
    local picker = current_picker(prompt_bufnr)
    if not picker or picker._sess_refreshing or picker._sess_action_pending then
        return
    end
    local previous_options = picker._sess_search_options
    local options = previous_options or {}
    local previous_mode = picker._sess_sort_mode or options.sort or "default"
    local next_mode = search.next_sort(previous_mode)
    local next_options = vim.tbl_deep_extend("force", {}, options, { sort = next_mode })
    local selected = action_state.get_selected_entry()
    local selected_key = selection.key(selected and selected.value)
    local previous_status = picker._sess_action_status
    local previous_sort = picker._sess_sort_mode
    local refreshed
    local ok = pcall(function()
        picker._sess_search_options = next_options
        picker._sess_sort_mode = next_mode
        refreshed = refresh(prompt_bufnr, nil, selected_key)
    end)
    if not ok or not refreshed then
        -- refresh() rolls back rendered state; this restores the sort state that
        -- describes that still-committed view, including any prior diagnostic.
        picker._sess_search_options = previous_options
        picker._sess_sort_mode = previous_sort
        picker._sess_action_status = previous_status
        return
    end
    picker._sess_action_status = "Sort: " .. next_mode
end

function M.toggle_display(prompt_bufnr)
    local picker = current_picker(prompt_bufnr)
    if not picker or picker._sess_refreshing or picker._sess_action_pending then
        return
    end
    local config = require("telescope._extensions.sess.config")
    local display = config.values.display or {}
    local current = picker._sess_display_mode
        or layout.display_mode(display, layout.result_width(picker))
    local previous_mode = picker._sess_display_mode
    picker._sess_display_mode = current == "compact" and "detailed" or "compact"
    local selected = action_state.get_selected_entry()
    if not refresh(prompt_bufnr, nil, selection.key(selected and selected.value)) then
        picker._sess_display_mode = previous_mode
    end
end

function M.show_action_help(prompt_bufnr, kind, mappings, options)
    local help = require("telescope._extensions.sess.help")
    if not kind or not mappings then
        local picker = action_state.get_current_picker(prompt_bufnr)
        kind = kind or (picker and picker._sess_help_kind) or "regular"
        mappings = mappings or (picker and picker._sess_help_mappings)
        options = options or (picker and picker._sess_help_options)
    end
    if mappings then
        help.show(prompt_bufnr, kind, mappings, options or {})
    end
end

function M.copy_path(prompt_bufnr)
    local value = selected_value()
    local path = selected_path(value)
    if not path or path == "" then
        return
    end
    local picker, started = begin_action(prompt_bufnr)
    if not started then
        return
    end

    local ok, message = clipboard.copy_path(path)
    if not ok then
        report_result(picker, false, message)
        finish_action(prompt_bufnr, picker, "Failed")
        return
    end
    finish_action(prompt_bufnr, picker, message)
end

-- Descriptive aliases make the action useful to callers defining their own
-- mappings without coupling them to the footer wording.
M.copy_session_path = M.copy_path

-- Picker lifecycle hooks call this when the prompt/results windows disappear.
-- Keep cancellation here so asynchronous refreshes cannot retain an action
-- lock after Telescope has discarded the picker.
function M.on_picker_close(picker)
    if not picker then
        return
    end
    picker._sess_picker_closed = true
    selection.cancel(picker)
    finish_action(picker.prompt_bufnr, picker, "Cancelled")
end

function M.complete_path(prompt_bufnr)
    local value = selected_value()
    if not value or not value.directory or not value.prompt then
        return
    end

    local picker = action_state.get_current_picker(prompt_bufnr)
    local prompt = value.prompt
    if prompt:sub(-1) ~= "/" then
        prompt = prompt .. "/"
    end
    picker:set_prompt(prompt)
end

local function mutate_workspace(prompt_bufnr, value, deleting)
    local entry = value.data
    if value.directory or type(entry) ~= "table" or type(entry.identity) ~= "table" then
        return
    end
    local record = entry.record
    local anchor = type(record) == "table" and record.anchor
    if type(anchor) ~= "string" or anchor == "" then
        return
    end
    local picker, started, token = begin_action(prompt_bufnr)
    if not started then
        return
    end
    if deleting then
        local message = 'Delete saved workspace "'
            .. vim.fn.strtrans(anchor)
            .. '"?\n\n'
            .. "This removes only the workspace record, not its sessions or files."
        local confirmed = vim.fn.confirm(message, "&Yes\n&No", 2) == 1
        if not action_is_current(prompt_bufnr, picker, token) then
            return
        end
        if not confirmed then
            finish_action(prompt_bufnr, picker, "Cancelled")
            return
        end
    end
    local operation = deleting and api.workspace.delete or api.workspace.toggle_pin
    local ok, err, _, diagnostics = operation(anchor, entry.identity)
    local reported = report_result(picker, ok, err, diagnostics)
    finish_action(prompt_bufnr, picker, reported and "Done" or "Failed")
    -- Refresh rejected rows too: the next keypress must use the current identity.
    refresh(prompt_bufnr, nil, selection.key(value))
end

function M.delete_session(prompt_bufnr)
    local value = selected_value()
    if value and value.provider == "ws" then
        return mutate_workspace(prompt_bufnr, value, true)
    end
    local id = value and value.id
    if not id then
        return
    end
    local picker, started, token = begin_action(prompt_bufnr)
    if not started then
        return
    end
    local function alive()
        return action_is_current(prompt_bufnr, picker, token)
    end
    local function release_cancelled()
        if pending_actions[prompt_bufnr] == token then
            finish_action(prompt_bufnr, picker, "Cancelled")
        end
    end
    local plan, prepare_err = session_delete.prepare(value)
    if not plan then
        report_result(picker, false, prepare_err)
        finish_action(prompt_bufnr, picker, "Failed")
        return
    end
    local key = selection.key(value)
    if not session_delete.confirm(plan) or not alive() then
        release_cancelled()
        return
    end

    local ok, err, deleted, diagnostics = session_delete.execute(plan, alive)
    if ok then
        log.info(session_delete.success_message(deleted))
    end
    if err == "delete cancelled" then
        release_cancelled()
        return
    end
    if not alive() then
        -- A committed delete may itself have closed the picker. Still report
        -- its outcome, but do not touch the state of any newer action.
        report_result(nil, ok, err, diagnostics)
        release_cancelled()
        return
    end
    if not report_result(picker, ok, err, diagnostics) then
        finish_action(prompt_bufnr, picker, "Failed")
        return
    end

    local deleting_current = plan.membership == "current"
    finish_action(prompt_bufnr, picker, "Done")
    if deleting_current and #vim.fn.win_findbuf(prompt_bufnr) > 0 then
        actions.close(prompt_bufnr)
    elseif not deleting_current then
        refresh(prompt_bufnr, nil, key)
    end
end

---@param prompt_bufnr number
---@return nil
function M.unload_session(prompt_bufnr)
    local value = selected_value()
    if not (value and value.id) then
        return
    end
    local picker, started, token = begin_action(prompt_bufnr)
    if not started then
        return
    end
    local session, lookup_err = resolve_session(value)
    if not session then
        report_result(picker, false, lookup_err)
        finish_action(prompt_bufnr, picker, "Failed")
        return
    end
    local key = selection.key(value)
    local current = api.state.current()
    local unloading_current = current and current.id == session.id

    -- Close before capturing the current session so picker windows aren't saved.
    if unloading_current then
        actions.close(prompt_bufnr)
    end

    local ok, err, _, diagnostics = require("sess.ui.unload")(session, function()
        -- For the current session we closed the picker ourselves; the unload
        -- prompts are still active independently of that picker.
        return unloading_current or action_is_current(prompt_bufnr, picker, token)
    end)
    log.diagnostics(diagnostics)
    if not ok then
        if err == "unload cancelled" then
            log.info("Unload cancelled")
        else
            log.error(err)
        end
        if pending_actions[prompt_bufnr] == token then
            finish_action(
                prompt_bufnr,
                picker,
                err == "unload cancelled" and "Cancelled" or "Failed"
            )
        end
        return
    end

    if pending_actions[prompt_bufnr] ~= token then
        return
    end
    finish_action(prompt_bufnr, picker, "Done")
    if not unloading_current then
        refresh(prompt_bufnr, nil, key)
    end
end

---@param prompt_bufnr number
---@param value Sess.TelescopeSessionEntry|nil
---@return nil
function M.mark_session(prompt_bufnr, value)
    local session_id = value and value.id
    if not session_id then
        return
    end
    local picker, started, token = begin_action(prompt_bufnr)
    if not started then
        return
    end
    local key = selection.key(value)
    local function active()
        return action_is_current(prompt_bufnr, picker, token)
    end
    vim.ui.input({ prompt = "Mark (a-z, 0-9): " }, function(input)
        if not active() then
            return
        end
        if not input then
            finish_action(prompt_bufnr, picker, "Cancelled")
            return
        end
        local mark, parse_err = marks.parse(input)
        if not mark then
            log.error(parse_err)
            finish_action(prompt_bufnr, picker, "Failed")
            return
        end
        local item, lookup_err = resolve_session(value)
        if not item then
            report_result(picker, false, lookup_err)
            finish_action(prompt_bufnr, picker, "Failed")
            return
        end
        local ok, err, _, diagnostics = marks.assign(item, mark, active)
        if not active() then
            return
        end
        if err == "mark cancelled" then
            finish_action(prompt_bufnr, picker, "Cancelled")
            return
        end
        if not report_result(picker, ok, err, diagnostics) then
            finish_action(prompt_bufnr, picker, "Failed")
            return
        end
        finish_action(prompt_bufnr, picker, "Done")
        refresh(prompt_bufnr, nil, key)
    end)
end

function M.toggle_pin_session(prompt_bufnr)
    local value = selected_value()
    if value and value.provider == "ws" then
        return mutate_workspace(prompt_bufnr, value, false)
    end
    local id = value and value.id
    if not id then
        return
    end
    local picker, started = begin_action(prompt_bufnr)
    if not started then
        return
    end
    local key = selection.key(value)
    local ok, err, _, diagnostics = api.session.toggle_pin(id)
    if not report_result(picker, ok, err, diagnostics) then
        finish_action(prompt_bufnr, picker, "Failed")
        return
    end

    finish_action(prompt_bufnr, picker, "Done")
    refresh(prompt_bufnr, nil, key)
end

function M.clear_selected_mark(prompt_bufnr, value)
    local entry = value and value.provider == "mark" and value.data
    if not entry then
        return nil
    end
    local picker, started, token = begin_action(prompt_bufnr)
    if not started then
        return nil
    end
    local owner = entry.session.metadata.name
    local confirmed =
        vim.fn.confirm("Clear mark @" .. entry.mark .. " on " .. owner .. "?", "&Yes\n&No", 2)
    if not action_is_current(prompt_bufnr, picker, token) then
        return nil
    end
    if confirmed ~= 1 then
        finish_action(prompt_bufnr, picker, "Cancelled")
        return nil
    end

    local item, lookup_err = resolve_session(entry.session)
    if not item then
        report_result(picker, false, lookup_err)
        finish_action(prompt_bufnr, picker, "Failed")
        return false
    end
    local ok, err, _, diagnostics = api.session.clear_mark(entry.mark, { expected_id = entry.id })
    local success = report_result(picker, ok, err, diagnostics)
    finish_action(prompt_bufnr, picker, success and "Done" or "Failed")
    return success
end

function M.rename_session(prompt_bufnr)
    local value = selected_value()
    local id = value and value.id
    if not id then
        return
    end
    local picker, started, token = begin_action(prompt_bufnr)
    if not started then
        return
    end
    local key = selection.key(value)

    local metadata = value.metadata or {}
    vim.ui.input({
        prompt = "Enter Session Name: ",
        default = metadata.name or "",
    }, function(name)
        if not action_is_current(prompt_bufnr, picker, token) then
            return
        end
        if not name then
            finish_action(prompt_bufnr, picker, "Cancelled")
            return
        end

        name = vim.trim(name)
        if name == "" then
            finish_action(prompt_bufnr, picker, "Cancelled")
            return
        end

        local item, lookup_err = resolve_session(value)
        if not item then
            report_result(picker, false, lookup_err)
            finish_action(prompt_bufnr, picker, "Failed")
            return
        end
        local ok, err, _, diagnostics = api.session.rename(item, name)
        if not report_result(picker, ok, err, diagnostics) then
            finish_action(prompt_bufnr, picker, "Failed")
            return
        end

        finish_action(prompt_bufnr, picker, "Done")
        refresh(prompt_bufnr, nil, key)
    end)
end

function M.allows_context_mapping(context, action)
    if context == "ws" then
        return action == M.delete_session
            or action == M.toggle_pin_session
            or action == M.cycle_sort
            or action == M.toggle_display
    end
    return context == "ss"
end

return M
