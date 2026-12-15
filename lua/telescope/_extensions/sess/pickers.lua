local pickers = require("telescope.pickers")
local action_state = require("telescope.actions.state")
local telescope_actions = require("telescope.actions")
local query = require("sess.ui.picker_query")
local api = require("sess.api")
local providers = require("telescope._extensions.sess.providers")
local log = require("sess.log")

local config = require("telescope._extensions.sess.config")
local finders = require("telescope._extensions.sess.finders")
local search = require("telescope._extensions.sess.search")
local actions = require("telescope._extensions.sess.actions")
local help = require("telescope._extensions.sess.help")
local preview = require("telescope._extensions.sess.preview")
local layout = require("telescope._extensions.sess.layout")
local selection = require("telescope._extensions.sess.selection")
local path = require("sess.ui.path")
local state = require("sess.api").state

local function add_cycle_sort_mapping(mappings, search_options)
    local cycle_sort = search_options and search_options.cycle_sort
    local cycle_keys = {}
    if cycle_sort == true then
        cycle_keys.i, cycle_keys.n = "<C-s>", "<C-s>"
    elseif type(cycle_sort) == "string" then
        cycle_keys.i, cycle_keys.n = cycle_sort, cycle_sort
    elseif type(cycle_sort) == "table" then
        cycle_keys.i, cycle_keys.n = cycle_sort.i, cycle_sort.n
    end
    if not next(cycle_keys) then
        return mappings
    end

    mappings = vim.deepcopy(mappings or {})
    for _, mode in ipairs({ "i", "n" }) do
        local key = cycle_keys[mode]
        mappings[mode] = mappings[mode] or {}
        -- A configured mapping always wins. false deliberately disables the
        -- generated action, while nil leaves the key available for cycling.
        if key ~= nil and key ~= false and key ~= "" and mappings[mode][key] == nil then
            mappings[mode][key] = actions.cycle_sort
        end
    end
    return mappings
end

local function update_preview_layout(picker, previewer, preview_config, explicit)
    -- An explicit caller previewer has precedence over responsive defaults,
    -- including when Sess's preview is disabled or the result is too narrow.
    if explicit then
        picker.previewer = previewer
        return
    end
    if not previewer then
        return
    end
    local result_width = layout.available_width(picker)
    local preview_active = layout.has_preview_window(picker)
    local available_width = preview_active and result_width
        or layout.preview_result_width(preview_config, nil, result_width)
    local next_previewer = layout.preview_fits(preview_config, nil, available_width, picker)
            and previewer
        or nil
    local changed = picker.previewer ~= next_previewer
    picker.previewer = next_previewer
    picker.layout_config = picker.layout_config or {}
    picker.layout_config.preview_width = preview_config.width or 0.35
    if changed and type(picker.full_layout_update) == "function" then
        pcall(function()
            picker:full_layout_update()
        end)
    end
    -- Telescope may reject the previewer after the layout strategy applies
    -- preview_cutoff. Do not leave Sess's state saying a pane is available.
    if picker.previewer ~= nil and not layout.has_preview_window(picker) then
        picker.previewer = nil
    end
end

local function path_selection_key(prompt, picker)
    local normalized = path.normalize_existing(prompt)
    if normalized then
        return selection.key({ directory = true, path = normalized })
    end
    return selection.current_key(picker)
end

local function preview_context(options)
    options = options or {}
    return {
        layout_strategy = options.layout_strategy or config.values.layout_strategy,
        selection_caret = options.selection_caret,
        layout_config = vim.tbl_deep_extend(
            "force",
            config.values.layout_config or {},
            options.layout_config or {}
        ),
    }
end

local function picker_options(options)
    -- deepcopy does not preserve Telescope sorter's lifecycle metatable.
    local configured_sorter = config.values.sorter
    local opts = vim.deepcopy(config.values)
    local preview_config = opts.preview or {}
    local search_options =
        vim.tbl_deep_extend("force", config.values.search or {}, options.search or {})
    opts.preview = nil
    opts.action_help = nil
    opts.sorter = search.new_sorter(configured_sorter, search_options)
    opts.search = nil
    -- Telescope owns the preview buffer lifecycle. On narrow terminals the
    -- pane is omitted rather than taking space from the prompt and results.
    if preview_config.enabled ~= false then
        local previewer = preview.new(preview_config)
        opts._sess_previewer = previewer
        if
            previewer
            and layout.preview_fits(preview_config, nil, nil, preview_context(options))
        then
            opts.previewer = previewer
            opts.layout_config = vim.tbl_deep_extend(
                "force",
                opts.layout_config or {},
                { preview_width = preview_config.width or 0.35 }
            )
        end
    end
    if type(opts.theme) == "table" then
        local theme_opts = opts.theme
        opts.theme = nil
        opts = vim.tbl_deep_extend("force", theme_opts, opts)
    end
    return opts
end

local function make_picker(opts)
    opts = opts or {}
    local picker_opts = picker_options(opts)
    local context, initial = query.split(opts.default_text or "")
    context = context or 1
    local mappings = vim.deepcopy(opts.mappings or config.values.mappings)
    local display_config =
        vim.tbl_deep_extend("force", config.values.display or {}, opts.display or {})
    local search_options =
        vim.tbl_deep_extend("force", config.values.search or {}, opts.search or {})
    local density_key = display_config.toggle_key
    if density_key ~= false and density_key ~= nil then
        mappings = vim.deepcopy(mappings)
        for _, mode in ipairs({ "i", "n" }) do
            mappings[mode] = mappings[mode] or {}
            -- A configured Sess mapping always wins over the generated action.
            if mappings[mode][density_key] == nil then
                mappings[mode][density_key] = actions.toggle_display
            end
        end
    end
    mappings = add_cycle_sort_mapping(mappings, search_options)
    local action_help = opts.action_help
    if action_help == nil then
        action_help = config.values.action_help
    end
    local help_options = { action_help = action_help }

    local picker
    local path_mode = false
    local finder_generation = 0
    local finder_cancel
    local previous_finder_snapshot
    local hydration_close_autocmds = {}
    local context_generation = 0

    local function context_key()
        return query.contexts[context].key
    end

    local function label()
        return query.contexts[context].label .. " ❯ "
    end

    local function is_session()
        return context == 1
    end

    local function invalidate_hydration()
        finder_generation = finder_generation + 1
        if finder_cancel then
            pcall(finder_cancel)
            finder_cancel = nil
        end
    end

    local function picker_is_alive()
        if not picker or picker.closed == true then
            return false
        end
        if type(picker.is_done) == "function" then
            local ok, done = pcall(picker.is_done, picker)
            if ok and done then
                return false
            end
        end
        for _, buf in ipairs({ picker.prompt_bufnr, picker.results_bufnr }) do
            if type(buf) == "number" then
                local ok, valid = pcall(vim.api.nvim_buf_is_valid, buf)
                if not ok or not valid then
                    return false
                end
            end
        end
        for _, win in ipairs({ picker.prompt_win, picker.results_win }) do
            if type(win) == "number" then
                local ok, valid = pcall(vim.api.nvim_win_is_valid, win)
                if not ok or not valid then
                    return false
                end
            end
        end
        return true
    end

    local function display_options(width, result_width)
        local options = {
            available_width = width or layout.available_width(picker),
            result_width = result_width or layout.result_width(picker),
        }
        if picker._sess_display_mode then
            options.mode = picker._sess_display_mode
        end
        return options
    end

    local function refresh_preserving_selection(next_finder, preferred_key)
        actions.clear_transient_action_status(picker)
        local key = preferred_key or selection.current_key(picker)
        -- Hydration and resize callbacks run after the picker is visible. A
        -- renderer can mutate Telescope before raising, so use the same
        -- transaction as lifecycle refreshes and retain the last good rows.
        return actions.transactional_refresh(picker, next_finder, key)
    end

    local function hydrate_finder(generator, preferred_key)
        finder_generation = finder_generation + 1
        local generation = finder_generation
        if finder_cancel then
            pcall(finder_cancel)
            finder_cancel = nil
        end
        local finder, cancel = generator(function(finder, _, snapshot)
            if generation ~= finder_generation then
                return
            end
            local previous_snapshot = previous_finder_snapshot
            previous_finder_snapshot = snapshot or previous_finder_snapshot
            if not picker_is_alive() or type(picker.refresh) ~= "function" then
                return
            end
            local ok, refreshed = pcall(function()
                return refresh_preserving_selection(finder, preferred_key)
            end)
            if not ok or refreshed == false then
                -- The candidate snapshot belongs to the candidate rows. Keep
                -- it paired with those rows so a failed hydration cannot make
                -- a later retry render from uncommitted state.
                previous_finder_snapshot = previous_snapshot
            end
        end, previous_finder_snapshot)
        finder_cancel = cancel
        return finder
    end

    local function stop_hydration()
        invalidate_hydration()
        for _, autocmd in ipairs(hydration_close_autocmds) do
            pcall(vim.api.nvim_del_autocmd, autocmd)
        end
        hydration_close_autocmds = {}
    end

    local function directory_context()
        if not picker._sess_directory_context then
            picker._sess_directory_context = finders.directory_context()
        end
        return picker._sess_directory_context
    end

    local function directory_finder(prompt, display_opts)
        return finders.generate_directory_finder(
            prompt,
            display_opts,
            nil,
            nil,
            search_options,
            directory_context()
        )
    end

    local function install_hydration_close_hooks()
        picker._sess_invalidate_finder_hydration = invalidate_hydration
        local close_handled = false
        local function on_close()
            if close_handled then
                return
            end
            close_handled = true
            stop_hydration()
            actions.on_picker_close(picker)
        end
        if type(picker.prompt_bufnr) == "number" then
            hydration_close_autocmds[#hydration_close_autocmds + 1] = vim.api.nvim_create_autocmd(
                { "BufHidden", "BufWipeout" },
                { buffer = picker.prompt_bufnr, callback = on_close }
            )
        end
        for _, win in ipairs({ picker.prompt_win, picker.results_win }) do
            if type(win) == "number" then
                hydration_close_autocmds[#hydration_close_autocmds + 1] =
                    vim.api.nvim_create_autocmd(
                        "WinClosed",
                        { pattern = tostring(win), callback = on_close }
                    )
            end
        end
    end
    local generated_previewer = picker_opts._sess_previewer
    picker_opts._sess_previewer = nil
    local current_session = state.current()
    if current_session then
        picker_opts.prompt_title = picker_opts.prompt_title
            .. " | "
            .. current_session.metadata.name
    end

    local function session_finder(display_opts, hydrate)
        if hydrate then
            return hydrate_finder(function(callback, previous)
                return finders.generate_new_finder(
                    display_opts,
                    callback,
                    previous,
                    picker._sess_search_options
                )
            end)
        end
        return finders.generate_new_finder(
            display_opts,
            nil,
            nil,
            picker and picker._sess_search_options or search_options
        )
    end

    local function finder_for(prompt, display_opts, hydrate)
        if not is_session() then
            return providers.finder(context_key())
        end
        if path_mode then
            return directory_finder(prompt, display_opts)
        end
        return session_finder(display_opts, hydrate)
    end

    local function refresh_view(prompt)
        local finder = finder_for(prompt, display_options(), true)
        return refresh_preserving_selection(finder)
    end

    local function clear_view()
        invalidate_hydration()
        previous_finder_snapshot = nil
        selection.cancel(picker)
        preview.invalidate(picker)
        preview.clear(picker)
        actions.clear_transient_action_status(picker)
        if picker.reset_selection then
            picker:reset_selection()
        end
        require("telescope.state").set_global_key("selected_entry", nil)
        -- Blank the results synchronously; the finder will replace them on its
        -- next pass. Keep the Telescope window and prompt buffer in place.
        local buf = picker.results_bufnr
        if buf and vim.api.nvim_buf_is_valid(buf) then
            local modifiable = vim.bo[buf].modifiable
            vim.bo[buf].modifiable = true
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
            vim.bo[buf].modifiable = modifiable
        end
    end

    local function set_context(index, prompt, rewrite_query)
        context = index
        context_generation = context_generation + 1
        picker._sess_context = context_key()
        picker._sess_context_generation = context_generation
        path_mode = is_session() and path.is_path(prompt)
        picker._sess_path_mode = path_mode
        picker._sess_directory_context = nil
        clear_view()
        if picker.change_prompt_prefix then
            local cursor = vim.api.nvim_win_get_cursor(picker.prompt_win)[2]
            local old_prefix = #picker.prompt_prefix
            picker:change_prompt_prefix(label())
            picker:reset_prompt(prompt)
            if not rewrite_query then
                vim.api.nvim_win_set_cursor(picker.prompt_win, {
                    1,
                    #label() + math.min(#prompt, math.max(0, cursor - old_prefix)),
                })
            end
        end
        return finder_for(prompt, display_options(), true)
    end

    local trimming_prefix_space = false
    picker_opts.prompt_prefix = label()
    picker_opts.default_text = initial
    picker_opts.finder = is_session()
            and session_finder({
                available_width = layout.initial_width(
                    config.values.preview,
                    preview_context(opts)
                ),
                result_width = layout.initial_width(config.values.preview, preview_context(opts)),
            }, false)
        or providers.finder(context_key())
    if opts.get_status_text == nil then
        picker_opts.get_status_text = function()
            local mode = vim.fn.mode(1)
            local hint = help.footer("regular", mode, {}, help_options)
            local status = picker and picker._sess_action_status
                or picker and picker.finder and picker.finder._sess_listing
            local tab_hint = path_mode and "<Tab> complete path" or "<Tab> contexts"
            return table.concat(
                vim.tbl_filter(function(part)
                    return part ~= ""
                end, { status or "", tab_hint, hint or "" }),
                "  "
            )
        end
    end
    picker_opts.on_input_filter_cb = function(prompt)
        actions.clear_transient_action_status(picker)
        local next_context, rest = query.split(prompt)
        if next_context then
            trimming_prefix_space = rest == ""
            return { prompt = rest, updated_finder = set_context(next_context, rest, true) }
        end
        -- When the prefix was just typed (rather than pasted), a following
        -- space arrives as a separate input event.
        if trimming_prefix_space then
            local trimmed = prompt:gsub("^%s+", "")
            trimming_prefix_space = trimmed == ""
            if trimmed ~= prompt then
                picker:reset_prompt(trimmed)
                prompt = trimmed
            end
        end
        if not is_session() then
            return { prompt = prompt }
        end
        if path.is_path(prompt) then
            invalidate_hydration()
            local updated_finder = directory_finder(prompt, display_options())
            selection.queue(picker, updated_finder, path_selection_key(prompt, picker))
            path_mode = true
            picker._sess_path_mode = true
            return { prompt = prompt, updated_finder = updated_finder }
        end
        if path_mode then
            path_mode = false
            picker._sess_path_mode = false
            picker._sess_directory_context = nil
            local updated_finder = session_finder(display_options(), true)
            selection.queue(picker, updated_finder, selection.current_key(picker))
            return { prompt = prompt, updated_finder = updated_finder }
        end
        return { prompt = prompt }
    end

    local function current_line()
        if picker.prompt_bufnr and picker.prompt_prefix then
            local line = vim.api.nvim_buf_get_lines(picker.prompt_bufnr, 0, 1, false)[1]
            return line and line:sub(#picker.prompt_prefix + 1) or ""
        end
        return action_state.get_current_line and action_state.get_current_line() or initial
    end

    local function switch(index)
        trimming_prefix_space = false
        local prompt = current_line()
        local finder = set_context(index, prompt, false)
        picker:refresh(finder, { reset_prompt = false })
    end

    local function selected_value()
        local selected
        if picker.get_selection then
            selected = picker:get_selection()
        else
            selected = action_state.get_selected_entry()
        end
        local value = selected and selected.value
        if not value or (value.provider or "ss") ~= context_key() then
            return nil
        end
        return value
    end

    local function complete_selected_directory(buf)
        local value = path_mode and selected_value()
        if value and value.directory then
            actions.complete_path(buf)
        end
    end

    local function activate(buf)
        if query.split(current_line()) or picker._sess_action_pending then
            return
        end
        local value = selected_value()
        if not value then
            return
        end
        if is_session() then
            local available, err
            if value.directory then
                available = path.normalize_existing(value.path) == value.path
                err = "selected directory is no longer available"
            else
                local found, failure, item = api.session.get(value)
                available = found and item.metadata.created_at == value.metadata.created_at
                err = failure or "selected session changed"
            end
            if available then
                return actions.enter(buf)
            end
            log.error(err)
            return refresh_view(current_line())
        end
        local provider = providers.by_key[context_key()]
        local ok, err = provider.available(value.data)
        if not ok then
            log.error(err)
            return refresh_view(current_line())
        end
        if not provider.keep_open then
            telescope_actions.close(buf)
        end
        local success, failure, _, diagnostics = provider.enter(value.data)
        log.diagnostics(diagnostics)
        if not success then
            log.error(failure)
        end
        if picker_is_alive() then
            refresh_view(current_line())
            if success and provider.keep_open then
                picker._sess_action_status = "Snapshot restored"
            end
        end
    end

    picker_opts.attach_mappings = function(prompt_bufnr, map)
        local key = help.help_key(help_options)
        local function session_action(mode, binding, buf)
            local action = mappings[mode] and mappings[mode][binding]
            if type(action) == "function" then
                return action(buf)
            elseif type(action) == "string" then
                vim.api.nvim_feedkeys(vim.keycode(action), "in", false)
            end
        end
        for _, mode in ipairs({ "i", "n" }) do
            local common = {
                ["<Tab>"] = function(buf)
                    if is_session() and path.is_path(current_line()) then
                        return complete_selected_directory(buf)
                    end
                    switch(query.cycle(context, 1))
                end,
                ["<S-Tab>"] = function()
                    switch(query.cycle(context, -1))
                end,
                ["<C-u>"] = function()
                    picker:reset_prompt("")
                end,
                ["<C-l>"] = complete_selected_directory,
                ["<BS>"] = function()
                    if current_line() == "" then
                        if not is_session() then
                            switch(1)
                        end
                    elseif mode == "i" then
                        vim.api.nvim_feedkeys(vim.keycode("<BS>"), "in", false)
                    else
                        vim.cmd.normal({ args = { "h" }, bang = true })
                    end
                end,
                ["<CR>"] = activate,
            }
            common["<C-d>"] = function(buf)
                if query.split(current_line()) or picker._sess_action_pending then
                    return
                end
                if is_session() then
                    return session_action(mode, "<C-d>", buf)
                elseif context_key() == "term" then
                    local value = selected_value()
                    local data = value and value.data
                    local current = api.state.current()
                    if
                        data
                        and data.kind == "persistent"
                        and current
                        and data.session.id == current.id
                    then
                        picker._sess_action_pending = true
                        local ok, err, _, diagnostics = require("sess.ui.terminal").remove(data)
                        picker._sess_action_pending = false
                        log.diagnostics(diagnostics)
                        if not ok then
                            log.error(err)
                        end
                        if picker_is_alive() then
                            refresh_view(current_line())
                        end
                    end
                end
            end
            common["<C-e>"] = function(buf)
                if context_key() == "mark" then
                    telescope_actions.close(buf)
                    require("sess.ui.marks").edit_marks()
                end
            end
            if key ~= "<C-p>" and (mappings[mode] or {})["<C-p>"] == nil then
                common["<C-p>"] = telescope_actions.move_selection_previous
            end
            for binding, callback in pairs(common) do
                map(mode, binding, callback)
            end
            for binding, action in pairs(mappings[mode] or {}) do
                if not common[binding] and action ~= false then
                    map(mode, binding, function(buf)
                        if is_session() and not query.split(current_line()) then
                            return session_action(mode, binding, buf)
                        end
                    end)
                end
            end
            if key and not common[key] then
                map(mode, key, function(buf)
                    if not is_session() or not (mappings[mode] and mappings[mode][key] ~= nil) then
                        help.show(
                            buf,
                            "regular",
                            is_session() and mappings or {},
                            help_options,
                            context_key(),
                            providers.by_key[context_key()]
                        )
                    elseif type(mappings[mode][key]) == "function" and selected_value() then
                        mappings[mode][key](buf)
                    end
                end)
            end
        end
        return true
    end

    picker_opts.mappings = nil

    ---@diagnostic disable-next-line: cast-local-type
    picker_opts = vim.tbl_deep_extend("force", picker_opts, opts)
    -- Mappings are installed by attach_mappings so the help key can never
    -- replace a configured action.
    picker_opts.mappings = nil
    picker_opts.action_help = nil
    picker_opts.default_text = initial
    picker_opts.prompt_prefix = label()
    local fallback_tiebreak = picker_opts.tiebreak or require("telescope.config").values.tiebreak
    picker_opts.tiebreak = function(entry, existing, prompt)
        if is_session() and prompt == "" then
            -- Telescope's default tie-break prefers shorter ordinals. Keep
            -- the finder's order when browsing sessions without a query.
            return false
        end
        return fallback_tiebreak ~= nil and fallback_tiebreak(entry, existing, prompt)
    end
    -- A caller's explicit previewer, including false, wins over the generated
    -- Sess previewer. The generated value is only a fallback when omitted.
    local configured_previewer
    if opts.previewer ~= nil then
        -- tbl_deep_extend recursively copies table-valued previewers. Restore
        -- the explicit object so Telescope receives exactly what the caller
        -- supplied, including false.
        picker_opts.previewer = opts.previewer
    end
    configured_previewer = picker_opts.previewer
    if configured_previewer == nil then
        configured_previewer = generated_previewer
    end

    picker = pickers.new(picker_opts)
    selection.attach(picker)
    picker._sess_context = context_key()
    picker._sess_context_generation = context_generation
    picker._sess_help_kind = "regular"
    picker._sess_help_mappings = mappings
    picker._sess_help_options = help_options
    picker._sess_search_options = search_options
    picker._sess_sort_mode = search_options.sort or "default"
    picker:find()
    install_hydration_close_hooks()
    local preview_config = config.values.preview or {}
    update_preview_layout(picker, configured_previewer, preview_config, opts.previewer ~= nil)
    if is_session() and type(picker.refresh) == "function" then
        refresh_preserving_selection(finder_for(initial, display_options(), not path_mode))
    end
    picker._sess_layout_stop = layout.on_resize(picker, function(width, result_width)
        update_preview_layout(picker, configured_previewer, preview_config, opts.previewer ~= nil)
        local prompt = action_state.get_current_line and current_line() or initial
        refresh_preserving_selection(finder_for(prompt, display_options(width, result_width), true))
    end)
end

local M = {}

function M.sess(opts)
    return make_picker(opts)
end

return M
