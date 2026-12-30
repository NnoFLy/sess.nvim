fixture.setup()
local storage = require("sess.storage")
local uv = vim.uv
local id = "record"
local metadata = {
    name = id,
    cwd = fixture.directory("project"),
    created_at = 1,
    last_used_at = 1,
    pinned = false,
}
local record = {
    version = 1,
    cwd = metadata.cwd,
    selected = 1,
    buffers = {
        { kind = "file", path = metadata.cwd .. '/café " | echo not-a-command', listed = true },
    },
    tabs = {
        {
            selected = 1,
            layout = { "leaf", 1 },
            windows = {
                {
                    buffer = 1,
                    view = {
                        lnum = 1,
                        col = 0,
                        coladd = 0,
                        curswant = 0,
                        topline = 1,
                        topfill = 0,
                        leftcol = 0,
                        skipcol = 0,
                    },
                },
            },
        },
    },
}
local updated = vim.deepcopy(record)
updated.tabs[1].name = "updated"

local function write(path, content)
    local file = assert(io.open(path, "wb"))
    assert(file:write(content))
    assert(file:close())
end

local function bytes(path)
    local file = assert(io.open(path, "rb"))
    local content = assert(file:read("*a"))
    assert(file:close())
    return content
end

local function status(expected, diagnostic)
    local actual, err = storage.inspect_snapshot(id)
    fixture.equal(expected, actual)
    assert(err and err:find(diagnostic, 1, true), tostring(err))
    local result, read_err, read_status = storage.read_session(id)
    fixture.equal(nil, result)
    fixture.equal(err, read_err)
    fixture.equal(expected, read_status)
    local valid, validation_err, validation_status = storage.validate_snapshot(id)
    fixture.equal(false, valid)
    fixture.equal(err, validation_err)
    fixture.equal(expected, validation_status)
end

local function inject(name, replacement, run)
    local original = uv[name]
    uv[name] = function(...)
        return replacement(original, ...)
    end
    local ok, err = pcall(run)
    uv[name] = original
    assert(ok, tostring(err))
end

local function check_store()
    status("unavailable", "missing session snapshot")
    assert(storage.create_with_metadata(id, metadata))
    local path = assert(storage.get_session_path(id))
    local parent = vim.fs.dirname(path)
    local legacy = parent .. "/session.vim"
    local script = "let g:sess_legacy_record_executed = 1\n"
    fixture.equal("session.json", vim.fs.basename(path))
    status("unavailable", "missing session snapshot")
    assert(storage.replace_snapshot(id, record))
    fixture.equal(record, assert(storage.read_session(id)))
    fixture.equal("available", storage.inspect_snapshot(id))
    assert(storage.validate_snapshot(id))
    local original = bytes(path)
    local entries = vim.fn.readdir(parent)

    local reuse = {}
    local function rejects_reuse(expected, diagnostic)
        local result, err, actual = storage.read_session(id, reuse)
        fixture.equal(nil, result)
        fixture.equal(expected, actual)
        assert(err and err:find(diagnostic, 1, true), tostring(err))
        fixture.equal(nil, next(reuse))
    end
    local parses = 0
    local decode = vim.json.decode
    vim.json.decode = function(content, ...)
        if content == original then
            parses = parses + 1
        end
        return decode(content, ...)
    end
    fixture.equal(record, assert(storage.read_session(id, reuse)))
    fixture.equal(record, assert(storage.read_session(id, reuse)))
    fixture.equal(1, parses)
    local replacement = parent .. "/replacement"
    write(replacement, original)
    assert(uv.fs_rename(replacement, path))
    fixture.equal(record, assert(storage.read_session(id, reuse)))
    fixture.equal(2, parses) -- Identical bytes but a different inode.
    vim.json.decode = decode

    local duplicate = '{"version":1,"vers\\u0069on":1}'
    write(path, duplicate .. string.rep(" ", #original - #duplicate))
    fixture.equal(#original, #bytes(path))
    rejects_reuse("invalid", "duplicate")
    write(path, original)

    fixture.equal(record, assert(storage.read_session(id, reuse)))
    write(legacy, script)
    rejects_reuse("ambiguous", "both session.json and session.vim exist")
    assert(uv.fs_unlink(legacy))

    fixture.equal(record, assert(storage.read_session(id, reuse)))
    local file_stats = 0
    inject("fs_fstat", function(fstat, fd)
        local stat, err, code = fstat(fd)
        if stat and stat.type == "file" then
            file_stats = file_stats + 1
            if file_stats == 2 then
                stat.mtime.sec = stat.mtime.sec + 1
            end
        end
        return stat, err, code
    end, function()
        rejects_reuse("unavailable", "file changed while reading")
    end)
    fixture.equal(2, file_stats)

    fixture.equal(record, assert(storage.read_session(id, reuse)))
    local parent_fd
    inject("fs_open", function(open, file, ...)
        parent_fd = tonumber(file:match("/fd/(%d+)/session%.json$")) or parent_fd
        return open(file, ...)
    end, function()
        inject("fs_close", function(close, fd)
            if fd == parent_fd then
                return nil, "injected read parent close failure"
            end
            return close(fd)
        end, function()
            local result, err, actual = storage.read_session(id, reuse)
            if parent_fd then
                fixture.equal(nil, result)
                fixture.equal("unavailable", actual)
                assert(err and err:find("injected read parent close failure", 1, true), err)
                fixture.equal(nil, next(reuse))
            else
                fixture.equal(record, result) -- Fallback uses a directory path, not a handle.
            end
        end)
    end)
    if parent_fd then
        assert(storage.init(storage.root())) -- Retry release of the retained directory descriptor.
    end

    local function rejects_save(diagnostic)
        local ok, err = storage.replace_snapshot(id, updated)
        assert(not ok and err and err:find(diagnostic, 1, true), tostring(err))
    end

    for _, bad in ipairs({
        '{"version":1,',
        '{"version":01}',
        '{"version":1.}',
        '{"version":1e+}',
        '{"version":NaN}',
        '{"version":1e309}',
        '{"version":1,"vers\\u0069on":2}',
        '{"version":2,"extra":"a\n"}',
        '{"version":2,"extra":"\255"}',
        '{"version":2,"extra":' .. string.rep("[", 128) .. string.rep("]", 128) .. "}",
        string.rep(" ", 8 * 1024 * 1024 + 1),
    }) do
        write(path, bad)
        status("invalid", "invalid session snapshot")
        rejects_save("invalid session snapshot")
        assert(bad == bytes(path), "invalid bytes were overwritten")
        fixture.equal(entries, vim.fn.readdir(parent))
    end

    local unsupported = '{"version":2}'
    write(path, unsupported)
    status("unsupported", "unsupported session snapshot version")
    rejects_save("unsupported session snapshot version")
    fixture.equal(unsupported, bytes(path))

    assert(uv.fs_unlink(path))
    write(legacy, script)
    status("unsupported", "unsupported legacy session snapshot")
    rejects_save("unsupported legacy session snapshot")
    fixture.equal(nil, uv.fs_lstat(path))
    fixture.equal(script, bytes(legacy))
    for _, json in ipairs({ original, "corrupt" }) do
        write(path, json)
        status("ambiguous", "both session.json and session.vim exist")
        rejects_save("ambiguous session snapshot")
        fixture.equal(json, bytes(path))
        fixture.equal(script, bytes(legacy))
    end
    assert(uv.fs_unlink(legacy))
    write(path, original)

    inject("fs_open", function(open, file, ...)
        if vim.fs.basename(file) == "session.json" then
            return nil, "injected unreadable file", "EACCES"
        end
        return open(file, ...)
    end, function()
        status("unavailable", "injected unreadable file")
        rejects_save("injected unreadable file")
    end)
    fixture.equal(original, bytes(path))

    local outside = parent .. "/outside"
    write(outside, "outside")
    assert(uv.fs_unlink(path))
    assert(uv.fs_symlink(outside, path))
    status("unavailable", "expected a regular file")
    rejects_save("expected a regular file")
    fixture.equal("link", assert(uv.fs_lstat(path)).type)
    fixture.equal("outside", bytes(outside))
    assert(uv.fs_unlink(path))
    assert(uv.fs_unlink(outside))
    write(path, original)

    local function preserves_original()
        fixture.equal(original, bytes(path))
        fixture.equal(entries, vim.fn.readdir(parent))
    end
    local write_calls = 0
    inject("fs_write", function(write_fd, fd, content, offset)
        write_calls = write_calls + 1
        if write_calls == 1 then
            return write_fd(fd, content:sub(1, 3), offset)
        end
        return nil, "injected short write failure"
    end, function()
        rejects_save("injected short write failure")
    end)
    fixture.equal(2, write_calls)
    preserves_original()
    for _, name in ipairs({ "fs_fsync", "fs_rename" }) do
        inject(name, function()
            return nil, "injected " .. name .. " failure"
        end, function()
            rejects_save("injected " .. name .. " failure")
        end)
        preserves_original()
    end
    local function replace_temporary(temporary)
        assert(uv.fs_unlink(temporary))
        write(temporary, "replacement")
        return parent .. "/" .. vim.fs.basename(temporary)
    end
    local function preserves_replacement(replacement)
        fixture.equal("replacement", bytes(replacement))
        assert(uv.fs_unlink(replacement))
        preserves_original()
    end
    local function with_replaced_temporary(run)
        local replacement, temporary_fd
        inject("fs_mkstemp", function(mkstemp, pattern)
            local fd, temporary = assert(mkstemp(pattern))
            temporary_fd = fd
            replacement = replace_temporary(temporary)
            return fd, temporary
        end, function()
            run(function(fd)
                return fd == temporary_fd
            end)
        end)
        preserves_replacement(replacement)
    end

    with_replaced_temporary(function()
        rejects_save("temporary file was replaced")
    end)
    for _, name in ipairs({ "fs_write", "fs_fsync", "fs_close" }) do
        with_replaced_temporary(function(is_temporary)
            inject(name, function(operation, fd, ...)
                if is_temporary(fd) then
                    return nil, "injected temporary " .. name .. " failure"
                end
                return operation(fd, ...)
            end, function()
                rejects_save("injected temporary " .. name .. " failure")
            end)
        end)
    end
    with_replaced_temporary(function()
        inject("fs_fsync", function(sync, fd)
            write(legacy, script)
            return sync(fd)
        end, function()
            rejects_save("ambiguous session snapshot")
        end)
        fixture.equal(script, bytes(legacy))
        assert(uv.fs_unlink(legacy))
    end)
    with_replaced_temporary(function()
        local changed = original .. " "
        inject("fs_fsync", function(sync, fd)
            write(path, changed)
            return sync(fd)
        end, function()
            rejects_save("session snapshot changed before replacement")
        end)
        fixture.equal(changed, bytes(path))
        write(path, original)
    end)
    local replacement
    inject("fs_rename", function(_, temporary)
        replacement = replace_temporary(temporary)
        return nil, "injected rename failure after temporary replacement"
    end, function()
        rejects_save("injected rename failure after temporary replacement")
    end)
    preserves_replacement(replacement)
    inject("fs_write", function(_, _, content)
        return #content -- A claimed complete write without bytes on disk.
    end, function()
        rejects_save("unexpected size")
    end)
    preserves_original()

    inject("fs_fsync", function(sync, fd)
        write(legacy, script)
        return sync(fd)
    end, function()
        rejects_save("ambiguous session snapshot")
    end)
    fixture.equal(script, bytes(legacy))
    assert(uv.fs_unlink(legacy))
    preserves_original()
    local parent_fd
    inject("fs_mkstemp", function(mkstemp, pattern)
        parent_fd = tonumber(pattern:match("/fd/(%d+)/"))
        return mkstemp(pattern)
    end, function()
        inject("fs_close", function(close, fd)
            if fd == parent_fd then
                return nil, "injected final parent close failure"
            end
            return close(fd)
        end, function()
            local ok, err, committed = storage.replace_snapshot(id, updated)
            if parent_fd then
                assert(
                    not ok
                        and committed
                        and err:find("injected final parent close failure", 1, true),
                    tostring(err)
                )
            else
                assert(ok, tostring(err))
            end
        end)
    end)
    fixture.equal(updated, assert(storage.read_session(id)))
    if parent_fd then
        assert(storage.init(storage.root())) -- Retry release of the retained directory descriptor.
    end
    fixture.equal(entries, vim.fn.readdir(parent))
    fixture.equal(nil, vim.g.sess_legacy_record_executed)
end

check_store()
local fallback_root = fixture.directory("fallback")
inject("os_uname", function()
    return { sysname = "Windows_NT" }
end, function()
    assert(storage.init(fallback_root))
end)
check_store()

-- Health and Telescope report the same statuses as the reader.
local path = assert(storage.get_session_path(id))
write(vim.fs.dirname(path) .. "/session.vim", "let g:sess_legacy_record_executed = 1\n")
local messages = {}
for _, level in ipairs({ "start", "ok", "warn", "error", "info" }) do
    vim.health[level] = function(message)
        messages[#messages + 1] = message
    end
end
require("sess.health").check()
assert(table.concat(messages, "\n"):find("Snapshot ambiguous for record", 1, true))
local ok, err, preview = require("sess.api").session.preview(id)
assert(ok, tostring(err))
fixture.equal("ambiguous", preview.snapshot_status)
local formatter = require("telescope._extensions.sess.preview")
local display = table.concat(formatter.format(preview.session, preview), "\n")
assert(display:find("Snapshot: ambiguous", 1, true), display)
assert(not display:find("sess_legacy_record_executed", 1, true), display)
fixture.equal(nil, vim.g.sess_legacy_record_executed)
