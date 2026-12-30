-- Shared fixture definitions and child-only instrumentation for sidebar_ui.lua.
local M = {}
M.fixtures = {
    small = { files = 1, tabs = 1, windows = 1 },
    buffers100 = { files = 100, tabs = 1, windows = 1 },
    buffers1000 = { files = 1000, tabs = 1, windows = 1 },
    tabs5 = { files = 1, tabs = 5, windows = 5 },
    tabs20 = { files = 1, tabs = 20, windows = 20 },
    nested = { files = 1, tabs = 1, windows = 8 },
    terminals = { files = 1, tabs = 1, windows = 8, terminals = 7 },
}

-- Keep just the selected window on the editor marker. Layout-only variants
-- share a single, unlisted empty buffer rather than adding file workloads.
function M.seed(fixture, dir)
    local api = vim.api
    for i = 2, fixture.files do
        local path = ("%s/buffer-%04d.txt"):format(dir, i)
        assert(vim.fn.writefile({ "fixture file" }, path) == 0)
        vim.bo[vim.fn.bufadd(path)].buflisted = true
    end
    if fixture.windows == 1 then
        return
    end
    local tab, win = api.nvim_get_current_tabpage(), api.nvim_get_current_win()
    local empty = api.nvim_create_buf(false, false)
    if fixture.tabs > 1 then
        for _ = 2, fixture.tabs do
            vim.cmd("$tab split")
            api.nvim_win_set_buf(0, empty)
        end
        api.nvim_set_current_tabpage(tab)
    else
        local function split(target, side)
            return api.nvim_open_win(empty, false, { split = side, win = target })
        end
        local right = split(win, "right")
        local bottom_left = split(win, "below")
        local bottom_right = split(right, "below")
        split(split(bottom_left, "right"), "below")
        split(split(bottom_right, "right"), "below")
    end
    api.nvim_set_current_win(win)
end

-- Direct jobs intentionally have no persistent identity. The seed contains
-- only empty layout slots; attach jobs after loading each measured live view.
function M.start_terminals(fixture)
    local api = vim.api
    local editor = api.nvim_get_current_win()
    local count = 0
    for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
        if win ~= editor then
            local buf = api.nvim_create_buf(false, false)
            api.nvim_win_set_buf(win, buf)
            local job = api.nvim_win_call(win, function()
                return vim.fn.jobstart({ "cat" }, { term = true })
            end)
            assert(job > 0, "could not start terminal scaling fixture")
            count = count + 1
        end
    end
    assert(count == fixture.terminals, "terminal fixture has the wrong number of slots")
end

local function upvalue(fn, wanted)
    if type(fn) ~= "function" then
        return
    end
    local index = 1
    while true do
        local name, value = debug.getupvalue(fn, index)
        if not name or name == wanted then
            return value, name and index
        end
        index = index + 1
    end
end

function M.count_sidebar_winclosed(get_phase)
    local timings = {
        foreground = { sidebar_winclosed_calls = 0, sidebar_winclosed_ms = 0 },
        post_foreground = { sidebar_winclosed_calls = 0, sidebar_winclosed_ms = 0 },
    }
    local api = vim.api
    local group, register = api.nvim_create_augroup, api.nvim_create_autocmd
    local sidebar_group
    api.nvim_create_augroup = function(name, opts)
        local id = group(name, opts)
        if name == "sess-sidebar" then
            sidebar_group = id
        end
        return id
    end
    api.nvim_create_autocmd = function(event, opts)
        if event == "WinClosed" and sidebar_group and opts.group == sidebar_group then
            local callback = opts.callback
            opts.callback = function(...)
                local sample = timings[get_phase()]
                if not sample then
                    return callback(...)
                end
                local started = vim.uv.hrtime()
                local result = callback(...)
                sample.sidebar_winclosed_calls = sample.sidebar_winclosed_calls + 1
                sample.sidebar_winclosed_ms = sample.sidebar_winclosed_ms
                    + (vim.uv.hrtime() - started) / 1e6
                return result
            end
        end
        return register(event, opts)
    end
    return timings,
        function()
            api.nvim_create_augroup, api.nvim_create_autocmd = group, register
        end
end

function M.count_work(get_phase, storage, counters)
    local function counter(key)
        for _, phase in pairs(counters) do
            phase[key] = 0
        end
        return function(amount)
            local phase = counters[get_phase()]
            if phase then
                phase[key] = phase[key] + (amount or 1)
            end
        end
    end
    local function hook(target, key, label)
        local increment = counter(label)
        local original = target[key]
        target[key] = function(...)
            increment()
            return original(...)
        end
    end
    local scan = counter("full_buffer_lists")
    local entries = counter("buffer_list_entries")
    local list = vim.api.nvim_list_bufs
    vim.api.nvim_list_bufs = function(...)
        local buffers = list(...)
        scan()
        entries(#buffers) -- Entries returned to Lua, not proof every caller visited each entry.
        return buffers
    end
    for _, geometry in ipairs({ "width", "height", "position", "config" }) do
        hook(vim.api, "nvim_win_get_" .. geometry, "window_" .. geometry .. "_reads")
    end
    local state = require("sess.state")
    local copy = counter("inactive_view_copies")
    local get_view = state.get_view
    state.get_view = function(id)
        local view = get_view(id)
        if view and get_phase() and not state.is_current_session(id) then
            copy()
        end
        return view
    end

    -- Observe the storage implementation seams, including the read-before-
    -- replace and the scan of new bytes. Omit a metric if that seam is absent.
    -- Count whole-record decodes, not the scanner's individual escaped keys.
    local read = upvalue(storage.read_session, "operation") or storage.read_session
    local replace = upvalue(storage.replace_snapshot, "operation") or storage.replace_snapshot
    local read_owner = upvalue(read, "read_snapshot_at") and read or replace
    local read_snapshot, read_index = upvalue(read_owner, "read_snapshot_at")
    local function instrument(owner, name, label, measure_bytes, filter)
        local original, index = upvalue(owner, name)
        if not index then
            return
        end
        local calls = counter(label)
        local duration = counter(label .. "_ms")
        local bytes = measure_bytes and counter(label .. "_input_bytes")
        debug.setupvalue(owner, index, function(input, ...)
            if not get_phase() or (filter and not filter(input)) then
                return original(input, ...)
            end
            calls()
            if bytes then
                bytes(#input)
            end
            local started = vim.uv.hrtime()
            local function result(...)
                duration((vim.uv.hrtime() - started) / 1e6)
                return ...
            end
            return result(original(input, ...))
        end)
    end
    local editor = require("sess.editor")
    instrument(editor.capture, "is_session_excluded_buffer", "editing_buffer_exclusions")
    instrument(read_snapshot, "read_file", "snapshot_file_read_attempts", false, function(path)
        return path:match("/session%.json$") ~= nil
    end)
    local scanner_owner = upvalue(read_snapshot, "check_snapshot_json") and read_snapshot or replace
    instrument(scanner_owner, "check_snapshot_json", "snapshot_json_scans", true)
    if read_index then
        local reading_snapshot = false
        debug.setupvalue(read_owner, read_index, function(...)
            if not get_phase() then
                return read_snapshot(...)
            end
            reading_snapshot = true
            local values = vim.F.pack_len(read_snapshot(...))
            reading_snapshot = false
            return unpack(values, 1, values.n)
        end)
        instrument(read_snapshot, "decode_json", "snapshot_json_decodes", true, function()
            return reading_snapshot
        end)
    end
    local snapshot = require("sess.snapshot")
    for key, label in pairs({
        validate = "snapshot_schema",
        check_restore = "snapshot_availability",
    }) do
        local original = snapshot[key]
        local calls, duration = counter(label .. "_calls"), counter(label .. "_ms")
        snapshot[key] = function(...)
            if not get_phase() then
                return original(...)
            end
            calls()
            local started = vim.uv.hrtime()
            local function result(...)
                duration((vim.uv.hrtime() - started) / 1e6)
                return ...
            end
            return result(original(...))
        end
    end
    return counters
end

return M
