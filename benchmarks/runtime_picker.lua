-- Real Telescope in headless Neovim. Timings use prompt/action APIs and end when the
-- expected preview is visible in the window buffer; they exclude key mapping and client rendering.
return function(config, bench)
    if #config.deps ~= 2 then
        return "provide both --telescope and --plenary"
    end
    local nvim, uv = vim.api, vim.uv
    local store, _, code = uv.fs_lstat(config.store)
    assert(not store and code == "ENOENT", "runtime picker requires a fresh disposable store")
    -- Keep the actual Sess preview pane above its responsive width cutoff.
    nvim.nvim_set_option_value("columns", 200, {})
    nvim.nvim_set_option_value("lines", 48, {})
    bench.source_plugin()
    bench.setup({ auto_save = false, notifications = { enabled = false } })

    local sessions = require("sess.api").session
    local matching, total, moves = 25, 30, 20
    local function session_id(index)
        return (index <= matching and "needle-" or "other-") .. ("%02d"):format(index)
    end
    for index = 1, total do
        local id = session_id(index)
        local cwd = bench.project(id)
        local path = cwd .. "/file.txt"
        assert(vim.fn.writefile({ id }, path) == 0)
        bench.checked(sessions.create(cwd, { id = id, name = id }))
        vim.cmd.edit(vim.fn.fnameescape(path))
        bench.checked(sessions.save())
        bench.checked(sessions.unload(id))
    end

    local actions = require("telescope.actions")
    local telescope_state = require("telescope.state")
    local open = require("telescope._extensions.sess.pickers").sess
    local storage = require("sess.storage")
    local counters, restores = {}, {}
    -- storage.list enumerates the sessions directory; list_metadata is the catalog entry point.
    bench.count_calls(storage, {
        list = "session_directory_scans",
        list_metadata = "metadata_list_calls",
    }, counters, restores)

    local function snapshot()
        return {
            started = uv.hrtime(),
            scans = counters.session_directory_scans,
            lists = counters.metadata_list_calls,
        }
    end
    local function report(stage, before, extra)
        local sample = {
            elapsed_ms = (uv.hrtime() - before.started) / 1e6,
            session_directory_scans = counters.session_directory_scans - before.scans,
            metadata_list_calls = counters.metadata_list_calls - before.lists,
        }
        bench.add(stage, vim.tbl_extend("force", sample, extra or {}))
    end

    local function wait_for(description, condition)
        assert(vim.wait(5000, condition, 1), "Telescope did not " .. description)
    end
    local function preview_window(picker)
        local status = telescope_state.get_status(picker.prompt_bufnr)
        local preview = status.layout and status.layout.preview
        return preview and preview.winid
    end
    local function preview_matches(picker, id)
        local entry = picker:get_selection()
        local win = preview_window(picker)
        if not (entry and entry.value.id == id and win and nvim.nvim_win_is_valid(win)) then
            return false
        end
        local first = nvim.nvim_buf_get_lines(nvim.nvim_win_get_buf(win), 0, 1, false)[1]
        return first and first:match("^Session:%s+(.+)$") == id
    end

    for _ = 1, config.samples do
        local picker, completions = nil, 0
        local before = snapshot()
        open({
            initial_mode = "normal",
            layout_strategy = "horizontal",
            search = { sort = "name" },
            on_complete = {
                function(current)
                    picker = current
                    completions = completions + 1
                end,
            },
        })
        wait_for("open with all saved sessions and the first preview", function()
            return picker
                and picker.manager:num_results() == total
                and preview_matches(picker, session_id(1))
        end)
        report("open", before, { saved_sessions = total })

        local completed = completions
        before = snapshot()
        picker:set_prompt("name=needle")
        wait_for("filter to the matching sessions and preview the first", function()
            return completions > completed
                and picker.manager:num_results() == matching
                and preview_matches(picker, session_id(1))
        end)
        report("filter", before, { matching_sessions = matching })

        -- No pacing delay: confirm each preview before issuing the next action.
        local batch = snapshot()
        for index = 2, moves + 1 do
            before = snapshot()
            actions.move_selection_next(picker.prompt_bufnr)
            wait_for("select and display the preview for " .. session_id(index), function()
                return preview_matches(picker, session_id(index))
            end)
            report("move", before)
        end
        report("move_burst", batch, { selection_moves = moves })

        local prompt_win, results_win, preview_win =
            picker.prompt_win, picker.results_win, preview_window(picker)
        actions.close(picker.prompt_bufnr)
        assert(
            not nvim.nvim_win_is_valid(prompt_win)
                and not nvim.nvim_win_is_valid(results_win)
                and not nvim.nvim_win_is_valid(preview_win),
            "picker windows remained after close"
        )
    end
    for _, restore in ipairs(restores) do
        restore()
    end
end
