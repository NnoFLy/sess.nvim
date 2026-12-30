-- Persistence profile: time the public save/load and managed exit dispatches.
return function(config, bench)
    local uv = vim.uv
    local function ms(started)
        return (uv.hrtime() - started) / 1e6
    end
    local checked = bench.checked
    bench.setup({ auto_save = false, notifications = { enabled = false } })
    local api = require("sess.api")
    local editor = require("sess.editor")
    local storage = require("sess.storage")
    local snapshot = require("sess.snapshot")
    local resume = require("sess.api.resume")
    local buffers = tonumber(vim.env.SESS_BENCH_SAVE_BUFFERS or "10")
    assert(buffers and buffers >= 10 and buffers % 1 == 0, "expected at least 10 fixture buffers")

    local function seed(name)
        local cwd = bench.project(name)
        local id = checked(api.session.create(cwd, { id = name, name = name })).id
        for index = 1, buffers do
            local path = cwd .. ("/file-%02d.txt"):format(index)
            assert(vim.fn.writefile(vim.fn["repeat"]({ "one session line" }, 20), path) == 0)
            local escaped = vim.fn.fnameescape(path)
            if index == 1 then
                vim.cmd.edit(escaped)
            elseif index == 3 then
                vim.cmd.tabedit(escaped)
            elseif index <= 4 then
                vim.cmd.split(escaped)
            else
                vim.cmd.badd(escaped)
            end
        end
        -- The local-directory case changes the value, not whether a scope
        -- exists. Seed that same scope before taking any measurements.
        vim.cmd.lcd(vim.fn.fnameescape(cwd))
        checked(api.session.save())
        return id, cwd
    end
    local a, cwd = seed("profile-a")
    local b = seed("profile-b")
    checked(api.session.load(a))
    bench.project("local-cwd")

    local file_win = vim.api.nvim_get_current_win()
    local file_buf = vim.api.nvim_get_current_buf()
    local file_path = vim.api.nvim_buf_get_name(file_buf)
    local sample
    local restores = {}
    local function measured(name, original)
        return function(...)
            if not sample then
                return original(...)
            end
            if name == "json_scan" then
                sample.json_scan_bytes = sample.json_scan_bytes + #(...)
            end
            local started = uv.hrtime()
            local function result(...)
                if name == "buffer_scan" then
                    sample.buffer_visits = sample.buffer_visits + #(...)
                end
                sample[name .. "_calls"] = sample[name .. "_calls"] + 1
                sample[name .. "_ms"] = sample[name .. "_ms"] + ms(started)
                return ...
            end
            return result(original(...))
        end
    end
    local spans = {
        { editor, "capture", "capture" },
        { snapshot, "project", "serialize" },
        { storage, "replace_snapshot", "replace" },
        { storage, "write_metadata", "metadata" },
        { storage, "write_workspace", "workspace" },
        { storage, "read_session", "snapshot_read" },
        { snapshot, "validate", "schema" },
        { vim.json, "decode", "json_decode" },
        { uv, "fs_rename", "rename" },
        { vim.api, "nvim_win_get_width", "geometry" },
        { vim.api, "nvim_win_get_height", "geometry" },
        { vim.api, "nvim_list_bufs", "buffer_scan" },
    }

    -- These are private storage stages: observe them here without putting
    -- counters on the production read/write paths. Upvalue slots are shared
    -- by the reader and writer, so wrap each slot only once.
    local function find_upvalue(fn, name)
        for index = 1, math.huge do
            local key, value = debug.getupvalue(fn, index)
            if key == name then
                return index, value
            end
            assert(key, "cannot profile storage stage: " .. name)
        end
    end
    local storage_spans = {
        read_file = "storage_read",
        check_snapshot_json = "json_scan",
    }
    local function profile_storage(fn, member, name)
        local slot, original = find_upvalue(fn, member)
        debug.setupvalue(fn, slot, measured(name, original))
        restores[#restores + 1] = function()
            debug.setupvalue(fn, slot, original)
        end
    end
    local _, replace_snapshot = find_upvalue(storage.replace_snapshot, "operation")
    local _, read_snapshot = find_upvalue(replace_snapshot, "read_snapshot_at")
    for member, name in pairs(storage_spans) do
        profile_storage(read_snapshot, member, name)
    end
    local function take(name, action)
        sample = {}
        for _, span in ipairs(spans) do
            sample[span[3] .. "_calls"], sample[span[3] .. "_ms"] = 0, 0
        end
        for _, stage in pairs(storage_spans) do
            sample[stage .. "_calls"], sample[stage .. "_ms"] = 0, 0
        end
        sample.buffer_visits, sample.json_scan_bytes = 0, 0
        local started = uv.hrtime()
        checked(action())
        sample.elapsed_ms = ms(started)
        bench.add(name, sample)
        sample = nil
    end
    local function save_case(name, prepare)
        for _ = 1, config.samples do
            local cleanup = prepare and prepare()
            take(name, api.session.save)
            local data, err = storage.read_session(a)
            assert(data and #data.tabs > 0, err)
            if cleanup then
                cleanup()
                -- Reset both the live layout and the previous persisted input.
                checked(api.session.save())
            end
        end
    end

    for _, span in ipairs(spans) do
        bench.instrument(span[1], span[2], function(original)
            return measured(span[3], original)
        end, restores)
    end
    save_case("unchanged")
    save_case("cursor", function()
        vim.api.nvim_win_set_cursor(file_win, { 8, 3 })
        return function()
            vim.api.nvim_win_set_cursor(file_win, { 1, 0 })
        end
    end)
    save_case("resized_split", function()
        local height = vim.api.nvim_win_get_height(file_win)
        vim.api.nvim_win_set_height(file_win, height - 2)
        assert(vim.api.nvim_win_get_height(file_win) ~= height)
        return function()
            vim.api.nvim_win_set_height(file_win, height)
        end
    end)
    save_case("new_tab", function()
        vim.cmd.tabedit(vim.fn.fnameescape(file_path))
        return function()
            vim.cmd.tabclose()
        end
    end)
    save_case("local_cwd", function()
        assert(vim.fn.haslocaldir(0) == 1 and vim.fn.getcwd() == cwd)
        vim.cmd.lcd(vim.fn.fnameescape(config.projects .. "/local-cwd"))
        return function()
            vim.cmd.lcd(vim.fn.fnameescape(cwd))
        end
    end)
    save_case("terminal_opened", function()
        vim.cmd.new()
        local buf = vim.api.nvim_get_current_buf()
        local job = vim.fn.jobstart({ "sh" }, { term = true })
        assert(job > 0, "could not start fixture terminal")
        return function()
            vim.fn.jobstop(job)
            assert(vim.fn.jobwait({ job }, 2000)[1] ~= -1, "fixture terminal did not stop")
            vim.api.nvim_set_current_win(file_win)
            vim.api.nvim_buf_delete(buf, { force = true })
        end
    end)
    for _ = 1, config.samples do
        take("switch_outgoing", function()
            return api.session.load(b)
        end)
        assert(api.state.current().id == b)
        checked(api.session.load(a))
        take("exit_auto_save_on", function()
            return resume.exit({ auto_save = true })
        end)
        take("exit_auto_save_off", function()
            return resume.exit({ auto_save = false })
        end)
    end
    for _, restore in ipairs(restores) do
        restore()
    end
end
