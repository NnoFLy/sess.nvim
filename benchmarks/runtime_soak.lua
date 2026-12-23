-- Headless resource soak. Timings are action times, not input or redraw latency.
return function(config, bench)
    local nvim, uv = vim.api, vim.uv
    local checked = bench.checked
    local session_count, switch_count, ui_cycles = 20, 500, 100
    local prefix = "runtime-soak-"
    -- This scenario must never seed or overwrite an existing store.
    local store, _, code = uv.fs_lstat(config.store)
    assert(not store and code == "ENOENT", "runtime soak requires a fresh disposable store")
    bench.source_plugin()
    bench.setup({ auto_save = false, notifications = { enabled = false } })
    local api = require("sess.api")
    local sessions = api.session
    local sidebar = require("sess.ui.sidebar")
    local picker_available = #config.deps == 2

    local function unload_all(ids, times)
        -- Keep the previous session active so the documented fallback does
        -- not reopen a session that this batch has already unloaded.
        local current = api.state.current().id
        local previous = api.state.prev()
        local function unload(id)
            local started = uv.hrtime()
            checked(sessions.unload(id))
            if times then
                times[#times + 1] = (uv.hrtime() - started) / 1e6
            end
        end
        for _, id in ipairs(ids) do
            if id ~= current and (not previous or id ~= previous.id) then
                unload(id)
            end
        end
        unload(current)
        if previous then
            assert(
                api.state.current().id == previous.id,
                "unload did not return to the previous session"
            )
            unload(previous.id)
        end
        assert(#api.state.active() == 0 and not api.state.current(), "sessions remained active")
    end

    local ids = {}
    for index = 1, session_count do
        local id = prefix .. ("%02d"):format(index)
        local cwd = bench.project(id)
        local path = cwd .. "/file.txt"
        assert(vim.fn.writefile({ id }, path) == 0)
        checked(sessions.create(cwd, { id = id, name = id }))
        vim.cmd.edit(vim.fn.fnameescape(path))
        checked(sessions.save())
        ids[index] = id
    end
    assert(#api.state.active() == session_count)
    unload_all(ids)

    local function checkpoint(stage)
        -- Let scheduled and deferred teardown run. This is a fixed settling
        -- window, not a claim that private queues are empty.
        local settled = false
        vim.defer_fn(function()
            vim.schedule(function()
                settled = true
            end)
        end, 500)
        assert(
            vim.wait(5000, function()
                return settled
            end, 10),
            "soak event loop did not settle"
        )
        collectgarbage("collect")
        collectgarbage("collect")
        local sample =
            { lua_heap_kib = collectgarbage("count"), autocmds = #nvim.nvim_get_autocmds({}) }
        if uv.walk then
            -- luv-visible handles only, including non-Sess handles in this process.
            local handles, active, timers = 0, 0, 0
            uv.walk(function(handle)
                handles = handles + 1
                if handle:is_active() then
                    active = active + 1
                    if handle:get_type() == "timer" then
                        timers = timers + 1
                    end
                end
            end)
            sample.uv_handles, sample.uv_active_handles, sample.uv_active_timers =
                handles, active, timers
        end
        bench.add(stage, sample)
    end

    local function picker_cycle()
        local prompt, results
        vim.cmd("Sess")
        assert(
            vim.wait(5000, function()
                for _, win in ipairs(nvim.nvim_list_wins()) do
                    local buf = nvim.nvim_win_get_buf(win)
                    local ft = vim.bo[buf].filetype
                    if ft == "TelescopePrompt" then
                        prompt = buf
                    elseif ft == "TelescopeResults" then
                        for _, line in ipairs(nvim.nvim_buf_get_lines(buf, 0, -1, false)) do
                            if line:find(prefix, 1, true) then
                                results = buf
                                break
                            end
                        end
                    end
                end
                return prompt ~= nil and results ~= nil
            end, 1),
            "Telescope did not display soak fixtures; check dependency compatibility and :messages"
        )
        require("telescope.actions").close(prompt)
        assert(
            vim.fn.bufwinid(prompt) == -1 and vim.fn.bufwinid(results) == -1,
            "picker did not close"
        )
    end

    local function terminal_cycle()
        vim.cmd.new()
        local buf = nvim.nvim_get_current_buf()
        local exited = false
        local job = vim.fn.jobstart({ "sh", "-c", "while IFS= read -r line; do :; done" }, {
            term = true,
            on_exit = function()
                exited = true
            end,
        })
        assert(job > 0 and vim.fn.jobwait({ job }, 0)[1] == -1, "could not start fixture terminal")
        assert(vim.fn.jobstop(job) == 1, "could not stop fixture terminal")
        assert(
            vim.wait(2000, function()
                return exited
            end, 1),
            "fixture terminal did not exit"
        )
        nvim.nvim_buf_delete(buf, { force = true })
    end

    local function timed(times, action)
        local started = uv.hrtime()
        action()
        times[#times + 1] = (uv.hrtime() - started) / 1e6
    end

    local function run_batch(stage)
        for _, id in ipairs(ids) do
            checked(sessions.load(id))
        end
        assert(#api.state.active() == session_count)

        local switches, sidebar_cycles, picker_cycles, terminal_cycles, unloads = {}, {}, {}, {}, {}
        for index = 1, switch_count do
            local id = ids[(index - 1) % session_count + 1]
            timed(switches, function()
                checked(sessions.load(id))
            end)
            assert(api.state.current().id == id, "switch did not commit target")
        end
        local function sidebar_cycle()
            checked(sidebar.open())
            assert(sidebar.is_open(), "sidebar did not open")
            checked(sidebar.close())
            assert(not sidebar.is_open(), "sidebar did not close")
        end
        for _ = 1, ui_cycles do
            timed(sidebar_cycles, sidebar_cycle)
            if picker_available then
                timed(picker_cycles, picker_cycle)
            end
        end
        for _ = 1, session_count do
            timed(terminal_cycles, terminal_cycle)
        end
        unload_all(ids, unloads)

        local sample = { sessions = session_count, picker_available = picker_available and 1 or 0 }
        local function summarize(name, times)
            local count = #times
            sample[name .. "_count"] = count
            if count > 0 then
                table.sort(times)
                sample[name .. "_median_ms"] = (
                    times[math.floor((count + 1) / 2)] + times[math.ceil((count + 1) / 2)]
                ) / 2
                sample[name .. "_p95_ms"] = times[math.ceil(0.95 * count)]
            end
        end
        summarize("switch", switches)
        summarize("sidebar_cycle", sidebar_cycles)
        summarize("picker_cycle", picker_cycles)
        summarize("terminal_cycle", terminal_cycles)
        summarize("unload", unloads)
        bench.add(stage, sample)
    end

    for batch = 1, 2 do
        local stage = "batch_" .. batch
        checkpoint(stage .. "_before")
        run_batch(stage)
        checkpoint(stage .. "_after")
    end
end
