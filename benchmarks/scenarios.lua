local config = vim.json.decode(vim.env.SESS_BENCH_INPUT)
local uv = vim.uv
local stages = {}

local function elapsed(started)
    return (uv.hrtime() - started) / 1e6
end

local function modules()
    local count = 0
    for name in pairs(package.loaded) do
        if
            name == "sess"
            or name:match("^sess%.")
            or name:match("^telescope%._extensions%.sess")
        then
            count = count + 1
        end
    end
    return count
end

local function add(stage, sample)
    stages[stage] = stages[stage] or {}
    table.insert(stages[stage], sample)
end

local function measure(stage, action)
    local function finish(started, ...)
        local duration = elapsed(started)
        add(stage, { elapsed_ms = duration, sess_modules = modules() })
        return ...
    end
    return finish(uv.hrtime(), action())
end

local function checked(ok, err, value, diagnostics)
    assert(ok, err)
    if diagnostics and #diagnostics > 0 then
        error(vim.inspect(diagnostics))
    end
    return value
end

local function setup(opts)
    opts = opts or {}
    opts.store_path, opts.auto_resume = config.store, false
    checked(require("sess").setup(opts))
end

local function quiet_setup()
    setup({ auto_save = false, notifications = { enabled = false } })
end

local function source_plugin()
    dofile(config.repo .. "/plugin/sess.lua")
end

local function project(name)
    local cwd = config.projects .. "/" .. name
    vim.fn.mkdir(cwd, "p")
    return cwd
end

local function instrument(target, key, wrapper, restores)
    local original = assert(target[key], "missing instrumentation seam: " .. key)
    target[key] = wrapper(original)
    table.insert(restores, function()
        target[key] = original
    end)
end

local function count_calls(target, names, counters, restores)
    for key, label in pairs(names) do
        counters[label] = 0
        instrument(target, key, function(original)
            return function(...)
                counters[label] = counters[label] + 1
                return original(...)
            end
        end, restores)
    end
end

local fs_calls = {
    fs_scandir = "uv_scandir_calls",
    fs_scandir_next = "uv_scandir_next_calls",
    fs_stat = "uv_stat_calls",
    fs_lstat = "uv_lstat_calls",
    fs_fstat = "uv_fstat_calls",
    fs_open = "uv_open_calls",
    fs_read = "uv_read_calls",
}

local cases = {}

function cases.startup()
    measure("registration", source_plugin)
    assert(vim.fn.exists(":Sess") == 2, ":Sess not registered")
    measure("setup", setup)
    add("registration_plus_setup", {
        elapsed_ms = stages.registration[1].elapsed_ms + stages.setup[1].elapsed_ms,
        sess_modules = stages.setup[1].sess_modules,
    })
end

function cases.completion()
    local started = uv.hrtime()
    source_plugin()
    setup()
    local matches = measure("first", function()
        return vim.fn.getcompletion("Sess lo", "cmdline")
    end)
    add("through_first", { elapsed_ms = elapsed(started), sess_modules = modules() })
    assert(vim.tbl_contains(matches, "load"), vim.inspect(matches))
end

function cases.command()
    local started = uv.hrtime()
    source_plugin()
    setup()
    measure("first_sidebar", function()
        vim.cmd("Sess sidebar")
    end)
    add("through_first_sidebar", { elapsed_ms = elapsed(started), sess_modules = modules() })
    assert(require("sess.ui.sidebar").is_open(), ":Sess sidebar did not open")
end

function cases.picker()
    local started = uv.hrtime()
    source_plugin()
    setup()
    if #vim.api.nvim_get_runtime_file("lua/telescope/init.lua", false) == 0 then
        return "telescope module is not on runtimepath"
    end
    if #vim.api.nvim_get_runtime_file("lua/plenary/async/init.lua", false) == 0 then
        return "plenary.async module is not on runtimepath"
    end
    local function open(stage)
        return measure(stage, function()
            vim.cmd("Sess")
            local prompt
            assert(
                vim.wait(5000, function()
                    local found = false
                    for _, win in ipairs(vim.api.nvim_list_wins()) do
                        local buf = vim.api.nvim_win_get_buf(win)
                        local ft = vim.bo[buf].filetype
                        if ft == "TelescopePrompt" then
                            prompt = buf
                        elseif ft == "TelescopeResults" then
                            local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
                            for _, line in ipairs(lines) do
                                if line:find("bench-0001", 1, true) then
                                    found = true
                                    break
                                end
                            end
                        end
                    end
                    return found and prompt ~= nil
                end, 1),
                "picker did not display fixture results; check dependency compatibility and :messages"
            )
            return prompt
        end)
    end
    local first = open("first_results")
    add("through_first_results", { elapsed_ms = elapsed(started), sess_modules = modules() })
    require("telescope.actions").close(first)
    assert(
        not vim.api.nvim_buf_is_valid(first) or vim.fn.bufwinid(first) == -1,
        "picker did not close"
    )
    open("reopen_results")
end

function cases.seed_catalog()
    quiet_setup()
    if config.size == 0 then
        return
    end
    local name = "bench-0001"
    local sessions = require("sess.api").session
    local first = checked(sessions.create(project(name), { id = name, name = name }))
    local template = vim.deepcopy(first.metadata)
    for i = 2, config.size do
        name = ("bench-%04d"):format(i)
        template.cwd, template.name = project(name), name
        -- Seed external records with this revision's metadata schema. Do not
        -- benchmark 1,000 catalog rewrites as part of the list fixture setup.
        local directory = config.store .. "/sessions/" .. name
        vim.fn.mkdir(directory, "p")
        assert(vim.fn.writefile({ vim.json.encode(template) }, directory .. "/metadata.json") == 0)
    end
end

function cases.catalog()
    quiet_setup()
    local session = require("sess.api").session
    local function check_list(...)
        local items = checked(...)
        if #items ~= config.size then
            error(("expected %d catalog rows, got %d"):format(config.size, #items))
        end
    end
    check_list(session.list())
    for _ = 1, config.samples do
        check_list(measure("list", session.list))
    end
    -- Count separately so wrappers do not distort the timing samples.
    local counters, restores = {}, {}
    count_calls(uv, fs_calls, counters, restores)
    for _ = 1, config.samples do
        for key in pairs(counters) do
            counters[key] = 0
        end
        check_list(session.list())
        add("list_work", vim.deepcopy(counters))
    end
    for _, restore in ipairs(restores) do
        restore()
    end
end

function cases.seed_switch()
    quiet_setup()
    local sessions = require("sess.api").session
    local tabs, windows, files = 1, 1, 1
    if config.layout == "large" then
        tabs, windows, files = 2, 2, 10
    end
    for _, id in ipairs({ "switch-a", "switch-b" }) do
        local cwd = project(config.layout .. "-" .. id)
        checked(sessions.create(cwd, { id = id, name = id }))
        for i = 1, files do
            local path = cwd .. ("/file-%02d.txt"):format(i)
            assert(vim.fn.writefile({ id .. " " .. i }, path) == 0)
            vim.cmd.badd(vim.fn.fnameescape(path))
        end
        local index = 1
        for t = 1, tabs do
            for w = 1, windows do
                local path = vim.fn.fnameescape(cwd .. ("/file-%02d.txt"):format(index))
                index = index + 1
                if w > 1 then
                    vim.cmd.vsplit(path)
                elseif t > 1 then
                    vim.cmd.tabedit(path)
                else
                    vim.cmd.edit(path)
                end
            end
        end
        checked(sessions.save())
    end
end

local function check_switch(api, id, ...)
    checked(...)
    assert(api.state.current().id == id, "switch did not commit target")
    local expected = config.layout == "large" and 2 or 1
    local tabs = vim.api.nvim_list_tabpages()
    assert(#tabs == expected, "switch did not restore target tabs")
    for index, tab in ipairs(tabs) do
        local windows = vim.api.nvim_tabpage_list_wins(tab)
        local term = id == "switch-a" and index == config.terminal_tab and config.terminal_buf
        assert(#windows == expected + (term and 1 or 0), "switch did not restore target windows")
        local found_terminal = false
        for _, win in ipairs(windows) do
            local buf = vim.api.nvim_win_get_buf(win)
            if buf == term then
                found_terminal = true
            else
                local name = vim.api.nvim_buf_get_name(buf)
                assert(name:find(id, 1, true), "switch did not restore target file: " .. name)
            end
        end
        assert(not term or found_terminal, "switch did not restore the live terminal")
    end
    if config.terminal_job then
        assert(vim.fn.jobwait({ config.terminal_job }, 0)[1] == -1, "terminal job stopped")
    end
end

local function instrument_switch(counters, restores)
    for module, methods in pairs({
        ["sess.lifecycle.load"] = { validate = "target_validation" },
        ["sess.lifecycle.save"] = { outgoing = "outgoing_save", touch = "metadata_touch" },
        ["sess.editor"] = { capture = "layout_capture", restore = "layout_restore" },
        ["sess.terminal.views"] = { reconcile = "terminal_reconcile" },
        ["sess.lifecycle.observer"] = { finish = "observers_finish" },
    }) do
        local target = require(module)
        for key, label in pairs(methods) do
            instrument(target, key, function(original)
                local function finish(started, ...)
                    local duration = elapsed(started)
                    counters[label .. "_ms"] = (counters[label .. "_ms"] or 0) + duration
                    counters[label .. "_calls"] = (counters[label .. "_calls"] or 0) + 1
                    return ...
                end
                return function(...)
                    return finish(uv.hrtime(), original(...))
                end
            end, restores)
        end
    end
end

function cases.switch_active()
    quiet_setup()
    local api = require("sess.api")
    local id = "switch-b"
    local function load_next(stage)
        id = id == "switch-a" and "switch-b" or "switch-a"
        if stage then
            check_switch(
                api,
                id,
                measure(stage, function()
                    return api.session.load(id)
                end)
            )
        else
            check_switch(api, id, api.session.load(id))
        end
    end
    load_next()
    load_next()
    load_next()
    if config.live_terminal then
        config.terminal_tab = vim.api.nvim_tabpage_get_number(vim.api.nvim_get_current_tabpage())
        vim.cmd.vsplit()
        vim.cmd.enew()
        config.terminal_buf = vim.api.nvim_get_current_buf()
        config.terminal_job = vim.fn.jobstart({ "sh", "-c", "read -r line" }, { term = true })
        assert(config.terminal_job > 0, "could not start fixture terminal")
    end
    for _ = 1, config.samples do
        load_next("load_return")
        measure("redraw_after_load", function()
            vim.cmd.redraw()
        end)
    end
    local counters, restores = {}, {}
    instrument_switch(counters, restores)
    for _ = 1, config.samples do
        for key in pairs(counters) do
            counters[key] = nil
        end
        load_next()
        add("inclusive_stage_profile", vim.deepcopy(counters))
    end
    for _, restore in ipairs(restores) do
        restore()
    end
    if config.terminal_job then
        assert(vim.fn.jobstop(config.terminal_job) == 1)
    end
end

function cases.switch_inactive()
    quiet_setup()
    local api = require("sess.api")
    assert(not api.state.current(), "inactive fixture unexpectedly already loaded")
    check_switch(
        api,
        "switch-b",
        measure("load_return", function()
            return api.session.load("switch-b")
        end)
    )
    measure("redraw_after_load", function()
        vim.cmd.redraw()
    end)
end

function cases.idle()
    quiet_setup()
    local active = require("sess.api.active")
    local sidebar = require("sess.ui.sidebar")
    if config.sidebar then
        assert(sidebar.open())
    end
    -- Exclude the initial render and its first async refresh from observation.
    vim.wait(200, function()
        return false
    end)
    local counters, restores = {}, {}
    count_calls(uv, fs_calls, counters, restores)
    count_calls(uv, { spawn = "uv_spawn_calls" }, counters, restores)
    count_calls(vim, { system = "vim_system_calls" }, counters, restores)
    count_calls(active, { snapshot_async = "snapshot_async_requests" }, counters, restores)
    count_calls(vim.api, {
        nvim_buf_set_lines = "buf_set_lines_calls",
        nvim_buf_set_extmark = "buf_set_extmark_calls",
        nvim_buf_clear_namespace = "buf_clear_namespace_calls",
    }, counters, restores)
    for _ = 1, config.samples do
        for key in pairs(counters) do
            counters[key] = 0
        end
        local timer, last = assert(uv.new_timer()), uv.hrtime()
        local started, max_gap, ticks = last, 0, 0
        timer:start(
            10,
            10,
            vim.schedule_wrap(function()
                local now = uv.hrtime()
                max_gap = math.max(max_gap, (now - last) / 1e6)
                last, ticks = now, ticks + 1
            end)
        )
        vim.wait(config.idle_ms, function()
            return false
        end, 5)
        timer:stop()
        timer:close()
        local row = vim.deepcopy(counters)
        row.elapsed_ms = elapsed(started)
        row.max_tick_lateness_ms = math.max(max_gap, elapsed(last)) - 10
        row.max_tick_lateness_ms = math.max(0, row.max_tick_lateness_ms)
        row.heartbeat_ticks = ticks
        add("observation", row)
    end
    for _, restore in ipairs(restores) do
        restore()
    end
end

function cases.ui_agents()
    local child = vim.tbl_extend("force", config, {
        case = "ui_agents_observe",
        result = config.result .. ".child",
    })
    local stderr = {}
    local channel = vim.fn.jobstart({
        vim.v.progpath,
        "--embed",
        "-u",
        "NONE",
        "-i",
        "NONE",
        "--noplugin",
        "-n",
        "-c",
        [[lua vim.api.nvim_create_autocmd('VimEnter', { once = true, callback = function()
            vim.schedule(function() dofile(vim.env.SESS_BENCH_SCRIPT) end)
        end })]],
    }, {
        env = { SESS_BENCH_INPUT = vim.json.encode(child) },
        stderr_buffered = true,
        on_stderr = function(_, lines)
            stderr = lines
        end,
    })
    assert(channel > 0, "could not start embedded Neovim")
    -- Raw transport, as in tests/cases/startup_ui2.lua. The parent drains but
    -- does not render redraw notifications from the child.
    assert(vim.fn.chansend(
        channel,
        vim.mpack.encode({
            0,
            1,
            "nvim_ui_attach",
            { 80, 24, { rgb = true, ext_linegrid = true } },
        })
    ) > 0, "could not send nvim_ui_attach")
    local status = vim.fn.jobwait({ channel }, config.idle_ms + 10000)[1]
    if status == -1 then
        vim.fn.jobstop(channel)
    end
    assert(
        status == 0,
        ("embedded Neovim exited with status %d:\n%s"):format(status, table.concat(stderr, "\n"))
    )
    stages = vim.json.decode(table.concat(vim.fn.readfile(child.result), "\n")).stages
end

local function seed_registered_agent(api, with_agent)
    local background = checked(api.session.create(project("agent-background")))
    local current = checked(api.session.create(project("agent-current")))
    checked(api.session.load(background.id))
    local buf = vim.api.nvim_create_buf(false, true)
    if with_agent then
        checked(api.agent.register(background.id, {
            id = "bench-agent",
            name = "Bench agent",
            bufnr = buf,
            status = "working",
        }))
    end
    checked(api.session.load(current.id))
    assert(api.state.current().id == current.id and vim.api.nvim_buf_is_valid(buf))
    return background.id
end

function cases.ui_agents_observe()
    local ui = vim.api.nvim_list_uis()[1]
    assert(ui and ui.width == 80 and ui.height == 24 and ui.ext_linegrid, "RPC UI is not attached")
    local poll_ms = 250
    setup({
        auto_save = false,
        integrations = { git = { enabled = false } },
        tabline = { enabled = false },
        sidebar = { enabled = config.sidebar, mode = "agents", refresh_interval = poll_ms },
        notifications = { enabled = config.notifications, refresh_interval = poll_ms },
    })
    local api = require("sess.api")
    local background_id = seed_registered_agent(api, config.agent ~= "none")
    local sidebar_buf
    if config.sidebar then
        assert(require("sess.ui.sidebar").open())
        sidebar_buf = vim.api.nvim_get_current_buf()
    end
    local function sidebar_has(status)
        local lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
        return table.concat(lines, "\n"):find(status, 1, true)
    end
    local counters, restores = { sess_notifications = 0, status_updates = 0 }, {}
    count_calls(api.active, { snapshot_async = "snapshot_async_requests" }, counters, restores)
    count_calls(api.agent, { snapshot_active = "agent_snapshot_queries" }, counters, restores)
    count_calls(
        require("sess.ui.rows"),
        { build_active = "rows_build_active_calls" },
        counters,
        restores
    )
    count_calls(vim.api, {
        nvim_buf_set_lines = "buf_set_lines_calls",
        nvim_buf_set_extmark = "buf_set_extmark_calls",
        nvim_buf_clear_namespace = "buf_clear_namespace_calls",
    }, counters, restores)
    instrument(vim, "notify", function(original)
        return function(message, level, opts)
            if opts and opts.title == "sess.nvim" then
                counters.sess_notifications = counters.sess_notifications + 1
            end
            return original(message, level, opts)
        end
    end, restores)
    local function observe(ms)
        vim.wait(ms, function()
            return false
        end, 5)
    end
    -- Allow initial polling and rendering to establish the working baseline.
    observe(poll_ms * 2)
    if sidebar_buf and config.agent ~= "none" then
        assert(sidebar_has("working"), "sidebar did not render the working agent")
    end
    for key in pairs(counters) do
        counters[key] = 0
    end
    local timer, started = assert(uv.new_timer()), uv.hrtime()
    local last, max_gap, ticks = started, 0, 0
    timer:start(
        10,
        10,
        vim.schedule_wrap(function()
            local now = uv.hrtime()
            max_gap = math.max(max_gap, (now - last) / 1e6)
            last, ticks = now, ticks + 1
        end)
    )
    local updated, update_err
    if config.agent == "changing" then
        vim.defer_fn(function()
            updated, update_err =
                api.agent.update(background_id, "bench-agent", { status = "done" })
            if updated then
                counters.status_updates = counters.status_updates + 1
            end
        end, math.floor(config.idle_ms / 3))
    end
    observe(config.idle_ms)
    timer:stop()
    timer:close()
    local row = vim.deepcopy(counters)
    row.elapsed_ms = elapsed(started)
    row.max_tick_lateness_ms = math.max(0, math.max(max_gap, elapsed(last)) - 10)
    row.heartbeat_ticks = ticks
    for _, restore in ipairs(restores) do
        restore()
    end
    assert(ticks > 0, "observation did not see any heartbeat work")
    if config.agent == "changing" then
        assert(updated, update_err or "agent status update did not run")
        assert(
            row.sess_notifications == 1 and sidebar_has("done"),
            "changing agent was not observed by both consumers"
        )
    end
    add("observation", row)
end

function cases.overlapping_snapshots()
    quiet_setup()
    local api = require("sess.api")
    local background_id = seed_registered_agent(api, true)
    local function run_pair(overlap)
        local results, failure, duration = {}, nil, nil
        local started = uv.hrtime()
        local function submit(index, options)
            options.on_error = function(err)
                failure = tostring(err)
            end
            api.active.snapshot_async(function(snapshot)
                results[index] = snapshot
                duration = elapsed(started)
            end, options)
        end
        local function wait_for(index)
            assert(
                vim.wait(3000, function()
                    return failure or results[index]
                end, 1),
                "active snapshot timed out"
            )
            assert(not failure, failure)
        end
        submit(1, {})
        if not overlap then
            wait_for(1)
        end
        submit(2, { marks = false, cache = false, include_status_epoch = true })
        wait_for(1)
        wait_for(2)
        for _, result in ipairs(results) do
            local agent = assert(result.agents_by_id[background_id][1], "missing registered agent")
            assert(
                #result.sessions == 2 and agent.id == "bench-agent" and agent.status == "working"
            )
        end
        assert(results[1].marks_loaded and not results[2].marks_loaded)
        return duration
    end
    local function run_cases(suffix, sample)
        for _, mode in ipairs({ "sequential", "overlap" }) do
            for _ = 1, config.samples do
                add(mode .. suffix, sample(mode == "overlap"))
            end
        end
    end
    run_pair(false)
    run_cases("/timing", function(overlap)
        return { elapsed_ms = run_pair(overlap) }
    end)
    local counters, restores = {}, {}
    count_calls(api.active, { snapshot_async = "snapshot_async_requests" }, counters, restores)
    count_calls(api.agent, { snapshot_active = "agent_snapshot_queries" }, counters, restores)
    run_cases("/work", function(overlap)
        for key in pairs(counters) do
            counters[key] = 0
        end
        run_pair(overlap)
        return vim.deepcopy(counters)
    end)
    for _, restore in ipairs(restores) do
        restore()
    end
end

function cases.sidebar_unchanged()
    setup({
        auto_save = false,
        notifications = { enabled = false },
        sidebar = { mode = "agents", refresh_interval = 60000 },
        tabline = { enabled = false },
        integrations = { git = { enabled = false } },
    })
    local api = require("sess.api")
    local sidebar = require("sess.ui.sidebar")
    local sessions = {}
    for index = 1, 60 do
        local id = ("bench-%02d"):format(index)
        sessions[index] = { id = id, metadata = { name = id, cwd = project(id) } }
    end
    local snapshot = { sessions = sessions, current_id = sessions[1].id, agents_by_id = {} }
    -- Supply a stable snapshot synchronously to isolate sidebar work, excluding
    -- the probes and scheduling measured by the attached UI scenario.
    api.active.initial_snapshot = function()
        return snapshot
    end
    api.active.snapshot_async = function(deliver)
        deliver(snapshot)
    end
    checked(sidebar.open())
    local buf = vim.api.nvim_get_current_buf()
    local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    checked(sidebar.refresh())
    for _ = 1, config.samples do
        checked(measure("refresh", sidebar.refresh))
    end
    local counts, restores = {}, {}
    count_calls(vim.api, { nvim_buf_set_lines = "buf_set_lines_calls" }, counts, restores)
    count_calls(
        require("sess.ui.rows"),
        { build_active = "rows_build_active_calls" },
        counts,
        restores
    )
    for _ = 1, config.samples do
        for key in pairs(counts) do
            counts[key] = 0
        end
        checked(sidebar.refresh())
        add("work", vim.deepcopy(counts))
    end
    assert(vim.deep_equal(before, vim.api.nvim_buf_get_lines(buf, 0, -1, false)))
    for _, restore in ipairs(restores) do
        restore()
    end
    checked(sidebar.close())
end

function cases.external_catalog_edit()
    quiet_setup()
    local session = require("sess.api").session
    local id = "bench-0001"
    local path = config.store .. "/sessions/" .. id .. "/metadata.json"
    local replacement = path .. ".bench-new"
    local metadata = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
    local function check_list(...)
        local items = checked(...)
        assert(
            #items == config.size,
            ("expected %d catalog rows, got %d"):format(config.size, #items)
        )
        for _, item in ipairs(items) do
            if item.id == id then
                assert(item.metadata.name == metadata.name, "catalog missed the external edit")
                return
            end
        end
        error("catalog is missing " .. id)
    end
    local function external_edit()
        -- Distinct sizes avoid relying on timestamp resolution. Rename into the
        -- live store without going through Sess's cache invalidation API.
        metadata.name = metadata.name == "short" and "longer external name" or "short"
        assert(vim.fn.writefile({ vim.json.encode(metadata) }, replacement) == 0)
        assert(uv.fs_rename(replacement, path))
    end
    check_list(session.list())
    for _ = 1, config.samples do
        external_edit()
        check_list(measure("list", session.list))
    end
    local counters, restores = {}, {}
    count_calls(uv, fs_calls, counters, restores)
    count_calls(require("sess.storage"), { list = "storage_list_calls" }, counters, restores)
    for _ = 1, config.samples do
        external_edit()
        for key in pairs(counters) do
            counters[key] = 0
        end
        check_list(session.list())
        add("list_work", vim.deepcopy(counters))
    end
    for _, restore in ipairs(restores) do
        restore()
    end
end

function cases.git_discovery()
    if vim.fn.executable("git") ~= 1 then
        return "git is unavailable"
    end
    local cwd = project("worktree")
    local function git(args)
        local result = vim.system(vim.list_extend({ "git", "-C", cwd }, args)):wait(3000)
        assert(result.code == 0, result.stderr)
    end
    git({ "init", "-b", "main" })
    git({
        "-c",
        "user.name=Sess",
        "-c",
        "user.email=sess@example.invalid",
        "commit",
        "--allow-empty",
        "-m",
        "seed",
    })
    git({ "branch", "feature" })
    local discover = require("sess.worktree.git").discover
    local function query()
        local repo, err = discover(cwd)
        assert(repo and repo.current == cwd and #repo.worktrees == 1, err)
        assert(repo.branches[1].branch == "feature")
    end
    query()
    for _ = 1, config.samples do
        measure("discovery", query)
    end
    local counts, restores = {}, {}
    count_calls(vim, { system = "vim_system_calls" }, counts, restores)
    for _ = 1, config.samples do
        counts.vim_system_calls = 0
        query()
        add("work", vim.deepcopy(counts))
    end
    for _, restore in ipairs(restores) do
        restore()
    end
end

function cases.tmux_preview()
    if vim.fn.executable("tmux") ~= 1 or not uv.getuid then
        return "tmux and a Unix user ID are required"
    end
    quiet_setup()
    local tmux = require("sess.terminal.tmux")
    local socket = tmux.server_socket()
    assert(vim.startswith(socket, assert(uv.fs_realpath(vim.env.TMUX_TMPDIR)) .. "/"))
    local ok, err = xpcall(function()
        local record = assert(tmux.create(
            "bench",
            project("terminal"),
            "/bin/sh",
            [[
            printf 'SESS BENCH READY\\n'; read -r line
        ]]
        ))
        assert(
            vim.wait(3000, function()
                local output = tmux.capture(record)
                return output and output:find("SESS BENCH READY", 1, true)
            end, 10),
            "terminal did not produce the fixture output"
        )
        local function query(timing)
            if not tmux.capture_preview_async then
                assert(assert(tmux.capture(record)):find("SESS BENCH READY", 1, true))
                return
            end
            local done, output, failure
            local dispatch = uv.hrtime()
            tmux.capture_preview_async(record, function(value, capture_err)
                done, output, failure = true, value, capture_err
            end)
            if timing then
                add("async_dispatch", { elapsed_ms = elapsed(dispatch) })
            end
            assert(
                vim.wait(4000, function()
                    return done
                end, 1),
                "asynchronous capture timed out"
            )
            assert(output and output:find("SESS BENCH READY", 1, true), failure)
        end
        for _ = 1, config.samples do
            measure("completion", function()
                query(true)
            end)
        end
        local counts, restores = {}, {}
        count_calls(vim, { system = "vim_system_calls" }, counts, restores)
        local counted, count_err = pcall(function()
            for _ = 1, config.samples do
                counts.vim_system_calls = 0
                query(false)
                add("work", vim.deepcopy(counts))
            end
        end)
        for _, restore in ipairs(restores) do
            restore()
        end
        assert(counted, count_err)
    end, debug.traceback)
    local killed = vim.system({ "tmux", "-S", socket, "kill-server" }):wait(3000)
    assert(ok, err)
    assert(killed.code == 0, killed.stderr)
end

function cases.allocations()
    quiet_setup()
    local action
    if config.size then
        local storage = require("sess.storage")
        action = function()
            local records, err = storage.list_metadata()
            assert(records and not err, err)
            return records
        end
        assert(vim.tbl_count(action()) == config.size)
    else
        local api = require("sess.api")
        local background_id = seed_registered_agent(api, true)
        action = function()
            local snapshot
            api.active.snapshot_async(function(result)
                snapshot = result
            end)
            assert(vim.wait(3000, function()
                return snapshot ~= nil
            end, 1))
            return snapshot
        end
        assert(action().agents_by_id[background_id][1].id == "bench-agent")
    end
    for _ = 1, config.samples do
        collectgarbage("collect")
        collectgarbage("stop")
        local before = collectgarbage("count")
        action()
        local allocated = collectgarbage("count") - before
        collectgarbage("restart")
        local started = uv.hrtime()
        collectgarbage("collect")
        add("heap", { allocated_kib = allocated, forced_collection_ms = elapsed(started) })
    end
    for _ = 1, config.samples do
        measure("request", action)
    end
    -- Inclusive copy time is main-thread Lua time, not async wall time.
    local restores = {}
    local count, duration = 0, 0
    instrument(vim, "deepcopy", function(original)
        return function(...)
            local started = uv.hrtime()
            local result = original(...)
            duration = duration + elapsed(started)
            count = count + 1
            return result
        end
    end, restores)
    for _ = 1, config.samples do
        count, duration = 0, 0
        action()
        add("copies", { deepcopy_calls = count, deepcopy_ms = duration })
    end
    for _, restore in ipairs(restores) do
        restore()
    end
end

local function sibling(name)
    return dofile(vim.fn.fnamemodify(vim.env.SESS_BENCH_SCRIPT, ":h") .. "/" .. name .. ".lua")
end

local bench = {
    add = add,
    checked = checked,
    setup = setup,
    source_plugin = source_plugin,
    project = project,
    instrument = instrument,
    count_calls = count_calls,
}

local function runtime(case)
    return sibling("runtime")[case](config, bench)
end

function cases.runtime_save()
    return sibling("runtime_save")(config, bench)
end

function cases.runtime_soak()
    return sibling("runtime_soak")(config, bench)
end

function cases.runtime_picker()
    return sibling("runtime_picker")(config, bench)
end

function cases.runtime_seed()
    runtime("seed")
end

function cases.runtime_ui()
    stages = runtime("parent")
end

function cases.runtime_child()
    runtime("child")
end

local function run()
    for _, path in ipairs(config.deps) do
        vim.opt.runtimepath:prepend(path)
    end
    vim.opt.runtimepath:prepend(config.repo)
    if vim.loader and vim.loader.enable then
        vim.loader.enable(config.loader)
    elseif config.loader then
        return { unavailable = "this Neovim does not expose vim.loader.enable" }
    end
    local unavailable = assert(cases[config.case], "unknown benchmark scenario")()
    if config.case == "runtime_child" then
        return
    end
    return unavailable and { unavailable = unavailable } or { stages = stages }
end

local ok, result = xpcall(run, debug.traceback)
if not ok then
    io.stderr:write(result .. "\n" .. vim.fn.execute("messages") .. "\n")
    vim.cmd("cquit 1")
elseif result then
    local output = assert(io.open(config.result, "w"))
    assert(output:write(vim.json.encode(result)))
    assert(output:close())
    vim.cmd("qa!")
end
