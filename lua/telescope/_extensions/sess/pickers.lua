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
local attention = require("sess.ui.attention")
local terminals = require("sess.ui.terminal")
local attention_display = require("telescope._extensions.sess.attention_display")
local help = require("telescope._extensions.sess.help")
local preview = require("telescope._extensions.sess.preview")
local layout = require("telescope._extensions.sess.layout")
local selection = require("telescope._extensions.sess.selection")
local workspace_groups = require("telescope._extensions.sess.workspace_groups")
local path = require("sess.ui.path")
local state = api.state
local workspace_state = require("sess.state")
local worktree = require("sess.worktree")
local worktree_ui = require("sess.ui.worktree")
local snapshot = require("sess.ui.snapshot")
local switch_feedback = require("sess.ui.switch_feedback")
local prompt_status_ns = vim.api.nvim_create_namespace("sess_picker_prompt_status")
local prompt_status_pos = vim.fn.has("nvim-0.11") == 1 and "eol_right_align" or "eol"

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

local function with_group_sorting(base)
    local sorter = setmetatable(vim.tbl_extend("force", {}, base), getmetatable(base))
    local filter = search.new_sorter().scoring_function
    -- Keep Git groups in discovery order, regardless of fuzzy relevance or a
    -- caller-supplied sorter. The virtual row always has the largest rank.
    sorter.scoring_function = function(self, prompt, ordinal, entry, ...)
        if entry and entry.attention_rank then
            return filter(prompt, entry) >= 0 and entry.attention_rank or -1
        end
        if entry and entry.wt_rank then
            return (entry.value.data.row.kind == "new" or filter(prompt, entry) >= 0)
                    and entry.wt_rank
                or -1
        end
        local score = base.scoring_function(self, prompt, ordinal, entry, ...)
        local group = entry
            and (entry.terminal_sort_rank or entry.workspace_group and entry.workspace_group.rank)
        if group and score >= 0 then
            -- Preserve relevance within a group, but never let scores cross groups.
            return group - 1 / (1 + score)
        end
        return score
    end
    return sorter
end

local empty_hints = {
    ss = "No sessions · type a directory path",
    ws = "No workspaces · type a directory path",
    trash = "No snapshots · deleted sessions appear here",
    term = "No terminals · open one with :Sess term",
    agent = "No live agents · start an agent in a Sess terminal",
    mark = "No marks · use :Sess mark @a",
    wt = "No worktrees · <C-r> refresh Git",
}

local function make_picker(opts, resume)
    opts = opts or {}
    local picker_opts = picker_options(opts)
    local attention_only = opts.attention == true
    local context, initial = query.split(opts.default_text or "")
    if resume then
        context, initial = resume.context, resume.prompt
    elseif attention_only then
        context = query.split("agent:")
    end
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
    local help_options = { action_help = action_help, attention = attention_only }

    local picker
    local finder_generation, finder_layout_revision = 0, 0
    local finder_cancel
    local previous_finder_snapshot
    local terminal_listing, terminal_cancel, terminal_redraw_pending
    local show_completed = false
    local terminal_reselect, terminal_preview_paused
    local agent_listing, agent_refresh_pending
    local agent_refresh_timer, cancel_session_agent_refresh
    local hydration_close_autocmds = {}
    local context_generation = 0
    local worktree_origin = resume and resume.worktree_origin or worktree.origin()
    local worktree_resume_key
    local worktree_generation = 0
    local worktree_cancel
    local worktree_repo, worktree_status, pending_worktree
    local regular_sorting, regular_selection, regular_scroller, worktree_scroller
    local regular_prompt_title
    local current_line, selected_value
    local configured_previewer
    local update_attention_display, stop_attention_display

    local function context_key()
        return query.contexts[context].key
    end

    local function preview_settings()
        -- Workspaces are a list-only switcher unless a caller supplies a previewer.
        if context_key() == "ws" then
            return { enabled = false }
        end
        return config.values.preview or {}
    end

    local function sync_preview()
        update_preview_layout(
            picker,
            configured_previewer,
            preview_settings(),
            opts.previewer ~= nil
        )
    end

    local function label()
        return (attention_only and "Attention" or query.contexts[context].label) .. " ❯ "
    end

    local function is_session()
        return context == 1
    end

    local function is_directory_query(prompt)
        return (is_session() or context_key() == "ws") and path.is_path(prompt)
    end

    local path_mode = is_directory_query(initial)
    local directory_prompt = path_mode and initial or nil
    local initial_directory_context = path_mode and finders.directory_context(context_key()) or nil

    local function invalidate_terminal_listing()
        terminal_listing, terminal_redraw_pending = nil, nil
        if terminal_cancel then
            terminal_cancel()
            terminal_cancel = nil
        end
    end

    local function invalidate_hydration()
        invalidate_terminal_listing()
        agent_listing, agent_refresh_pending = nil, nil
        if cancel_session_agent_refresh then
            cancel_session_agent_refresh()
            cancel_session_agent_refresh = nil
        end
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
        local key = preferred_key or selection.preferred_key(picker)
        -- Hydration and resize callbacks run after the picker is visible. A
        -- renderer can mutate Telescope before raising, so use the same
        -- transaction as lifecycle refreshes and retain the last good rows.
        return actions.transactional_refresh(picker, next_finder, key)
    end

    local function provider_finder(display_opts, listing)
        return providers.finder(
            context_key(),
            vim.tbl_extend("force", display_config, display_opts),
            picker and picker._sess_search_options or search_options,
            listing,
            attention_only
        )
    end

    local function schedule_terminal_redraw()
        local listing = terminal_listing
        if not listing or terminal_redraw_pending == listing then
            return
        end
        terminal_redraw_pending = listing
        vim.schedule(function()
            if terminal_redraw_pending ~= listing then
                return
            end
            terminal_redraw_pending = nil
            if terminal_listing == listing and context_key() == "term" and picker_is_alive() then
                refresh_preserving_selection(provider_finder(display_options(), listing))
            end
        end)
    end

    local function hydrate_finder(generator, fit_latest_layout)
        if cancel_session_agent_refresh then
            cancel_session_agent_refresh()
            cancel_session_agent_refresh = nil
        end
        finder_generation = finder_generation + 1
        local generation, revision = finder_generation, finder_layout_revision
        if finder_cancel then
            pcall(finder_cancel)
            finder_cancel = nil
        end
        local finder, cancel = generator(function(finder, _, snapshot)
            if generation ~= finder_generation then
                return
            end
            finder_cancel = nil
            local previous_snapshot = previous_finder_snapshot
            previous_finder_snapshot = snapshot or previous_finder_snapshot
            if not picker_is_alive() or type(picker.refresh) ~= "function" then
                return
            end
            local ok, refreshed = pcall(function()
                if finder_layout_revision ~= revision and fit_latest_layout then
                    finder = fit_latest_layout(previous_finder_snapshot)
                end
                return refresh_preserving_selection(finder)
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
        if agent_refresh_timer then
            agent_refresh_timer:stop()
            agent_refresh_timer:close()
            agent_refresh_timer = nil
        end
        for _, autocmd in ipairs(hydration_close_autocmds) do
            pcall(vim.api.nvim_del_autocmd, autocmd)
        end
        hydration_close_autocmds = {}
    end

    local function directory_context()
        if not picker then
            return initial_directory_context
        end
        if not picker._sess_directory_context then
            picker._sess_directory_context = finders.directory_context(context_key())
        end
        return picker._sess_directory_context
    end

    local function directory_finder(prompt, display_opts)
        return finders.generate_directory_finder(
            prompt,
            vim.tbl_deep_extend("force", display_config, display_opts),
            nil,
            previous_finder_snapshot,
            search_options,
            directory_context()
        )
    end

    local function invalidate_worktrees()
        worktree_generation = worktree_generation + 1
        if worktree_cancel then
            worktree_cancel()
            worktree_cancel = nil
        end
        worktree_repo, worktree_status, pending_worktree = nil, nil, nil
    end

    local finder_for

    local function agent_view()
        return is_session() or context_key() == "agent" or context_key() == "term"
    end

    local function refresh_session_agents()
        if cancel_session_agent_refresh then
            return
        end
        -- Supersede an earlier hydration so it cannot overwrite newer status.
        if finder_cancel then
            finder_generation = finder_generation + 1
            pcall(finder_cancel)
            finder_cancel = nil
        end
        local generation = finder_generation
        cancel_session_agent_refresh = api.active.snapshot_async(function(snapshot)
            cancel_session_agent_refresh = nil
            if
                generation ~= finder_generation
                or not picker_is_alive()
                or picker._sess_picker_closed
                or not is_session()
                or vim.deep_equal(snapshot, previous_finder_snapshot)
            then
                return
            end
            local previous = previous_finder_snapshot
            previous_finder_snapshot = snapshot
            local ok, refreshed = pcall(function()
                return refresh_preserving_selection(finder_for(current_line(), display_options()))
            end)
            if not ok or not refreshed then
                previous_finder_snapshot = previous
            end
        end, {
            marks = false,
            previous_snapshot = previous_finder_snapshot,
            on_error = function()
                cancel_session_agent_refresh = nil
            end,
        })
    end

    local function schedule_agent_refresh(refresh_terminals)
        if not agent_view() or not picker_is_alive() or picker._sess_picker_closed then
            return
        end
        if agent_refresh_pending then
            agent_refresh_pending.refresh_terminals = agent_refresh_pending.refresh_terminals
                or refresh_terminals
            return
        end
        local token = { refresh_terminals = refresh_terminals }
        agent_refresh_pending = token
        vim.schedule(function()
            if agent_refresh_pending ~= token then
                return
            end
            agent_refresh_pending = nil
            if not agent_view() or not picker_is_alive() or picker._sess_picker_closed then
                return
            end
            if is_session() then
                refresh_session_agents()
                return
            end
            local terminal_view = context_key() == "term"
            local reload = terminal_view and token.refresh_terminals
            if reload then
                invalidate_terminal_listing()
                preview.invalidate(picker)
            end
            local previous = agent_listing
            local latest = providers.agent_listing(not reload and previous or nil)
            local activity_changed = terminal_view
                and terminal_listing
                and providers.update_terminal_activity(terminal_listing)
            if not reload and not activity_changed and vim.deep_equal(previous, latest) then
                return
            end
            agent_listing = latest
            if terminal_listing then
                local associations_changed = providers.associate_terminals(terminal_listing, latest)
                if previous and not associations_changed and not activity_changed then
                    return
                end
            end
            local prompt = current_line()
            local key = selection.preferred_key(picker)
            local next_finder = finder_for(prompt, display_options())
            local previous_reselect = terminal_reselect
            if terminal_view and key and not next_finder._sess_terminal_ids[key.id] then
                -- Telescope falls back to another row when the selected
                -- incarnation disappears. That is not an explicit selection.
                terminal_reselect = { prompt = prompt }
            end
            if not refresh_preserving_selection(next_finder, key) then
                terminal_reselect = previous_reselect
                -- The transaction kept the old rows. Retry publishing on the
                -- next poll even if the underlying agent snapshot is unchanged.
                agent_listing = nil
            end
        end)
    end

    local function install_hydration_close_hooks()
        picker._sess_invalidate_finder_hydration = invalidate_hydration
        local close_handled = false
        local function on_close()
            if close_handled then
                return
            end
            close_handled = true
            preview.invalidate(picker)
            invalidate_worktrees()
            stop_hydration()
            stop_attention_display()
            actions.on_picker_close(picker)
        end
        if type(picker.prompt_bufnr) == "number" then
            hydration_close_autocmds[#hydration_close_autocmds + 1] = vim.api.nvim_create_autocmd(
                { "BufHidden", "BufWipeout" },
                { buffer = picker.prompt_bufnr, callback = on_close }
            )
        end
        hydration_close_autocmds[#hydration_close_autocmds + 1] =
            vim.api.nvim_create_autocmd("User", {
                pattern = "SessDirectTerminalDirectoryChanged",
                callback = function(event)
                    local buf = event.data and event.data.buf
                    if
                        terminal_listing
                        and buf
                        and providers.update_builtin_directories(terminal_listing, buf)
                    then
                        schedule_terminal_redraw()
                    end
                end,
            })
        hydration_close_autocmds[#hydration_close_autocmds + 1] =
            vim.api.nvim_create_autocmd("User", {
                pattern = {
                    "SessAgentProgramStatusChanged",
                    "SessAgentCompletionSeen",
                    "SessTerminalViewProgramChanged",
                    "SessTmuxTerminalDirectoryChanged",
                    "SessTerminalWorkloadChanged",
                },
                callback = function(event)
                    local data = event.data
                    if
                        terminal_listing
                        and data
                        and data.directory_changed
                        and not data.workload_changed
                    then
                        terminal_listing.refresh_tmux_directory(data.owner, data.id)
                    end
                    if event.match ~= "SessTmuxTerminalDirectoryChanged" then
                        schedule_agent_refresh(event.match == "SessTerminalWorkloadChanged")
                    end
                end,
            })
        if type(picker.results_win) == "number" then
            hydration_close_autocmds[#hydration_close_autocmds + 1] = vim.api.nvim_create_autocmd(
                "WinScrolled",
                { pattern = tostring(picker.results_win), callback = update_attention_display }
            )
            hydration_close_autocmds[#hydration_close_autocmds + 1] = vim.api.nvim_create_autocmd(
                { "TabLeave", "TabEnter" },
                {
                    callback = function(event)
                        if event.event == "TabLeave" then
                            stop_attention_display()
                        else
                            update_attention_display()
                        end
                    end,
                }
            )
        end
        -- Manual/integration reports, screen changes and expiration do not all
        -- emit events. Poll only while a status-bearing picker view is open.
        agent_refresh_timer = vim.uv.new_timer()
        if agent_refresh_timer then
            agent_refresh_timer:start(
                1000,
                1000,
                vim.schedule_wrap(function()
                    schedule_agent_refresh(false)
                end)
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
        display_opts = vim.tbl_deep_extend("force", display_config, display_opts)
        if hydrate then
            return hydrate_finder(function(callback, previous)
                return finders.generate_new_finder(
                    display_opts,
                    callback,
                    previous,
                    picker._sess_search_options
                )
            end, function(snapshot)
                return finders.generate_new_finder(
                    vim.tbl_deep_extend("force", display_config, display_options()),
                    nil,
                    snapshot,
                    picker._sess_search_options
                )
            end)
        end
        return finders.generate_new_finder(
            display_opts,
            nil,
            previous_finder_snapshot,
            picker and picker._sess_search_options or search_options
        )
    end

    finder_for = function(prompt, display_opts, hydrate)
        if context_key() == "wt" then
            return providers.worktree_finder(
                worktree_repo,
                prompt,
                worktree_status,
                picker and picker._sess_search_options or search_options,
                vim.tbl_extend("force", display_config, display_opts)
            )
        end
        if path_mode then
            return directory_finder(prompt, display_opts)
        end
        if is_session() then
            return session_finder(display_opts, hydrate)
        end
        if context_key() == "term" then
            if not terminal_listing then
                local listing_opts = (show_completed or opts.session ~= nil)
                        and { completed = show_completed, session = opts.session }
                    or nil
                terminal_listing, terminal_cancel =
                    providers.terminal_listing(schedule_terminal_redraw, listing_opts)
                agent_listing = agent_listing or providers.agent_listing()
                providers.associate_terminals(terminal_listing, agent_listing)
            end
            return provider_finder(display_opts, terminal_listing)
        elseif context_key() == "agent" then
            agent_listing = agent_listing or providers.agent_listing()
            return provider_finder(display_opts, agent_listing)
        end
        return provider_finder(display_opts)
    end

    local function refresh_view(prompt, preferred_key)
        invalidate_terminal_listing()
        agent_listing = nil
        local finder = finder_for(prompt, display_options(), true)
        return refresh_preserving_selection(finder, preferred_key)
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
        workspace_groups.clear(buf)
        if buf and vim.api.nvim_buf_is_valid(buf) then
            local modifiable = vim.bo[buf].modifiable
            vim.bo[buf].modifiable = true
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
            vim.bo[buf].modifiable = modifiable
        end
    end

    local function update_worktree_title()
        if opts.prompt_title ~= nil or regular_prompt_title == false then
            return
        end
        local title = regular_prompt_title
        if context_key() == "wt" then
            title = "Worktrees"
            if worktree_repo then
                title = title .. " · " .. vim.fn.strtrans(vim.fs.basename(worktree_repo.root))
            end
        end
        if picker.prompt_title == title then
            return
        end
        picker.prompt_title = title
        local border = picker.layout and picker.layout.prompt and picker.layout.prompt.border
        if border then
            pcall(border.change_title, border, title)
        end
    end

    local function discover_worktrees()
        invalidate_worktrees()
        worktree_status = "Discovering Git worktrees…"
        local generation = worktree_generation
        worktree_cancel = worktree.discover(worktree_origin, function(repo, err)
            vim.schedule(function()
                if
                    generation ~= worktree_generation
                    or context_key() ~= "wt"
                    or not picker_is_alive()
                then
                    return
                end
                worktree_cancel = nil
                worktree_repo = repo
                worktree_status = not repo and vim.fn.strtrans(tostring(err))
                    or #repo.diagnostics > 0 and vim.fn.strtrans(repo.diagnostics[1])
                    or nil
                update_worktree_title()
                local key = worktree_resume_key
                worktree_resume_key = nil
                refresh_view(current_line(), key)
            end)
        end)
    end

    local function apply_sorting()
        if context_key() == "wt" or attention_only then
            picker.sorting_strategy = "ascending"
            picker.selection_strategy = "reset"
            picker.scroller = worktree_scroller
        elseif
            workspace_groups.enabled(context_key()) or (context_key() == "term" and show_completed)
        then
            picker.sorting_strategy = "ascending"
            picker.selection_strategy = regular_selection
            picker.scroller = worktree_scroller
        else
            picker.sorting_strategy = regular_sorting
            picker.selection_strategy = regular_selection
            picker.scroller = regular_scroller
        end
    end

    local function prompt_tick()
        return picker.prompt_bufnr and vim.api.nvim_buf_get_changedtick(picker.prompt_bufnr)
    end

    local function retain_literal_prefix(prompt)
        picker._sess_literal_prompt = query.split(prompt)
                and { text = prompt, tick = prompt_tick() }
            or nil
    end

    local function pending_context_prefix(prompt)
        if attention_only then
            return nil
        end
        -- Refreshes re-filter the same line. A prefix-shaped remainder only
        -- becomes a shortcut again after a new edit, not after a refresh.
        local literal = picker._sess_literal_prompt
        if
            literal
            and literal.text == prompt
            and (literal.tick == nil or literal.tick == prompt_tick())
        then
            return nil
        end
        picker._sess_literal_prompt = nil
        return query.split(prompt)
    end

    local function set_context(index, prompt, rewrite_query)
        terminal_reselect, worktree_resume_key = nil, nil
        local preserve_literal = rewrite_query
            or (picker._sess_literal_prompt ~= nil and not pending_context_prefix(prompt))
        actions.cancel_action(picker)
        invalidate_worktrees()
        local was_workspace = context_key() == "ws"
        context = index
        apply_sorting()
        update_worktree_title()
        context_generation = context_generation + 1
        picker._sess_context = context_key()
        picker._sess_context_generation = context_generation
        path_mode = is_directory_query(prompt)
        directory_prompt = path_mode and prompt or nil
        picker._sess_path_mode = path_mode
        picker._sess_directory_context = nil
        clear_view()
        if was_workspace ~= (context_key() == "ws") then
            sync_preview()
        end
        if picker.change_prompt_prefix then
            local cursor = vim.api.nvim_win_get_cursor(picker.prompt_win)[2]
            local old_prefix = #picker.prompt_prefix
            picker:change_prompt_prefix(label())
            picker:reset_prompt(prompt)
            if preserve_literal then
                retain_literal_prefix(prompt)
            end
            if not rewrite_query then
                vim.api.nvim_win_set_cursor(picker.prompt_win, {
                    1,
                    #label() + math.min(#prompt, math.max(0, cursor - old_prefix)),
                })
            end
        end
        if context_key() == "wt" then
            discover_worktrees()
        end
        return finder_for(prompt, display_options(), true)
    end

    local function selected_action(value, mode)
        local key = context_key()
        if is_session() then
            local binding = mappings[mode] and mappings[mode]["<CR>"]
            if binding == false then
                return nil
            elseif binding ~= nil and binding ~= actions.enter then
                return "Custom action"
            end
            return value.id and "Load session" or "Create session"
        elseif key == "wt" then
            local data = value.data
            if data.repo ~= worktree_repo or data.prompt ~= current_line() then
                return nil
            end
            local row = data.row
            if row.kind ~= "worktree" then
                return "Review worktree creation"
            elseif not (row.bare or row.missing or row.prunable) then
                return "Open worktree"
            end
        elseif key == "ws" then
            return "Switch workspace"
        elseif key == "trash" then
            return "Restore snapshot"
        elseif key == "mark" then
            return "Load marked session"
        elseif key == "agent" and attention.actions(value.data).focus.available then
            return "Focus agent"
        elseif key == "term" then
            for _, action in ipairs(terminals.actions(value.data)) do
                if action.default and action.available then
                    return action.label
                end
            end
        end
    end

    local function empty_result_hint(key)
        if attention_only then
            return current_line() ~= "" and "No matches · <C-u> clear query"
                or "No attention results · :Sess agent: for all agents"
        elseif path_mode then
            return "No directories · edit the path"
        elseif current_line() ~= "" then
            local results = key == "trash" and "snapshots" or query.contexts[context].label:lower()
            return "No " .. results .. " match · <C-u> clear query"
        end
        return empty_hints[key]
    end

    local trimming_prefix_space = false
    picker_opts.prompt_prefix = label()
    picker_opts.default_text = initial
    if is_session() then
        local initial_width = layout.initial_width(preview_settings(), preview_context(opts))
        picker_opts.finder = finder_for(initial, {
            available_width = initial_width,
            result_width = initial_width,
        })
    else
        -- List once the actual result width is known, without a second provider scan.
        picker_opts.finder = require("telescope.finders").new_table({ results = {} })
    end
    if opts.get_status_text == nil then
        picker_opts.get_status_text = function(_, status_opts)
            local mode = vim.fn.mode(1)
            local hint = help.footer("regular", mode, {}, help_options)
            local key = context_key()
            local status = picker and picker._sess_action_status
                or picker and picker.finder and picker.finder._sess_listing
            local parts = {}
            local manager = picker and picker.manager
            local count = manager and manager.num_results and manager:num_results()
            local value = picker and count ~= 0 and selected_value()
            local action = value and selected_action(value, mode:sub(1, 1) == "i" and "i" or "n")
            if action then
                parts[#parts + 1] = "<CR> " .. action
            elseif count == 0 and (not status_opts or status_opts.completed) then
                parts[#parts + 1] = empty_result_hint(key)
            end
            if status then
                parts[#parts + 1] = status
            end
            if key == "wt" then
                local restriction = value and value.data.removal_restriction
                if restriction then
                    parts[#parts + 1] = "No remove (" .. restriction .. ")"
                end
                if count ~= 0 then
                    parts[#parts + 1] = "<C-r> Refresh"
                end
            else
                if key == "term" then
                    if
                        value
                        and value.data
                        and value.data.terminal
                        and value.data.terminal.running
                    then
                        parts[#parts + 1] = "<C-r> Refresh dir"
                    end
                    if
                        help.term_binding(
                            mappings,
                            help_options,
                            mode:sub(1, 1) == "i" and "i" or "n",
                            help.completed_key
                        )
                    then
                        parts[#parts + 1] = help.completed_key
                            .. (show_completed and " Hide completed" or " Show completed")
                    end
                end
                if not attention_only then
                    parts[#parts + 1] = path_mode and "<Tab> complete path" or "<Tab> contexts"
                end
            end
            parts[#parts + 1] = hint or ""
            return table.concat(
                vim.tbl_filter(function(part)
                    return part ~= ""
                end, parts),
                "  "
            )
        end
    end
    picker_opts.on_input_filter_cb = function(prompt)
        actions.clear_transient_action_status(picker)
        if worktree_resume_key and prompt ~= initial then
            worktree_resume_key = nil
        end
        if terminal_reselect and prompt ~= terminal_reselect.prompt then
            terminal_reselect = nil
        end
        local next_context, rest = pending_context_prefix(prompt)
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
                retain_literal_prefix(trimmed)
                prompt = trimmed
            end
        end
        if context_key() == "wt" then
            return { prompt = prompt, updated_finder = finder_for(prompt, display_options()) }
        end
        if is_directory_query(prompt) then
            if path_mode and directory_prompt == prompt then
                return { prompt = prompt }
            end
            directory_prompt = prompt
            invalidate_hydration()
            local updated_finder = directory_finder(prompt, display_options())
            selection.queue(picker, updated_finder, path_selection_key(prompt, picker))
            path_mode = true
            picker._sess_path_mode = true
            return { prompt = prompt, updated_finder = updated_finder }
        end
        if path_mode then
            path_mode = false
            directory_prompt = nil
            picker._sess_path_mode = false
            picker._sess_directory_context = nil
            local updated_finder = finder_for(prompt, display_options(), true)
            selection.queue(picker, updated_finder, selection.current_key(picker))
            return { prompt = prompt, updated_finder = updated_finder }
        end
        return { prompt = prompt }
    end

    current_line = function()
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

    selected_value = function()
        local selected
        if picker.get_selection then
            selected = picker:get_selection()
        else
            selected = action_state.get_selected_entry()
        end
        local value = selected and selected.value
        -- Configured paths are directory rows too, but only browsed rows have
        -- a prompt for path completion.
        local browsed_directory = value ~= nil and value.directory == true and value.prompt ~= nil
        if
            not value
            or (value.provider or "ss") ~= context_key()
            or browsed_directory ~= path_mode
            or (attention_only and not attention.eligible(value.data))
        then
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

    local function run_worktree_action(buf, value, remove)
        local data = value and value.data
        local prompt = current_line()
        if not data or data.repo ~= worktree_repo or data.prompt ~= prompt or pending_worktree then
            return
        end
        if remove and data.row.kind ~= "worktree" then
            return
        end

        local token = {}
        pending_worktree = token
        local function valid()
            return pending_worktree == token and picker_is_alive() and current_line() == prompt
        end
        vim.schedule(function()
            if not valid() then
                if pending_worktree == token then
                    pending_worktree = nil
                end
                return
            end
            local action = remove and worktree_ui.remove or worktree_ui.activate
            local reopen
            action(data.repo, data.row, {
                valid = valid,
                before_open = function()
                    reopen = actions.close_for_transition(buf, picker, value)
                end,
                done = function(status)
                    if reopen and status == "failed" then
                        actions.offer_resume(reopen)
                    end
                    if pending_worktree == token then
                        pending_worktree = nil
                        if picker_is_alive() and (status == "failed" or status == "removed") then
                            clear_view()
                            discover_worktrees()
                            refresh_view(current_line())
                        end
                    end
                end,
            })
        end)
    end

    local function action_blocked()
        return pending_context_prefix(current_line()) or picker._sess_action_pending
    end

    local function capture_layout_buffers()
        local buffers = {}
        local function track(buf)
            if buf and vim.api.nvim_buf_is_valid(buf) then
                local options = vim.bo[buf]
                if
                    not options.buflisted
                    and (options.buftype == "nofile" or options.buftype == "prompt")
                then
                    buffers[#buffers + 1] = buf
                end
            end
        end
        local layout = picker.layout or {}
        for _, name in ipairs({ "prompt", "results", "preview" }) do
            local window = layout[name]
            if window then
                track(window.bufnr)
                local border = window.border and window.border.winid
                if border and vim.api.nvim_win_is_valid(border) then
                    track(vim.api.nvim_win_get_buf(border))
                end
            end
        end
        return buffers
    end

    local function close_after_terminal_action(buf, buffers)
        local detached = not picker_is_alive()
        if detached then
            if action_state.get_current_picker(buf) ~= picker then
                return
            end
            -- An owner switch can unmount the floats without executing
            -- Telescope's close action. Its cache needs a live prompt window.
            picker.cache_picker = false
        end
        telescope_actions.close(buf)
        if detached then
            -- Telescope's unmount skips invalid windows. Dispose only this
            -- layout's now-hidden and still transient scratch buffers.
            for _, scratch in ipairs(buffers) do
                if vim.api.nvim_buf_is_valid(scratch) and #vim.fn.win_findbuf(scratch) == 0 then
                    local options = vim.bo[scratch]
                    if
                        not options.buflisted
                        and (options.buftype == "nofile" or options.buftype == "prompt")
                    then
                        pcall(vim.api.nvim_buf_delete, scratch, { force = true })
                    end
                end
            end
        end
    end

    local function perform_terminal_action(buf, value, id, enters_view)
        local data = value.data
        local layout_buffers = enters_view and capture_layout_buffers()
        local destination, ok, err, result, diagnostics
        local function execute()
            ok, err, result, diagnostics = terminals.execute(data, id)
            destination = vim.api.nvim_get_current_win()
        end
        local origin = picker.original_win_id
        local called, exception = pcall(function()
            if enters_view and origin then
                if not vim.api.nvim_win_is_valid(origin) then
                    ok, err = false, "the picker origin window closed; reopen the terminal picker"
                    return
                end
                -- An action must open views relative to the editor, not in the
                -- prompt float. Keep the picker alive on a revalidation failure.
                vim.api.nvim_win_call(origin, execute)
            else
                execute()
            end
        end)
        picker._sess_action_pending = false
        terminal_preview_paused = false
        if not called then
            ok, err = false, exception
        end
        log.diagnostics(diagnostics)
        if not ok then
            log.error(err)
            if picker_is_alive() then
                -- A refresh can automatically select a replacement or a
                -- newly completed row. Do not treat that as user selection.
                terminal_reselect = { prompt = current_line() }
                preview.invalidate(picker)
                refresh_view(terminal_reselect.prompt)
                picker._sess_action_status = "Failed: " .. vim.fn.strtrans(tostring(err))
            elseif enters_view then
                close_after_terminal_action(buf, layout_buffers)
            end
        elseif enters_view then
            close_after_terminal_action(buf, layout_buffers)
            if destination and vim.api.nvim_win_is_valid(destination) then
                vim.api.nvim_set_current_win(destination)
            end
        elseif result ~= false and picker_is_alive() then
            if id == "inspect" then
                help.show_inspect(
                    buf,
                    providers.by_key.term.details(data, value.reported_directory, value.agent_entry),
                    "Inspect terminal"
                )
            else
                refresh_view(current_line())
            end
        end
    end

    local function run_terminal_action(buf, value, id)
        local data = value and value.data
        if not data or action_blocked() then
            return
        end
        if terminal_reselect then
            picker._sess_action_status =
                "Failed: reselect a terminal (<C-n>/<C-p>) or edit the query"
            return
        end
        local action = terminals.action(data, id)
        if not action or not action.available then
            if id == "remove" and action and data.kind == "persistent" then
                log.error(action.reason)
            end
            return
        end

        picker._sess_action_pending = true
        local enters_view = id == "open" or id == "history" or id == "browse"
        if not enters_view then
            return perform_terminal_action(buf, value, id, false)
        end
        -- Telescope queues buffer swaps while rendering a preview. Let already
        -- scheduled swaps finish while the windows still exist, and prevent
        -- newer preview work from racing an owner switch that closes them.
        terminal_preview_paused = true
        preview.invalidate(picker)
        local prompt, generation = current_line(), context_generation
        vim.schedule(function()
            if
                picker_is_alive()
                and generation == context_generation
                and prompt == current_line()
            then
                perform_terminal_action(buf, value, id, true)
            else
                picker._sess_action_pending = false
                terminal_preview_paused = false
            end
        end)
    end

    local function toggle_completed()
        if action_blocked() then
            return
        end
        show_completed = not show_completed
        help_options.show_completed = show_completed
        apply_sorting()
        preview.invalidate(picker)
        if not refresh_view(current_line()) then
            show_completed = not show_completed
            help_options.show_completed = show_completed
            invalidate_terminal_listing()
            apply_sorting()
        end
    end

    local function activate(buf)
        local value = selected_value()
        if not value then
            return
        end
        if context_key() == "wt" then
            return run_worktree_action(buf, value, false)
        end
        if value.directory then
            if path.normalize_existing(value.path) ~= value.path then
                log.error("selected directory is no longer available")
                return refresh_view(current_line())
            end
            if is_session() then
                return actions.enter(buf, value)
            end
            local anchor = workspace_state.get_workspace_anchor()
            local reopen = actions.close_for_transition(buf, picker, value)
            local ok, err, _, diagnostics = api.workspace.switch(value.path)
            actions.transition_result(reopen, ok, err, diagnostics)
            if ok then
                switch_feedback.workspace(anchor)
            end
            return
        end
        if is_session() then
            local found, failure, item = api.session.get(value)
            if found and item.metadata.created_at == value.metadata.created_at then
                return actions.enter(buf, value)
            end
            log.error(failure or "selected session changed")
            return refresh_view(current_line())
        end
        if context_key() == "term" then
            for _, action in ipairs(terminals.actions(value.data)) do
                if action.default then
                    return run_terminal_action(buf, value, action.id)
                end
            end
            return
        end
        if context_key() == "agent" then
            local action = attention.actions(value.data).focus
            if not action.available then
                log.error(action.reason)
                return refresh_view(current_line())
            end
            if not attention_only then
                local ok, err = providers.by_key.agent.available(value.data)
                if not ok then
                    log.error(err)
                    return refresh_view(current_line())
                end
            end
            local reopen = actions.close_for_transition(buf, picker, value)
            local ok, err, _, diagnostics = attention.focus(value.data, attention_only)
            actions.transition_result(reopen, ok, err, diagnostics)
            return
        end
        local key = context_key()
        local provider = providers.by_key[key]
        local ok, err = provider.available(value.data)
        if not ok then
            log.error(err)
            return refresh_view(current_line())
        end
        local anchor = key == "ws" and workspace_state.get_workspace_anchor()
        local reopen
        if not provider.keep_open then
            reopen = actions.close_for_transition(buf, picker, value)
        end
        local success, failure, item, diagnostics = provider.enter(value.data)
        actions.transition_result(reopen, success, failure, diagnostics)
        if success then
            if key == "trash" then
                log.info(snapshot.restored(item))
            elseif key == "ws" then
                switch_feedback.workspace(anchor)
            elseif key == "mark" then
                switch_feedback.session(item)
            end
        end
        if picker_is_alive() then
            refresh_view(current_line())
            if success and key == "trash" then
                picker._sess_action_status = "Snapshot restored; not loaded"
            end
        end
    end

    picker_opts.attach_mappings = function(prompt_bufnr, map)
        local key = help.help_key(help_options)
        local function session_action(mode, binding, buf)
            local action = mappings[mode] and mappings[mode][binding]
            if action == actions.mark_session then
                return action(buf, selected_value())
            elseif vim.is_callable(action) then
                return action(buf)
            elseif type(action) == "string" then
                vim.api.nvim_feedkeys(vim.keycode(action), "in", false)
            end
        end
        for _, mode in ipairs({ "i", "n" }) do
            local mode_mappings = mappings[mode] or {}
            local function allows_mapping(binding)
                return actions.allows_context_mapping(context_key(), mode_mappings[binding])
            end
            local common = {
                ["<Tab>"] = function(buf)
                    if is_directory_query(current_line()) then
                        return complete_selected_directory(buf)
                    end
                    if not attention_only then
                        switch(query.cycle(context, 1))
                    end
                end,
                ["<S-Tab>"] = function()
                    if not attention_only then
                        switch(query.cycle(context, -1))
                    end
                end,
                ["<C-u>"] = function()
                    picker:reset_prompt("")
                end,
                ["<C-l>"] = complete_selected_directory,
                ["<BS>"] = function()
                    if current_line() == "" then
                        if not (is_session() or attention_only) then
                            switch(1)
                        end
                    elseif mode == "i" then
                        vim.api.nvim_feedkeys(vim.keycode("<BS>"), "in", false)
                    else
                        vim.cmd.normal({ args = { "h" }, bang = true })
                    end
                end,
                ["<CR>"] = function(buf)
                    if action_blocked() then
                        return
                    end
                    local action = mode_mappings["<CR>"]
                    if not is_session() or action == nil or action == actions.enter then
                        return activate(buf)
                    end
                    return session_action(mode, "<CR>", buf)
                end,
            }
            local inspect_key = help.inspect_key
            if key ~= inspect_key and mode_mappings[inspect_key] == nil then
                common[inspect_key] = function(buf)
                    local provider = providers.by_key[context_key()]
                    if context_key() == "term" then
                        run_terminal_action(buf, selected_value(), "inspect")
                    elseif provider and provider.can_inspect then
                        local value = not action_blocked() and selected_value()
                        local action = attention.actions(value and value.agent_entry).inspect
                        if provider.can_inspect(value) and action.available then
                            help.show_inspect(buf, preview.inspect(value))
                        end
                    else
                        vim.api.nvim_feedkeys(vim.keycode(inspect_key), "in", false)
                    end
                end
            end
            if help.term_binding(mappings, help_options, mode, help.completed_key) then
                common[help.completed_key] = function()
                    if context_key() == "term" then
                        toggle_completed()
                    else
                        vim.api.nvim_feedkeys(vim.keycode(help.completed_key), "in", false)
                    end
                end
            end
            if help.term_binding(mappings, help_options, mode, help.terminal_actions_key) then
                common[help.terminal_actions_key] = function(buf)
                    if context_key() ~= "term" then
                        return vim.api.nvim_feedkeys(
                            vim.keycode(help.terminal_actions_key),
                            "in",
                            false
                        )
                    end
                    local value = not action_blocked() and selected_value()
                    if not value then
                        return
                    end
                    local prompt, generation = current_line(), context_generation
                    help.show_terminal_actions(buf, terminals.actions(value.data), function(id)
                        -- The menu belongs to the original snapshot, even if a
                        -- directory/agent redraw refreshed the Telescope rows.
                        if
                            picker_is_alive()
                            and context_generation == generation
                            and current_line() == prompt
                        then
                            run_terminal_action(buf, value, id)
                        end
                    end)
                end
            end
            local acknowledge_key = help.acknowledge_key
            if key ~= acknowledge_key and mode_mappings[acknowledge_key] == nil then
                common[acknowledge_key] = function()
                    local provider = providers.by_key[context_key()]
                    if
                        not (provider and (provider.can_inspect or provider.can_acknowledge_agent))
                    then
                        vim.api.nvim_feedkeys(vim.keycode(acknowledge_key), "in", false)
                    elseif not action_blocked() then
                        local value = selected_value()
                        local entry = value and value.agent_entry
                        local ok, err, _, diagnostics = attention.acknowledge(entry)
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
            common["<C-r>"] = function(buf)
                if context_key() == "wt" then
                    clear_view()
                    discover_worktrees()
                    refresh_view(current_line())
                elseif context_key() == "term" then
                    local value = not action_blocked() and selected_value()
                    if terminal_listing and value and value.provider == "term" and value.data then
                        terminal_listing.refresh_directory(value.data)
                    end
                elseif allows_mapping("<C-r>") and mode_mappings["<C-r>"] then
                    return session_action(mode, "<C-r>", buf)
                else
                    vim.api.nvim_feedkeys(vim.keycode("<C-r>"), "in", false)
                end
            end
            local navigation = {
                ["<C-n>"] = telescope_actions.move_selection_next,
                ["<C-p>"] = telescope_actions.move_selection_previous,
            }
            local telescope_defaults = require("telescope.config").values.default_mappings or {}
            for _, binding in ipairs({ "<Up>", "<Down>", "j", "k", "gg", "G", "H", "M", "L" }) do
                local move = telescope_defaults[mode] and telescope_defaults[mode][binding]
                if mode_mappings[binding] == nil and key ~= binding and vim.is_callable(move) then
                    navigation[binding] = move
                end
            end
            for binding, move in pairs(navigation) do
                common[binding] = function(buf)
                    if allows_mapping(binding) and mode_mappings[binding] ~= nil then
                        if not pending_context_prefix(current_line()) then
                            return session_action(mode, binding, buf)
                        end
                    elseif terminal_reselect or picker._sess_pending_selection_restore then
                        local before = selection.current_key(picker)
                        move(buf)
                        local after = selection.current_key(picker)
                        local moved = after and not vim.deep_equal(after, before)
                        if moved then
                            selection.update_pending(picker, after)
                        end
                        if
                            terminal_reselect
                            and not picker._sess_pending_selection_restore
                            and after
                            and (moved or picker.manager:num_results() == 1)
                        then
                            terminal_reselect = nil
                            picker._sess_action_status = nil
                        end
                    else
                        worktree_resume_key = nil
                        return move(buf)
                    end
                end
            end
            common["<C-d>"] = function(buf)
                if action_blocked() then
                    return
                end
                if allows_mapping("<C-d>") then
                    return session_action(mode, "<C-d>", buf)
                elseif context_key() == "wt" then
                    return run_worktree_action(buf, selected_value(), true)
                elseif context_key() == "mark" then
                    local result = actions.clear_selected_mark(buf, selected_value())
                    if result ~= nil and picker_is_alive() then
                        refresh_view(current_line())
                    end
                elseif context_key() == "term" then
                    run_terminal_action(buf, selected_value(), "remove")
                end
            end
            for binding, callback in pairs(common) do
                map(mode, binding, callback)
            end
            for binding, action in pairs(mode_mappings) do
                if binding ~= key and not common[binding] and action ~= false then
                    map(mode, binding, function(buf)
                        if
                            allows_mapping(binding) and not pending_context_prefix(current_line())
                        then
                            return session_action(mode, binding, buf)
                        end
                    end)
                end
            end
            if key and not common[key] then
                map(mode, key, function(buf)
                    if not allows_mapping(key) or mode_mappings[key] == nil then
                        help.show(
                            buf,
                            "regular",
                            mappings,
                            help_options,
                            context_key(),
                            providers.by_key[context_key()],
                            selected_value()
                        )
                    elseif selected_value() and not pending_context_prefix(current_line()) then
                        return session_action(mode, key, buf)
                    end
                end)
            end
        end
        return true
    end

    picker_opts.mappings = nil

    local sorter = opts.sorter or picker_opts.sorter
    ---@diagnostic disable-next-line: cast-local-type
    picker_opts = vim.tbl_deep_extend("force", picker_opts, opts)
    picker_opts.sorter = with_group_sorting(sorter)
    -- Mappings are installed by attach_mappings so the help key can never
    -- replace a configured action.
    picker_opts.mappings = nil
    picker_opts.action_help = nil
    picker_opts.default_text = initial
    picker_opts.prompt_prefix = label()
    local fallback_tiebreak = picker_opts.tiebreak or require("telescope.config").values.tiebreak
    picker_opts.tiebreak = function(entry, existing, prompt)
        if (is_session() or context_key() == "ws") and prompt == "" then
            -- Keep the finder's order when browsing sessions or workspaces.
            return false
        end
        return fallback_tiebreak ~= nil and fallback_tiebreak(entry, existing, prompt)
    end
    -- A caller's explicit previewer, including false, wins over the generated
    -- Sess previewer. The generated value is only a fallback when omitted.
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

    if context_key() == "ws" and opts.previewer == nil then
        picker_opts.previewer = false
    end
    picker = pickers.new(picker_opts)
    if type(picker.refresh_previewer) == "function" then
        local refresh_previewer = picker.refresh_previewer
        picker.refresh_previewer = function(self)
            if not terminal_preview_paused then
                return refresh_previewer(self)
            end
        end
    end
    update_attention_display, stop_attention_display =
        attention_display.attach(picker, picker_is_alive)
    picker._sess_update_attention_display = update_attention_display
    if
        generated_previewer
        and opts.previewer == nil
        and picker.all_previewers
        and #picker.all_previewers == 0
    then
        -- A previewer mounted later still needs Telescope's normal teardown.
        picker.all_previewers[1] = generated_previewer
    end
    regular_prompt_title = picker.prompt_title
    update_worktree_title()
    if picker.get_status_updater then
        -- Telescope right-aligns over the prompt. Anchor status after the
        -- input so Neovim clips it even before the next finder update.
        picker.get_status_updater = function(self, win, buf)
            return function(...)
                if
                    self.closed
                    or not vim.api.nvim_win_is_valid(win)
                    or not vim.api.nvim_buf_is_valid(buf)
                then
                    return
                end
                vim.api.nvim_buf_set_extmark(buf, prompt_status_ns, 0, 0, {
                    id = 1,
                    virt_text = { { self:get_status_text(...), "TelescopePromptCounter" } },
                    virt_text_pos = prompt_status_pos,
                })
            end
        end
    end
    if opts.get_status_text == nil and picker.set_selection and picker.get_status_updater then
        -- Telescope updates the prompt status when results change, not when
        -- the cursor moves between rows with different actions.
        local set_selection = picker.set_selection
        picker.set_selection = function(self, row)
            set_selection(self, row)
            if picker_is_alive() then
                self:get_status_updater(self.prompt_win, self.prompt_bufnr)()
            end
        end
    end
    regular_sorting, regular_selection, regular_scroller =
        picker.sorting_strategy, picker.selection_strategy, picker.scroller
    worktree_scroller = regular_scroller
    if regular_scroller and regular_sorting ~= "ascending" then
        worktree_scroller =
            require("telescope.pickers.scroller").create(picker.scroll_strategy, "ascending")
    end
    apply_sorting()
    selection.attach(picker)
    if type(picker.register_completion_callback) == "function" then
        picker:register_completion_callback(function()
            if workspace_groups.enabled(context_key()) then
                workspace_groups.render(picker)
            end
            update_attention_display()
        end)
    end
    picker._sess_context = context_key()
    picker._sess_context_generation = context_generation
    picker._sess_path_mode = path_mode
    picker._sess_directory_context = initial_directory_context
    initial_directory_context = nil
    picker._sess_help_kind = "regular"
    picker._sess_help_mappings = mappings
    picker._sess_help_options = help_options
    picker._sess_search_options = search_options
    picker._sess_sort_mode = search_options.sort or "default"
    picker._sess_workspace_finder = function()
        return finder_for(current_line(), display_options(), false)
    end
    picker._sess_capture_resume = function(value)
        local resume_state = {
            context = context,
            prompt = current_line(),
            key = selection.resume_key(value),
            worktree_origin = context_key() == "wt" and worktree_origin or nil,
        }
        return function()
            make_picker(opts, resume_state)
        end
    end
    picker:find()
    retain_literal_prefix(initial)
    install_hydration_close_hooks()
    sync_preview()
    local resume_key = resume and resume.key
    if context_key() == "wt" then
        worktree_resume_key, resume_key = resume_key, nil
        discover_worktrees()
    end
    if type(picker.refresh) == "function" then
        refresh_preserving_selection(
            finder_for(initial, display_options(), not path_mode),
            resume_key
        )
    end
    picker._sess_layout_stop = layout.on_resize(picker, function(width, result_width)
        local before = picker.previewer
        sync_preview()
        if before ~= picker.previewer then
            width, result_width = nil, nil
        end
        local prompt = action_state.get_current_line and current_line() or initial
        finder_layout_revision = finder_layout_revision + 1
        refresh_preserving_selection(
            finder_for(prompt, display_options(width, result_width), false)
        )
    end)
end

local M = {}

function M.sess(opts)
    return make_picker(opts)
end

return M
