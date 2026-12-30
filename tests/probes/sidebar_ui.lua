-- Run with: /path/to/nvim --headless -u NONE -i NONE -n -l tests/probes/sidebar_ui.lua
-- Environment: SIDEBAR_PROBE_REPO (production tree), SIDEBAR_PROBE_NVIM (child
-- executable), SIDEBAR_PROBE_SAMPLES (per cohort, default 10), and optionally
-- SIDEBAR_PROBE_REQUIRE_PERSISTENT=1 to enforce identity and clean frames.
-- SIDEBAR_PROBE_TERMINAL=1 runs only the terminal placement/resize frame probe.
-- SIDEBAR_PROBE_TERMINAL_POSITION=right runs that probe with a right sidebar.
-- SIDEBAR_PROBE_TERMINAL_RESIZE=0 isolates fixed-grid behavior from the resize case.
-- SIDEBAR_PROBE_FIXTURES selects comma-separated small,buffers100,buffers1000,
-- tabs5,tabs20,nested,terminals, or all (default small). SIDEBAR_PROBE_LOADS
-- selects warm,restart and SIDEBAR_PROBE_SIDEBARS selects closed,open (both by
-- default). These two filters skip the extra small correctness cohorts.
-- SIDEBAR_PROBE_COUNTS=1 instruments Lua work; omit it for paired timings.
-- JSONL goes to stdout: redirect it to keep individual window/event/frame traces.
local uv = vim.uv
local width, height = 100, 26
local timeout = 8000
local samples = tonumber(vim.env.SIDEBAR_PROBE_SAMPLES or "10")
assert(samples and samples >= 1 and samples % 1 == 0, "expected positive integer sample count")
local probe_dir = vim.fs.dirname(vim.fs.abspath(debug.getinfo(1, "S").source:sub(2)))
local measure = dofile(probe_dir .. "/sidebar_ui_measure.lua")
local repo = vim.fs.abspath(vim.env.SIDEBAR_PROBE_REPO or (probe_dir .. "/../.."))
local executable = vim.env.SIDEBAR_PROBE_NVIM or vim.v.progpath
local encode = vim.mpack.encode
local function emit(value)
    io.stdout:write(vim.json.encode(value) .. "\n")
    io.stdout:flush()
end

local function new_grid()
    local grid = { rows = {}, cursor = { 0, 0 }, w = 0, h = 0 }
    function grid:apply(name, a)
        if a[1] ~= 1 then
            return
        end
        if name == "grid_resize" then
            local old = self.rows
            self.w, self.h, self.rows = a[2], a[3], {}
            for row = 1, self.h do
                self.rows[row] = {}
                for col = 1, self.w do
                    self.rows[row][col] = old[row] and old[row][col] or " "
                end
            end
        elseif name == "grid_clear" then
            for row = 1, self.h do
                for col = 1, self.w do
                    self.rows[row][col] = " "
                end
            end
        elseif name == "grid_cursor_goto" then
            self.cursor = { a[2], a[3] }
        elseif name == "grid_line" then
            local row, col = self.rows[a[2] + 1], a[3] + 1
            for _, cell in ipairs(a[4]) do
                for _ = 1, cell[3] or 1 do
                    row[col] = cell[1]
                    col = col + 1
                end
            end
        elseif name == "grid_scroll" then
            local old = vim.deepcopy(self.rows)
            for row = a[2] + 1, a[3] do
                for col = a[4] + 1, a[5] do
                    local from_row, from_col = row + a[6], col + a[7]
                    local within = from_row > a[2]
                        and from_row <= a[3]
                        and from_col > a[4]
                        and from_col <= a[5]
                    self.rows[row][col] = within and old[from_row][from_col] or " "
                end
            end
        end
    end
    function grid:frame()
        local frame = {
            cursor = self.cursor,
            width = self.w,
            height = self.h,
            sidebar = {},
            editor = {},
            first_separator = {},
        }
        for row, cells in ipairs(self.rows) do
            frame.first_separator[row] = -1
            for col, cell in ipairs(cells) do
                if cell == "║" and frame.first_separator[row] == -1 then
                    frame.first_separator[row] = col - 1
                elseif cell == "S" or cell == "E" then
                    local marker = table.concat(cells, "", col, math.min(col + 8, self.w))
                    local side = marker:match("^SIDEBAR_([AB])")
                    local editor = marker:match("^EDITOR_([AB])")
                    if side then
                        frame.sidebar[#frame.sidebar + 1] = { side, row - 1, col - 1 }
                    elseif editor then
                        frame.editor[#frame.editor + 1] = { editor, row - 1, col - 1 }
                    end
                end
            end
        end
        return frame
    end
    return grid
end

-- Exercise protocol primitives even if Neovim doesn't scroll/resize this fixture.
local function check_grid()
    local g = new_grid()
    g:apply("grid_resize", { 1, 4, 3 })
    g:apply("grid_line", { 1, 1, 0, { { "x", 0, 4 } } })
    g:apply("grid_scroll", { 1, 0, 3, 1, 4, 1, 0 })
    assert(table.concat(g.rows[1]) == " xxx" and table.concat(g.rows[2]) == "x   ")
    g:apply("grid_resize", { 1, 6, 2 })
    assert(table.concat(g.rows[1]) == " xxx  ")
    g:apply("grid_clear", { 1 })
    assert(table.concat(g.rows[1]) == "      ")
end
check_grid()

local live, roots = {}, {}
local function launch(root, kind, open, seed_kind, fixture_name)
    local grid = new_grid()
    local child = { frames = {}, replies = {}, stderr = {}, sequence = 0 }
    local unpacker = vim.mpack.Unpacker()
    local input, output, err = uv.new_pipe(false), uv.new_pipe(false), uv.new_pipe(false)
    local env = vim.fn.environ()
    for key, value in pairs({
        SIDEBAR_PROBE_REPO = repo,
        SIDEBAR_PROBE_DIR = probe_dir,
        SIDEBAR_PROBE_FIXTURE = fixture_name or "small",
        SIDEBAR_PROBE_ROOT = root,
        SIDEBAR_PROBE_KIND = kind,
        SIDEBAR_PROBE_SEED_KIND = seed_kind or "",
        SIDEBAR_PROBE_OPEN = open and "1" or "0",
        XDG_CONFIG_HOME = root .. "/config",
        XDG_DATA_HOME = root .. "/data",
        XDG_STATE_HOME = root .. "/state",
        XDG_CACHE_HOME = root .. "/cache",
    }) do
        env[key] = value
    end
    child.process = assert(uv.spawn(executable, {
        cwd = root,
        args = { "--embed", "-u", probe_dir .. "/sidebar_ui_child.lua", "-i", "NONE", "-n" },
        stdio = { input, output, err },
        env = vim.tbl_map(function(k)
            return k .. "=" .. env[k]
        end, vim.tbl_keys(env)),
    }, function(code)
        child.exit = code
    end))
    live[child] = true
    output:read_start(function(read_error, data)
        assert(not read_error, read_error)
        if not data then
            return
        end
        local pos = 1
        while pos <= #data do
            local msg
            msg, pos = unpacker(data, pos)
            if msg and msg[1] == 1 then
                child.replies[msg[2]] = msg
            elseif msg and msg[1] == 2 and msg[2] == "sidebar_probe_action_returned" then
                child.action_returned = uv.hrtime()
            elseif msg and msg[1] == 2 and msg[2] == "redraw" then
                for _, update in ipairs(msg[3]) do
                    local name = update[1]
                    for i = 2, #update do
                        if name == "flush" then
                            local now = uv.hrtime()
                            local frame = grid:frame()
                            child.current_frame = frame
                            frame.time = now
                            if child.started then
                                child.frames[#child.frames + 1] = frame
                            end
                        else
                            grid:apply(name, update[i])
                        end
                    end
                end
            end
        end
    end)
    err:read_start(function(read_error, data)
        assert(not read_error, read_error)
        if data then
            child.stderr[#child.stderr + 1] = data
        end
    end)
    function child:request(method, args)
        self.sequence = self.sequence + 1
        local seq = self.sequence
        input:write(encode({ 0, seq, method, args }))
        return seq
    end
    function child:wait_for(predicate, label)
        assert(
            vim.wait(timeout, function()
                return self.exit ~= nil or predicate()
            end, 2) and predicate(),
            label .. ": child exited or timed out: " .. table.concat(self.stderr)
        )
    end
    function child:rpc(method, args)
        local seq = self:request(method, args)
        self:wait_for(function()
            return self.replies[seq] ~= nil
        end, method)
        local reply = self.replies[seq]
        assert(reply[3] == vim.NIL, vim.inspect(reply[3]))
        self.replies[seq] = nil
        return reply[4]
    end
    function child:lua(code, ...)
        return self:rpc("nvim_exec_lua", { code, { ... } })
    end
    function child:close()
        if self.exit == nil then
            self:request("nvim_command", { "qa!" })
            if
                not vim.wait(2000, function()
                    return self.exit ~= nil
                end, 5)
            then
                self.process:kill("sigkill")
                vim.wait(2000, function()
                    return self.exit ~= nil
                end, 5)
            end
        end
        for _, handle in ipairs({ input, output, err, self.process }) do
            handle:close()
        end
        live[self] = nil
    end
    child:rpc("nvim_ui_attach", { width, height, { rgb = true, ext_linegrid = true } })
    child:wait_for(function()
        return child.current_frame ~= nil
    end, "first UI flush")
    return child
end

local function locate(markers, label)
    for _, m in ipairs(markers) do
        if m[1] == label then
            return m
        end
    end
end

local function is_negative(kind)
    return kind == "negative" or kind == "negative_displacement"
end

local function has_sidebar_boundary(frame, pane)
    local col = pane.pos[2] == 0 and pane.width or frame.width - pane.width - 1
    for row = pane.pos[1] + 1, pane.pos[1] + pane.height do
        if frame.first_separator[row] ~= col then
            return false
        end
    end
    return true
end

local function current_pane(state)
    for _, pane in ipairs(state.panes) do
        if pane.tab == state.tab then
            return pane
        end
    end
end

local function score(sample)
    local pre, post = sample.pre, sample.post
    local sidebar = current_pane(pre)
    local pane = current_pane(post.state)
    local failed = sample.kind == "rollback" or sample.kind == "save_failure"
    local expected = (failed or is_negative(sample.kind)) and "A" or "B"
    local editor_col = assert(locate(sample.before.editor, "A"))[3]
    local final = sample.frames[#sample.frames]
    local bad, missing, expanded, bad_boundary = 0, 0, 0, 0
    local usable_ms, stall_ms = nil, 0
    local prev_ms, visible_ms = 0, nil
    -- A failed outgoing save never changes the already usable editor, so
    -- Neovim need not emit a new frame before accepting the next keystroke.
    local had_usable_frame = sample.kind == "save_failure"
    local sidebar_cols = {}
    assert(
        not sidebar or has_sidebar_boundary(sample.before, sidebar),
        "missing initial sidebar boundary"
    )
    for _, marker in ipairs(sample.before.sidebar) do
        sidebar_cols[marker[3]] = true
    end
    for _, frame in ipairs(sample.frames) do
        local editor = locate(frame.editor, expected)
        assert(
            frame.width == width and frame.height == height,
            "UI dimensions changed during sample"
        )
        if sidebar then
            local correct = false
            for _, marker in ipairs(frame.sidebar) do
                correct = correct or sidebar_cols[marker[3]] == true
            end
            local through_sidebar, shifted_editor = false, false
            for _, marker in ipairs(frame.editor) do
                through_sidebar = through_sidebar or marker[3] < editor_col
                shifted_editor = shifted_editor or marker[3] ~= editor_col
            end
            if not has_sidebar_boundary(frame, sidebar) then
                frame.bad_boundary = true
                bad_boundary = bad_boundary + 1
            end
            if not correct or shifted_editor or frame.bad_boundary then
                frame.bad_sidebar = true
                bad = bad + 1
            end
            if #frame.sidebar == 0 then
                missing = missing + 1
            end
            if through_sidebar then
                expanded = expanded + 1
            end
        else
            assert(#frame.sidebar == 0, "closed sidebar became visible during sample")
        end
        -- A frame can display the target while the mapping still blocks input.
        -- Consider the visible frame and the foreground-return signal together.
        local ready = editor
            and editor[3] == editor_col
            and frame.cursor[2] >= editor_col
            and not frame.bad_sidebar
        if ready then
            visible_ms = visible_ms or frame.ms
        end
        if not usable_ms then
            if had_usable_frame and sample.action_returned_ms <= frame.ms then
                usable_ms = sample.action_returned_ms
            elseif ready and sample.action_returned_ms <= frame.ms then
                usable_ms = frame.ms
            end
            stall_ms = math.max(stall_ms, (usable_ms or frame.ms) - prev_ms)
            prev_ms = frame.ms
            had_usable_frame = ready
        end
    end
    assert(
        usable_ms and usable_ms < sample.following_ms and locate(final.editor, expected),
        "target editor never became usable: " .. vim.inspect(sample)
    )
    assert(final.cursor[2] == editor_col + 1, "following key not observed in the attached UI")
    assert(
        post.state.line:find("EDITOR_" .. expected, 1, true) and post.state.cursor[2] == 1,
        "wrong final editor"
    )
    local per_tab = post.state.per_tab_sidebar
    local expected_views = sidebar and (per_tab and #post.state.tabs or 1) or 0
    assert(#post.state.panes == expected_views and not final.bad_sidebar, "wrong final sidebar")
    assert(post.state.id == "probe-" .. expected:lower(), "wrong committed session")
    if sidebar then
        assert(pane, "expected a sidebar in the visible tab")
        local seen = {}
        for _, view in ipairs(post.state.panes) do
            assert(
                view.buf == pane.buf and not seen[view.tab],
                "sidebar views must share one buffer"
            )
            seen[view.tab] = true
        end
        assert(
            pane.width == sidebar.width and vim.deep_equal(pane.pos, sidebar.pos),
            "sidebar geometry changed"
        )
        assert(
            pane.win ~= post.state.win and pane.tab == post.state.tab,
            "wrong final editing focus/tab"
        )
    end
    assert(post.result and post.result.ok == not failed, vim.inspect(post))
    if sample.kind == "save_failure" then
        assert(post.result.error:find("forced snapshot write failure", 1, true))
    end
    if sample.kind == "rollback" then
        assert(
            post.result.error:find("sidebar probe forced rollback", 1, true),
            vim.inspect(post.result)
        )
    end
    local closed, synchronous_ms, metadata_ms, source_count, restore_count = 0, nil, 0, 0, 0
    local metadata_begin, first_async, last_async, initial_begin, render_begin
    local post_initial_ms, async_render_ms = 0, 0
    local attachments, materializations = 0, 0
    for _, event in ipairs(post.trace) do
        if
            event.name == "WinClosed"
            and event.detail.known_sidebar
            and (not per_tab or (sidebar and tonumber(event.detail.match) == sidebar.win))
        then
            -- Replacing session tabs may retire their views, but not the
            -- sidebar in the visible host that the transition preserves.
            closed = closed + 1
        elseif event.name == "sidebar-BufWinEnter" then
            attachments = attachments + 1
        elseif event.name == "materialize:begin" then
            materializations = materializations + 1
        elseif event.name == "input-return" then
            synchronous_ms = event.ms
        elseif event.name == "usage-metadata:begin" then
            metadata_begin = event.ms
        elseif event.name == "usage-metadata:end" then
            metadata_ms = metadata_ms + event.ms - metadata_begin
        elseif event.name == "sidebar-initial-snapshot:begin" then
            initial_begin = synchronous_ms and event.ms or nil
        elseif event.name == "sidebar-initial-snapshot:end" and initial_begin then
            post_initial_ms = post_initial_ms + event.ms - initial_begin
        elseif event.name == "sidebar-async-render:begin" then
            render_begin = event.ms
        elseif event.name == "sidebar-async-render:end" and render_begin then
            async_render_ms = async_render_ms + event.ms - render_begin
        elseif event.name == "sidebar-async-snapshot:begin" then
            first_async = first_async or event.ms
        elseif event.name == "sidebar-async-snapshot:end" then
            last_async = event.ms
        elseif event.name == "source:begin" then
            source_count = source_count + 1
        elseif event.name == "restore:begin" then
            restore_count = restore_count + 1
        end
    end
    if post.native_snapshot_path then
        if sample.kind == "warm" or sample.kind == "rapid" then
            assert(
                restore_count > 0 and source_count == 0,
                "warm run didn't restore from live state"
            )
        elseif not is_negative(sample.kind) and sample.kind ~= "save_failure" then
            assert(source_count > 0, "restart-backed run didn't source from disk")
        end
    elseif post.structured then
        if sample.kind == "restart" or sample.kind == "rollback" or sample.kind == "picker" then
            assert(materializations == 1, "restart-backed run didn't materialize the snapshot")
        else
            assert(materializations == 0, "unexpected disk snapshot materialization")
        end
    end
    return {
        sidebar_closes = closed,
        sidebar_attachments = attachments,
        sidebar_win_reused = sidebar and pane.win == sidebar.win or false,
        sidebar_buf_reused = sidebar and pane.buf == sidebar.buf or false,
        frames = #sample.frames,
        bad_sidebar_frames = bad,
        missing_sidebar_frames = missing,
        bad_boundary_frames = bad_boundary,
        editor_expanded_frames = expanded,
        usable_ms = usable_ms,
        first_visible_ms = visible_ms,
        longest_stall_ms = stall_ms,
        synchronous_ms = assert(synchronous_ms),
        foreground_metadata_ms = metadata_ms,
        post_foreground_initial_snapshot_ms = post_initial_ms,
        async_render_ms = async_render_ms,
        async_refresh_span_ms = first_async and last_async and last_async - first_async or nil,
    }
end

local function check_footprint(state, fixture, terminals)
    local footprint = state.footprint
    assert(
        footprint.tabs == fixture.tabs
            and footprint.editing_windows == fixture.windows
            and footprint.listed_fixture_files == fixture.files
            and footprint.visible_terminals == terminals,
        "scaling fixture shape differs from configuration: " .. vim.inspect(footprint)
    )
end

local function run_case(kind, open, fixture_name)
    local fixture = assert(measure.fixtures[fixture_name])
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    roots[#roots + 1] = root
    local seed = launch(root, "seed", false, kind, fixture_name)
    seed:lua("return sidebar_probe_prepare()")
    seed:close()
    assert(seed.exit == 0, table.concat(seed.stderr))
    local child = launch(root, kind, open, nil, fixture_name)
    child:lua("return sidebar_probe_prepare()")
    local marker_ready = function()
        local frame = child.current_frame
        return frame and locate(frame.editor, "A") and (not open or #frame.sidebar > 0)
    end
    child:wait_for(marker_ready, "fixture markers")
    if kind == "picker" then
        child:lua("sidebar_probe_open_picker()")
    end
    child:lua("sidebar_probe_action(...)", kind)
    vim.wait(120, function()
        return false
    end, 4)
    local pre = child:lua("return sidebar_probe_read(true).state")
    local expected_panes = 0
    if open then
        expected_panes = pre.per_tab_sidebar and #pre.tabs or 1
    end
    assert(#pre.panes == expected_panes)
    if fixture_name ~= "small" then
        check_footprint(pre, fixture, fixture.terminals or 0)
    end
    local before = child.current_frame
    local input_clock = uv.hrtime()
    child.started = input_clock
    assert(child:rpc("nvim_input", { "<F6>" }) > 0)
    vim.wait(160, function()
        return false
    end, 4)
    local settled = child:lua("return sidebar_probe_read()")
    assert(
        settled.result,
        "input mapping did not finish: " .. vim.inspect(settled) .. table.concat(child.stderr)
    )
    local deadline = uv.hrtime() + timeout * 1e6
    -- If the action outlasted the host wait, this RPC may run before the
    -- deferred refresh has even started. Observe the first scheduled turn
    -- before treating zero in-flight refreshes as settled.
    while not settled.first_scheduled_turn or settled.pending_refresh > 0 do
        assert(uv.hrtime() < deadline, "sidebar async refresh did not settle")
        vim.wait(10, function()
            return false
        end, 2)
        settled = child:lua("return sidebar_probe_read()")
    end
    if vim.env.SIDEBAR_PROBE_COUNTS == "1" then
        child:lua("sidebar_probe_stop_counting()")
    end
    local following_ms = (uv.hrtime() - child.started) / 1e6
    assert(child:rpc("nvim_input", { "l" }) > 0)
    child:wait_for(function()
        local frame = child.current_frame
        return (frame.time - child.started) / 1e6 >= following_ms
            and frame.cursor[2] == assert(locate(before.editor, "A"))[3] + 1
    end, "following editor key")
    local post = child:lua("return sidebar_probe_read(true)")
    if fixture_name ~= "small" then
        check_footprint(post.state, fixture, kind == "warm" and fixture.terminals or 0)
    end
    local frames = child.frames
    child.started = nil
    -- Host time for UI latency; child durations are reported separately.
    for _, frame in ipairs(frames) do
        frame.ms = (frame.time - input_clock) / 1e6
        frame.time = nil
    end
    before.ms = (before.time - input_clock) / 1e6
    before.time = nil
    local sample = {
        fixture = fixture_name,
        kind = kind,
        open = open,
        pre = pre,
        post = post,
        before = before,
        frames = frames,
        action_returned_ms = (assert(child.action_returned) - input_clock) / 1e6,
        following_ms = following_ms,
    }
    sample.metrics = score(sample)
    emit(sample)
    if vim.env.SIDEBAR_PROBE_REQUIRE_PERSISTENT == "1" and open and not is_negative(kind) then
        local metrics = sample.metrics
        -- New destination tabs can attach their own views. Check the original
        -- host's identity independently of those per-tab attachment events.
        assert(
            metrics.sidebar_closes == 0
                and (fixture.tabs > 1 or metrics.sidebar_attachments == 0)
                and metrics.sidebar_win_reused
                and metrics.sidebar_buf_reused
                and metrics.bad_sidebar_frames == 0,
            "persistent sidebar acceptance failed; see emitted trace"
        )
    end
    child:close()
    assert(child.exit == 0, table.concat(child.stderr))
    vim.fn.delete(root, "rf")
    return sample.metrics, post.work_counts
end

local function run_terminal()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    roots[#roots + 1] = root
    local seed = launch(root, "seed", false)
    seed:lua("return sidebar_probe_prepare()")
    seed:close()
    assert(seed.exit == 0, table.concat(seed.stderr))

    local child = launch(root, "terminal", true)
    local pre = child:lua("return sidebar_probe_prepare()")
    local function panes_by_tab(state)
        local by_tab = {}
        for _, pane in ipairs(state.panes) do
            assert(not by_tab[pane.tab], "duplicate sidebar in tab")
            by_tab[pane.tab] = pane
        end
        return by_tab
    end
    local panes = panes_by_tab(pre)
    local pane = assert(panes[pre.tab])
    child:wait_for(function()
        return locate(child.current_frame.sidebar, "A")
            and has_sidebar_boundary(child.current_frame, pane)
    end, "terminal probe origin sidebar")
    child:lua("sidebar_probe_terminal_fixture()")
    local redraws, closed = 0, nil
    for _, step in ipairs({
        { "create", 1 },
        { "create", 2 },
        { "switch", 1 },
        { "switch", 2 },
        { "resize", 76, height },
        { "switch", 1 },
        { "switch", 2 },
        { "file" },
        { "reuse", 2 },
        { "rollback" },
        { "rollback_with_content" },
    }) do
        local op = step[1]
        if op == "resize" and vim.env.SIDEBAR_PROBE_TERMINAL_RESIZE == "0" then
            goto continue
        end
        local before = child.current_frame
        child.frames, child.started = {}, uv.hrtime()
        if op == "resize" then
            child:rpc("nvim_ui_try_resize", { step[2], step[3] })
            child:wait_for(function()
                return child.current_frame.width == step[2]
                    and child.current_frame.height == step[3]
            end, "resized UI flush")
        end
        local state = child:lua(
            "return sidebar_probe_terminal(...)",
            op == "resize" and "inspect" or op,
            step[2]
        )
        child.started = nil
        emit({ step = step, before = before, state = state, frames = child.frames })
        for _, frame in ipairs(child.frames) do
            assert(
                locate(frame.sidebar, "A") and has_sidebar_boundary(frame, pane),
                "missing or displaced sidebar at a completed " .. op .. " frame"
            )
        end
        local updated = panes_by_tab(state)
        local current = assert(updated[state.tab], "destination has no sidebar")
        assert(current.buf == pane.buf and state.win ~= current.win)
        local screen_width = child.current_frame.width
        local col = pane.pos[2] == 0 and 0 or screen_width - pane.width
        assert(current.width == pane.width and vim.deep_equal(current.pos, { pane.pos[1], col }))
        assert(state.win_width == screen_width - current.width - 1, "wrong editing window width")
        if op == "reuse" then
            closed = assert(state.closes[1], "the retired sidebar view was not closed")
        end
        assert(#state.closes == (closed and 1 or 0), "unexpected sidebar window close")
        for tab, prior in pairs(panes) do
            local following = updated[tab]
            if op == "reuse" and prior.win == closed then
                assert(not following, "the retired tab still owns a sidebar")
            else
                assert(following and following.win == prior.win and following.buf == prior.buf)
            end
        end
        if op == "create" or op == "switch" or op == "reuse" then
            assert(#state.redraws > redraws, "did not exercise a terminal redraw callback")
            assert(#child.frames > 0, "terminal redraw did not produce an attached UI frame")
        end
        pane, panes, redraws = current, updated, #state.redraws
        ::continue::
    end
    child:close()
    assert(child.exit == 0, table.concat(child.stderr))
end

local function percentile(values, p)
    table.sort(values)
    return values[math.ceil(#values * p)]
end

local function median(values)
    table.sort(values)
    local midpoint = (#values + 1) / 2
    return (values[math.floor(midpoint)] + values[math.ceil(midpoint)]) / 2
end

local function cohort(kind, open, count, fixture_name)
    fixture_name = fixture_name or "small"
    local total = { kind = kind, open = open, count = count, fixture = fixture_name }
    if open then
        total.sidebar_win_identity_changes, total.sidebar_buf_identity_changes = 0, 0
    end
    local latency, sync, metadata, frames, async = {}, {}, {}, {}, {}
    local max_stall = 0
    for _ = 1, count do
        local m, counts = run_case(kind, open, fixture_name)
        if open then
            total.sidebar_win_identity_changes = total.sidebar_win_identity_changes
                + (m.sidebar_win_reused and 0 or 1)
            total.sidebar_buf_identity_changes = total.sidebar_buf_identity_changes
                + (m.sidebar_buf_reused and 0 or 1)
        end
        if counts then
            total.work_count_totals = total.work_count_totals or {}
            for phase, observed in pairs(counts) do
                local phase_totals = total.work_count_totals[phase] or {}
                total.work_count_totals[phase] = phase_totals
                for work, value in pairs(observed) do
                    phase_totals[work] = (phase_totals[work] or 0) + value
                end
            end
        end
        for _, key in ipairs({
            "sidebar_closes",
            "sidebar_attachments",
            "frames",
            "bad_sidebar_frames",
            "missing_sidebar_frames",
            "bad_boundary_frames",
            "editor_expanded_frames",
        }) do
            total[key] = (total[key] or 0) + m[key]
        end
        latency[#latency + 1], sync[#sync + 1], metadata[#metadata + 1], frames[#frames + 1] =
            m.usable_ms, m.synchronous_ms, m.foreground_metadata_ms, m.frames
        if m.async_refresh_span_ms then
            async[#async + 1] = m.async_refresh_span_ms
        end
        max_stall = math.max(max_stall, m.longest_stall_ms)
    end
    total.usable_median_ms = median(latency)
    total.usable_p95_ms = percentile(latency, 0.95)
    total.synchronous_median_ms = median(sync)
    total.synchronous_p95_ms = percentile(sync, 0.95)
    total.foreground_metadata_median_ms = median(metadata)
    total.async_refresh_samples = #async
    total.async_refresh_median_ms = #async > 0 and median(async) or nil
    total.async_refresh_p95_ms = percentile(async, 0.95)
    total.frames_median = median(frames)
    total.longest_stall_ms = max_stall
    emit({ summary = total })
    return total
end

local function select_values(value, all, default, env)
    if not value then
        return default or all
    end
    if value == "all" then
        return all
    end
    local selected, seen = {}, {}
    for _, item in ipairs(vim.split(value, ",", { plain = true })) do
        assert(vim.tbl_contains(all, item) and not seen[item], "invalid " .. env .. ": " .. item)
        seen[item] = true
        selected[#selected + 1] = item
    end
    return selected
end

local ok, failure = xpcall(function()
    emit({
        repo = repo,
        executable = executable,
        version = vim.fn.systemlist({ executable, "--version" })[1],
        width = width,
        height = height,
        instrumented_counts = vim.env.SIDEBAR_PROBE_COUNTS == "1",
    })
    if vim.env.SIDEBAR_PROBE_TERMINAL == "1" then
        run_terminal()
        return
    end
    local fixtures = select_values(
        vim.env.SIDEBAR_PROBE_FIXTURES,
        { "small", "buffers100", "buffers1000", "tabs5", "tabs20", "nested", "terminals" },
        { "small" },
        "SIDEBAR_PROBE_FIXTURES"
    )
    local loads = select_values(
        vim.env.SIDEBAR_PROBE_LOADS,
        { "warm", "restart" },
        nil,
        "SIDEBAR_PROBE_LOADS"
    )
    local sidebars = select_values(
        vim.env.SIDEBAR_PROBE_SIDEBARS,
        { "closed", "open" },
        nil,
        "SIDEBAR_PROBE_SIDEBARS"
    )
    local correctness = vim.tbl_contains(fixtures, "small")
        and not vim.env.SIDEBAR_PROBE_LOADS
        and not vim.env.SIDEBAR_PROBE_SIDEBARS
    if correctness then
        local negative = cohort("negative", true, 1)
        assert(negative.missing_sidebar_frames > 0, "detector missed a deliberately dropped frame")
        local displaced = cohort("negative_displacement", true, 1)
        assert(
            displaced.bad_boundary_frames > 0 and displaced.missing_sidebar_frames == 0,
            "detector missed a deliberately displaced boundary with the sidebar still visible"
        )
    end
    for _, fixture_name in ipairs(fixtures) do
        for _, kind in ipairs(loads) do
            for _, sidebar in ipairs(sidebars) do
                cohort(kind, sidebar == "open", samples, fixture_name)
            end
        end
    end
    if correctness then
        cohort("rollback", true, 1)
    end
    if correctness and vim.env.SIDEBAR_PROBE_REQUIRE_PERSISTENT == "1" then
        cohort("save_failure", true, 1)
        cohort("rapid", true, 3)
        cohort("sidebar_action", true, 3)
        if vim.env.SIDEBAR_PROBE_TELESCOPE and vim.env.SIDEBAR_PROBE_PLENARY then
            cohort("picker", true, 3)
        end
    end
end, debug.traceback)
for child in pairs(live) do
    child:close()
end
for _, root in ipairs(roots) do
    vim.fn.delete(root, "rf")
end
if not ok then
    io.stderr:write(failure .. "\n")
    vim.cmd("cquit 1")
end
