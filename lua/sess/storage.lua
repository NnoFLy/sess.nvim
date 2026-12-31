local M = {}

local consts = require("sess.consts")
local mark = require("sess.mark")
local path_utils = require("sess.path")

---@class Sess.SessionFiles
---@field metadata string
---@field session string

---@class Sess.CatalogRecord
---@field metadata Sess.SessionMetadata
---@field size integer
---@field mtime_sec integer
---@field mtime_nsec integer

---@class Sess.SessionPaths
---@field dir string
---@field metadata string
---@field session string
---@field git_status string

---@class Sess.TrashEntry
---@field key string Stable trash directory name.
---@field id Sess.SessionId Original session id.
---@field metadata Sess.SessionMetadata
---@field deleted_at Sess.Timestamp

local root_path ---@type string?
local root_fd ---@type integer?
local descriptor_prefix ---@type string?
local directory_open_flags ---@type integer?
local file_open_flags ---@type integer?
local descriptor_mode = false
local pending_descriptors = {} ---@type table<integer, string>
local pending_descriptor_count = 0
local retained_descriptor_count = 0

---@class Sess.DescriptorState
---@field label string?
---@field cleanup_pending boolean
---@field counts_toward_capacity boolean
local descriptor_states = {} ---@type table<integer, Sess.DescriptorState>
local active_descriptor_count = 0

-- A failed close keeps ownership of the descriptor here. Do not allow cleanup
-- failures to turn into an unbounded descriptor leak: once this small queue is
-- full, new descriptor-producing operations fail before opening another one.
-- Handles which race queue saturation remain in descriptor_states until the
-- owning retry pass succeeds; descriptor-producing operations are refused
-- while the retained collection is at its bound.
local MAX_PENDING_DESCRIPTORS = 8
local CLOSE_ATTEMPTS = 3

local O_RDONLY = (vim.uv.constants and vim.uv.constants.O_RDONLY) or 0

local function append_error(primary, cleanup)
    if not cleanup then
        return primary
    end
    if not primary or primary == "" then
        return cleanup
    end
    if tostring(primary):find(tostring(cleanup), 1, true) then
        return primary
    end
    return tostring(primary) .. "; " .. tostring(cleanup)
end

local function pending_close_error(fd, label)
    local state = descriptor_states[fd]
    local descriptor_label = label
        or (state and state.label)
        or pending_descriptors[fd]
        or "descriptor"
    return "failed to close " .. descriptor_label .. ": close is still pending"
end

local function track_descriptor(fd, label, counts_toward_capacity)
    if not fd then
        return
    end
    descriptor_states[fd] = {
        label = label,
        cleanup_pending = false,
        counts_toward_capacity = counts_toward_capacity ~= false,
    }
    if descriptor_states[fd].counts_toward_capacity then
        active_descriptor_count = active_descriptor_count + 1
    end
end

local function forget_descriptor(fd)
    local state = descriptor_states[fd]
    if not state then
        return
    end
    if state.counts_toward_capacity and not state.cleanup_pending then
        active_descriptor_count = active_descriptor_count - 1
    end
    if state.cleanup_pending then
        retained_descriptor_count = retained_descriptor_count - 1
    end
    if pending_descriptors[fd] then
        pending_descriptors[fd] = nil
        pending_descriptor_count = pending_descriptor_count - 1
    end
    descriptor_states[fd] = nil
end

local function close_descriptor(fd, label, retry_pending)
    if not fd then
        return true
    end

    local state = descriptor_states[fd]
    -- A caller which does not own a retained handle must never issue a second
    -- close for it. The retry path below is the sole owner of retries.
    if state and state.cleanup_pending and not retry_pending then
        return false, pending_close_error(fd, label)
    end

    local close_err
    for _ = 1, CLOSE_ATTEMPTS do
        local closed
        closed, close_err = vim.uv.fs_close(fd)
        if closed then
            forget_descriptor(fd)
            return true
        end
    end

    -- Keep the descriptor reachable until a later retry succeeds. Normally an
    -- active descriptor has already reserved a slot in the bounded pending
    -- collection. The saturation branch handles a persistent descriptor (or a
    -- close race) that reaches this point while that collection is full.
    if not state then
        state = {
            label = label,
            cleanup_pending = false,
            counts_toward_capacity = true,
        }
        descriptor_states[fd] = state
        active_descriptor_count = active_descriptor_count + 1
    end
    state.label = state.label or label
    if not state.cleanup_pending then
        state.cleanup_pending = true
        if state.counts_toward_capacity then
            active_descriptor_count = active_descriptor_count - 1
        end
        retained_descriptor_count = retained_descriptor_count + 1
        if pending_descriptor_count < MAX_PENDING_DESCRIPTORS then
            pending_descriptors[fd] = state.label
            pending_descriptor_count = pending_descriptor_count + 1
        end
    end

    local description = "failed to close "
        .. (label or state.label or "descriptor")
        .. ": "
        .. tostring(close_err or "unknown error")
    if not pending_descriptors[fd] then
        description = description
            .. "; descriptor cleanup queue is full ("
            .. MAX_PENDING_DESCRIPTORS
            .. " pending descriptors); descriptor retained for retry"
    end
    return false, description
end

local function descriptor_capacity_full(path, action)
    if retained_descriptor_count + active_descriptor_count < MAX_PENDING_DESCRIPTORS then
        return false
    end
    return true,
        "descriptor cleanup queue is full ("
            .. MAX_PENDING_DESCRIPTORS
            .. " retained descriptors); refusing to "
            .. action
            .. " "
            .. tostring(path)
end

local function open_descriptor(path, flags, mode, counts_toward_capacity)
    local full, capacity_err = descriptor_capacity_full(path, "open")
    if full then
        return nil, capacity_err
    end
    local fd, open_err, code = vim.uv.fs_open(path, flags, mode)
    if fd then
        track_descriptor(fd, nil, counts_toward_capacity)
    end
    return fd, open_err, code
end

local function make_temporary(path)
    local full, capacity_err = descriptor_capacity_full(path, "create temporary file")
    if full then
        return nil, capacity_err
    end
    local fd, temporary = vim.uv.fs_mkstemp(path)
    if fd then
        track_descriptor(fd, "temporary file", true)
    end
    return fd, temporary
end

-- libuv does not expose O_DIRECTORY/O_NOFOLLOW. These are the values from
-- the platform fcntl headers, kept named so the capability boundary is
-- explicit instead of mixing unrelated open flags at each call site.
local DESCRIPTOR_FLAGS = {
    Linux = {
        directory = 65536 + 131072, -- O_DIRECTORY | O_NOFOLLOW
        no_follow = 131072, -- O_NOFOLLOW
        nonblock = 2048, -- O_NONBLOCK
    },
    Darwin = {
        directory = 1048576 + 256, -- O_DIRECTORY | O_NOFOLLOW
        no_follow = 256, -- O_NOFOLLOW
        nonblock = 4, -- O_NONBLOCK
    },
    FreeBSD = {
        -- sys/fcntl.h: O_DIRECTORY=0x00020000, O_NOFOLLOW=0x00000100.
        directory = 131072 + 256,
        no_follow = 256,
        nonblock = 4, -- O_NONBLOCK
    },
}

local SESSIONS_DIR = "sessions"
local TRASH_DIR = "trash"

local METADATA_FILE = "metadata.json"
local SESSION_FILE = "session.json"
local LEGACY_SESSION_FILE = "session.vim"
local SNAPSHOT_MAX_BYTES = 8 * 1024 * 1024
local SNAPSHOT_MAX_JSON_DEPTH = 128
local CATALOG_FILE = "catalog.json"
local CATALOG_VERSION = 1
local WORKSPACE_MAX_BYTES = 1024 * 1024

-- The catalog is the read-mostly index for session metadata. Keep it in memory
-- after validation, while retaining metadata.json as the compatibility source
-- of truth for direct storage APIs and catalog rebuilds.
local catalog_cache ---@type table<string, Sess.CatalogRecord>?
local catalog_diagnostics ---@type string[]?
local catalog_skipped = {}
local marks_cache ---@type table<string, Sess.SessionId>?
local marks_cache_stamp

local function invalidate_catalog()
    catalog_cache = nil
    catalog_diagnostics = nil
    catalog_skipped = {}
end

local function invalidate_marks()
    marks_cache = nil
    marks_cache_stamp = nil
end

-- Compatibility export; mark syntax itself is domain-owned by sess.mark.
M.validate_mark = mark.validate

-- Internal helpers
local validate_id
local trusted_fallback_path

---@param ...string
---@return string
local function join(...)
    return vim.fs.joinpath(...)
end

local function assert_initialized()
    if not root_path then
        error("sess.storage is not initialized")
    end
end

---@return string
local function sessions_path()
    assert_initialized()

    return join(root_path, SESSIONS_DIR)
end

---@return string
local function trash_path()
    assert_initialized()

    return join(root_path, TRASH_DIR)
end

---@param id Sess.SessionId
---@return Sess.SessionPaths
local function session_paths(id)
    assert_initialized()

    local valid, err = validate_id(id)
    if not valid then
        error(err)
    end

    local dir = join(sessions_path(), id)

    return {
        dir = dir,
        metadata = join(dir, METADATA_FILE),
        session = join(dir, SESSION_FILE),
        git_status = join(dir, "git.json"),
    }
end

---@param path string
---@return boolean
local function file_exists(path)
    local stat = vim.uv.fs_lstat(path)
    return stat ~= nil and stat.type == "file"
end

local function trusted_dir(path, label)
    local stat, err, code = vim.uv.fs_lstat(path)
    if not stat then
        return false, "failed to access " .. label .. ": " .. tostring(err or path), code
    end
    if stat.type ~= "directory" then
        return false, "untrusted " .. label .. " (expected a directory): " .. path
    end
    return true
end

---@param path string
---@return boolean
local function dir_exists(path)
    local stat = vim.uv.fs_lstat(path)

    return stat ~= nil and stat.type == "directory"
end

local function trash_entry_path(key)
    if type(key) ~= "string" or key == "" or not key:match("^[%w_.%-]+$") then
        return nil, "invalid trash entry key"
    end

    return join(trash_path(), key)
end

local function ensure_private_dir(path, label)
    -- Validate the complete configured path before mkdir -p. Checking only the
    -- leaf would allow a symlinked configured-root ancestor to redirect the
    -- store outside the user's selected path.
    local trusted, trust_err = trusted_fallback_path(path, label)
    if not trusted then
        return false, trust_err
    end

    local existing = vim.uv.fs_lstat(path)
    if existing then
        if existing.type ~= "directory" then
            return false, "untrusted " .. label .. " (expected a directory): " .. path
        end
    elseif vim.fn.mkdir(path, "p") ~= 1 then
        return false, "failed to create " .. label .. ": " .. path
    end

    trusted, trust_err = trusted_dir(path, label)
    if not trusted then
        return false, trust_err
    end

    local ok, err = vim.uv.fs_chmod(path, 448) -- 0700
    if not ok then
        return false, "failed to restrict " .. label .. ": " .. tostring(err)
    end

    return true
end

---@param path string
---@return string?, string?
local function same_file(left, right)
    return left
        and right
        and left.type == "file"
        and right.type == "file"
        and left.dev == right.dev
        and left.ino == right.ino
end

local function matches_directory(stat, identity)
    return stat
        and stat.type == "directory"
        and stat.dev == identity.dev
        and stat.ino == identity.ino
end

local function file_stamp(stat)
    local mtime, ctime = stat.mtime or {}, stat.ctime or {}
    return {
        size = stat.size,
        sec = mtime.sec,
        nsec = mtime.nsec,
        dev = stat.dev,
        ino = stat.ino,
        ctime_sec = ctime.sec,
        ctime_nsec = ctime.nsec,
    }
end

local function stamp_matches(left, right)
    return left and right and vim.deep_equal(left, right)
end

local function unlink_with_error(path, previous)
    local removed, remove_err = vim.uv.fs_unlink(path)
    if not removed then
        return tostring(previous or "operation failed")
            .. "; failed to remove temporary file: "
            .. tostring(remove_err)
    end
    return previous
end

local function write_all(fd, content)
    local offset = 0
    while offset < #content do
        local written, write_err = vim.uv.fs_write(fd, content:sub(offset + 1), -1)
        if not written or written == 0 then
            return false, write_err or "failed to write file"
        end
        offset = offset + written
    end
    return true
end

local function read_all(fd, size)
    local chunks = {}
    local offset = 0
    while offset < size do
        local chunk, read_err = vim.uv.fs_read(fd, size - offset, offset)
        if not chunk then
            return nil, read_err
        end
        if #chunk == 0 then
            return nil, string.format("short read: expected %d bytes, got %d", size, offset)
        end
        chunks[#chunks + 1] = chunk
        offset = offset + #chunk
    end
    return table.concat(chunks)
end

local function storage_relative(path)
    if not root_path or path == root_path then
        return ""
    end
    local prefix = root_path .. "/"
    if path:sub(1, #prefix) ~= prefix then
        return nil
    end
    local relative = path:sub(#prefix + 1)
    if relative == "" or relative:match("(^|/)%.%.?(/|$)") then
        return nil
    end
    return relative
end

local function descriptor_path(fd, child)
    if not descriptor_prefix then
        return nil
    end
    return descriptor_prefix .. "/" .. tostring(fd) .. (child and "/" .. child or "")
end

trusted_fallback_path = function(path, label)
    local relative = storage_relative(path)
    if relative == nil then
        return false, "untrusted " .. label .. " path: " .. tostring(path)
    end

    -- Walk upward through every existing component, including the ancestors
    -- above root_path. Missing components are safe to create later; their
    -- existing parents are still checked. vim.fs.dirname handles POSIX roots,
    -- drive roots, and UNC roots without assuming a separator layout here.
    local current = path
    while true do
        local stat, stat_err = vim.uv.fs_lstat(current)
        if stat then
            if stat.type ~= "directory" then
                return false, "untrusted " .. label .. " path: " .. tostring(current)
            end
        elseif stat_err and not tostring(stat_err):match("ENOENT") then
            return false, "failed to access " .. label .. ": " .. tostring(stat_err)
        end

        local parent = vim.fs.dirname(current)
        if parent == current then
            break
        end
        current = parent
    end
    return true
end

local function trusted_fallback_dir(path, label)
    local trusted, trust_err = trusted_fallback_path(path, label)
    if not trusted then
        return false, trust_err
    end
    return trusted_dir(path, label)
end

local function open_storage_dir(path)
    if not descriptor_mode then
        local trusted, trust_err, code = trusted_fallback_dir(path, "storage parent directory")
        if not trusted then
            return nil, trust_err, code
        end
        return path
    end

    local relative = storage_relative(path)
    if relative == nil or not root_fd or not directory_open_flags then
        return nil, "secure no-follow storage descriptors are unavailable for " .. tostring(path)
    end

    -- Walk each component from the already-opened root. Opening only the
    -- final pathname component would still allow an attacker to replace an
    -- intermediate directory with a symlink between checks.
    local current, err = open_descriptor(descriptor_path(root_fd), "r", 0)
    if not current then
        return nil, err
    end
    for component in relative:gmatch("[^/]+") do
        local child, child_err, child_code =
            open_descriptor(descriptor_path(current, component), directory_open_flags, 0)
        local current_closed, current_close_err = close_descriptor(current, "storage directory")
        if current_closed then
            current = nil
        end
        if not child then
            return nil,
                append_error(child_err, current_close_err),
                current_closed and child_code or nil
        end
        if not current_closed then
            local child_closed, child_close_err = close_descriptor(child, "storage directory")
            return nil, append_error(current_close_err, child_closed and nil or child_close_err)
        end
        current = child
    end

    local stat = vim.uv.fs_fstat(current)
    if not stat or stat.type ~= "directory" then
        local closed, close_err = close_descriptor(current, "storage parent directory")
        if closed then
            current = nil
        end
        return nil,
            append_error(
                "untrusted storage parent directory: " .. path,
                closed and nil or close_err
            )
    end
    return current
end

-- A borrowed parent stays open across inspection and replacement.
local function read_file(path, max_size, borrowed_parent, include_stat)
    local fd
    local parent_fd
    local expected
    local open_err, code
    if descriptor_mode then
        if not file_open_flags then
            return nil, "secure no-follow file descriptors are unavailable for " .. path
        end

        parent_fd = borrowed_parent
        if not parent_fd then
            local parent_err
            parent_fd, parent_err = open_storage_dir(vim.fs.dirname(path))
            if not parent_fd then
                return nil, parent_err
            end
        end

        -- The parent descriptor is stable and the no-follow flag rejects a
        -- replaced leaf. O_NONBLOCK prevents waiting on a replaced FIFO.
        fd, open_err, code =
            open_descriptor(descriptor_path(parent_fd, vim.fs.basename(path)), file_open_flags, 0)
        local parent_closed, parent_close_err = true, nil
        if not borrowed_parent then
            parent_closed, parent_close_err = close_descriptor(parent_fd, "storage parent")
        end
        if parent_closed then
            parent_fd = nil
        end
        if not fd then
            return nil,
                append_error(open_err, parent_closed and nil or parent_close_err),
                parent_closed and code or nil
        end
        if not parent_closed then
            local fd_closed, fd_close_err = close_descriptor(fd, "file")
            if fd_closed then
                fd = nil
            end
            return nil, append_error(parent_close_err, fd_closed and nil or fd_close_err)
        end
    else
        local parent = vim.fs.dirname(path)
        local trusted, trust_err = trusted_fallback_dir(parent, "storage parent directory")
        if not trusted then
            return nil, trust_err
        end

        expected, open_err, code = vim.uv.fs_lstat(path)
        if not expected then
            return nil, open_err, code
        end
        if expected.type ~= "file" then
            return nil, "untrusted file path: " .. path
        end

        fd, open_err = open_descriptor(path, "r", 0)
        if not fd then
            return nil, open_err
        end
    end

    local actual = vim.uv.fs_fstat(fd)
    if not actual or actual.type ~= "file" or (expected and not same_file(expected, actual)) then
        local closed, close_err = close_descriptor(fd, "file")
        if closed then
            fd = nil
        end
        return nil,
            append_error("file changed while opening: " .. path, closed and nil or close_err)
    end

    local content, read_err
    if max_size and actual.size > max_size then
        read_err = "file is too large: " .. path
    else
        content, read_err = read_all(fd, actual.size)
        if content and include_stat then
            -- Pair the bytes with the descriptor's stamp, never a later
            -- stat of the pathname, which could name a different file.
            local after = vim.uv.fs_fstat(fd)
            if not after or not stamp_matches(file_stamp(actual), file_stamp(after)) then
                content, read_err = nil, "file changed while reading: " .. path
            end
        end
    end
    local closed, close_err = close_descriptor(fd, "file")
    if closed then
        fd = nil
    end
    if not content then
        local message = read_err or "failed to read file"
        return nil, append_error(message, closed and nil or close_err)
    end
    if not closed then
        return nil, close_err
    end

    if include_stat then
        return content, nil, nil, actual
    end
    return content
end

---@param path string
---@param content string
---@return boolean, string?
local function write_file_atomic_path(path, content)
    local parent_path = vim.fs.dirname(path)
    local trusted, trust_err = trusted_fallback_dir(parent_path, "storage parent directory")
    if not trusted then
        return false, trust_err
    end

    local fd, temporary = make_temporary(path .. ".tmp-XXXXXX")
    if not fd then
        return false, temporary
    end

    local written, write_err = write_all(fd, content)
    if not written then
        local closed, close_err = close_descriptor(fd, "temporary file")
        if closed then
            fd = nil
        end
        local err = unlink_with_error(temporary, write_err or "failed to write temporary file")
        return false, append_error(err, closed and nil or close_err)
    end

    local synced, sync_err = vim.uv.fs_fsync(fd)
    local closed, close_err = close_descriptor(fd, "temporary file")
    if closed then
        fd = nil
    end
    if not synced or not closed then
        local err = sync_err or (not synced and "failed to sync temporary file")
        err = append_error(err, closed and nil or close_err)
        return false, unlink_with_error(temporary, err)
    end

    local renamed, rename_err = vim.uv.fs_rename(temporary, path)
    if not renamed then
        return false, unlink_with_error(temporary, rename_err)
    end
    return true
end

---@param path string
---@param content string
---@param borrowed_parent integer? Trusted parent descriptor owned by the caller.
---@return boolean, string?, boolean? committed_on_failure
local function write_file_atomic(path, content, borrowed_parent)
    if not descriptor_mode then
        return write_file_atomic_path(path, content)
    end

    local parent_path = vim.fs.dirname(path)
    local parent_fd = borrowed_parent
    if not parent_fd then
        local parent_err
        parent_fd, parent_err = open_storage_dir(parent_path)
        if not parent_fd then
            return false, parent_err
        end
    end
    local function close_parent()
        if borrowed_parent then
            return true
        end
        return close_descriptor(parent_fd, "storage parent")
    end

    local name = vim.fs.basename(path)
    local anchored_parent = descriptor_path(parent_fd)
    local temporary_pattern = anchored_parent .. "/." .. name .. ".tmp-XXXXXX"
    local fd, tmp_path = make_temporary(temporary_pattern)
    if not fd then
        local parent_closed, parent_close_err = close_parent()
        if parent_closed then
            parent_fd = nil
        end
        return false, append_error(tmp_path, parent_closed and nil or parent_close_err)
    end

    local temporary = descriptor_path(parent_fd, vim.fs.basename(tmp_path))
    local destination = descriptor_path(parent_fd, name)
    local written, write_err = write_all(fd, content)
    if not written then
        local closed, close_err = close_descriptor(fd, "temporary file")
        if closed then
            fd = nil
        end
        local err = unlink_with_error(temporary, write_err or "failed to write temporary file")
        err = append_error(err, closed and nil or close_err)
        local parent_closed, parent_close_err = close_parent()
        if parent_closed then
            parent_fd = nil
        end
        err = append_error(err, parent_closed and nil or parent_close_err)
        return false, err
    end

    local synced, sync_err = vim.uv.fs_fsync(fd)
    local closed, close_err = close_descriptor(fd, "temporary file")
    if closed then
        fd = nil
    end
    if not synced or not closed then
        local err = sync_err or (not synced and "failed to sync temporary file")
        err = append_error(err, closed and nil or close_err)
        err = unlink_with_error(temporary, err)
        local parent_closed, parent_close_err = close_parent()
        if parent_closed then
            parent_fd = nil
        end
        err = append_error(err, parent_closed and nil or parent_close_err)
        return false, err
    end

    local rename_ok, rename_err = vim.uv.fs_rename(temporary, destination)
    local err
    if not rename_ok then
        err = unlink_with_error(temporary, rename_err)
    end
    local parent_closed, parent_close_err = close_parent()
    if parent_closed then
        parent_fd = nil
    end
    if not rename_ok then
        return false, append_error(err, parent_closed and nil or parent_close_err)
    end
    if not parent_closed then
        return false, parent_close_err, true
    end

    return true
end

local function decode_json(content)
    local ok, data = pcall(vim.json.decode, content)

    if not ok then
        return nil, "invalid JSON: " .. tostring(data)
    end

    if type(data) ~= "table" then
        return nil, "JSON root must be an object"
    end

    return data
end

-- vim.json.decode accepts non-JSON number spellings and overwrites duplicate
-- keys. Check those, UTF-8, and nesting before passing bytes to its parser.
local function check_snapshot_json(content)
    if not content:find("^[ \t\r\n]*{") then
        return nil, "JSON root must be an object"
    end

    local stack = {}
    local expect_key = false
    local at = 1
    while at <= #content do
        local char = content:sub(at, at)
        if char == "{" or char == "[" then
            if #stack == SNAPSHOT_MAX_JSON_DEPTH then
                return nil, "JSON nesting is too deep"
            end
            expect_key = char == "{"
            stack[#stack + 1] = expect_key and {} or false
            at = at + 1
        elseif char == "}" or char == "]" then
            if (char == "}" and not stack[#stack]) or (char == "]" and stack[#stack] ~= false) then
                return nil, "mismatched JSON delimiters"
            end
            stack[#stack] = nil
            expect_key = false
            at = at + 1
        elseif char == "," then
            expect_key = type(stack[#stack]) == "table"
            at = at + 1
        elseif char == '"' then
            local start = at
            local escaped = false
            while true do
                local special = content:find('["\\%z\1-\31\128-\255]', at + 1)
                if not special then
                    return nil, "unterminated JSON string"
                end
                local byte = content:byte(special)
                if byte == 34 then
                    at = special + 1
                    break
                elseif byte == 92 then
                    escaped = true
                    at = special + 1
                elseif byte < 32 then
                    return nil, "unescaped control byte in JSON string"
                else
                    local width
                    if byte < 224 then
                        width = 2
                    elseif byte < 240 then
                        width = 3
                    else
                        width = 4
                    end
                    local second = content:byte(special + 1) or 0
                    local lower = (byte == 224 and 160) or (byte == 240 and 144) or 128
                    local upper = (byte == 237 and 159) or (byte == 244 and 143) or 191
                    if byte < 194 or byte > 244 or second < lower or second > upper then
                        return nil, "invalid UTF-8 in JSON string"
                    end
                    for next_byte = special + 2, special + width - 1 do
                        local continuation = content:byte(next_byte) or 0
                        if continuation < 128 or continuation > 191 then
                            return nil, "invalid UTF-8 in JSON string"
                        end
                    end
                    at = special + width - 1
                end
            end
            if expect_key then
                local key = content:sub(start + 1, at - 2)
                if escaped then
                    local ok, decoded = pcall(vim.json.decode, content:sub(start, at - 1))
                    if not ok then
                        return nil, "invalid JSON object key"
                    end
                    key = decoded
                end
                local keys = stack[#stack]
                if keys[key] then
                    return nil, "duplicate JSON object key"
                end
                keys[key] = true
                expect_key = false
            end
        elseif char == "-" or char:match("%d") then
            local start = at
            local _, last = content:find("^-?%d+", at)
            if not last then
                return nil, "invalid JSON number"
            end
            local digits = char == "-" and at + 1 or at
            if last > digits and content:sub(digits, digits) == "0" then
                return nil, "leading zero in JSON number"
            end
            at = last + 1
            if content:sub(at, at) == "." then
                _, last = content:find("^%.%d+", at)
                if not last then
                    return nil, "invalid JSON fraction"
                end
                at = last + 1
            end
            if content:sub(at, at):match("[eE]") then
                _, last = content:find("^[eE][+-]?%d+", at)
                if not last then
                    return nil, "invalid JSON exponent"
                end
                at = last + 1
            end
            local number = tonumber(content:sub(start, at - 1))
            if not number or math.abs(number) == math.huge then
                return nil, "JSON number is out of range"
            end
        elseif char == " " or char == "\t" or char == "\r" or char == "\n" or char == ":" then
            at = at + 1
        elseif content:sub(at, at + 3) == "true" or content:sub(at, at + 3) == "null" then
            at = at + 4
        elseif content:sub(at, at + 4) == "false" then
            at = at + 5
        else
            return nil, "invalid JSON token"
        end
    end
    return true
end

---@param path string
---@param max_size integer?
---@return table?, string?
local function read_json(path, max_size, borrowed_parent)
    local content, err, code = read_file(path, max_size, borrowed_parent)
    if not content then
        return nil, err, code
    end
    return decode_json(content)
end

---@param data table
---@return Sess.SessionMetadata?, string?
local function validate_metadata(data)
    if type(data) ~= "table" then
        return nil, "invalid session metadata: expected an object"
    end

    local fields = {
        version = "number",
        name = "string",
        cwd = "string",
        created_at = "number",
        last_used_at = "number",
        pinned = "boolean",
    }

    for field, expected_type in pairs(fields) do
        if type(data[field]) ~= expected_type then
            return nil,
                string.format("invalid session metadata: field %s must be %s", field, expected_type)
        end
    end

    if data.version ~= consts.get_version() then
        return nil, "unsupported session metadata version: " .. tostring(data.version)
    end

    if vim.trim(data.name) == "" then
        return nil, "invalid session metadata: field name cannot be empty"
    end

    if vim.trim(data.cwd) == "" then
        return nil, "invalid session metadata: field cwd must be a non-empty path"
    end

    -- The saved path remains valid if a directory is later replaced by a symlink.
    if path_utils.normalize_absolute(data.cwd) ~= data.cwd then
        return nil, "invalid session metadata: field cwd must be a normalized absolute path"
    end

    local timestamps = { data.created_at, data.last_used_at }
    for _, timestamp in ipairs(timestamps) do
        if
            timestamp ~= timestamp
            or timestamp < 0
            or timestamp >= math.huge
            or timestamp ~= math.floor(timestamp)
        then
            return nil, "invalid session metadata: timestamps must be non-negative integers"
        end
    end

    return data --[[@as Sess.SessionMetadata]]
end

local function metadata_stamp(path)
    local stat, _, code = vim.uv.fs_lstat(path)
    if not stat then
        if code == "ENOENT" then
            return false
        end
        return nil
    end
    if stat.type == "file" then
        return file_stamp(stat)
    end
end

local function catalog_file_path()
    assert_initialized()
    return join(root_path, CATALOG_FILE)
end

local function validate_catalog_path(path)
    local stat, err, code = vim.uv.fs_lstat(path)
    if not stat then
        if code == "ENOENT" then
            return true, false
        end
        return false, "failed to access session catalog: " .. tostring(err or path)
    end
    if stat.type ~= "file" then
        return false, "untrusted session catalog path (expected a regular file): " .. path
    end
    return true, true
end

local function catalog_record(metadata, stamp)
    return {
        metadata = metadata,
        size = stamp and stamp.size,
        mtime_sec = stamp and stamp.sec,
        mtime_nsec = stamp and stamp.nsec,
        dev = stamp and stamp.dev,
        ino = stamp and stamp.ino,
        ctime_sec = stamp and stamp.ctime_sec,
        ctime_nsec = stamp and stamp.ctime_nsec,
    }
end

local function catalog_record_stamp(record)
    return {
        size = record.size,
        sec = record.mtime_sec,
        nsec = record.mtime_nsec,
        dev = record.dev,
        ino = record.ino,
        ctime_sec = record.ctime_sec,
        ctime_nsec = record.ctime_nsec,
    }
end

local write_json

local function write_catalog(records)
    local path = catalog_file_path()
    local safe, safe_err = validate_catalog_path(path)
    if not safe then
        return false, safe_err
    end
    local data = { version = CATALOG_VERSION, sessions = records }
    return write_json(path, data)
end

---@param path string
---@param data table
---@return boolean, string?, boolean? committed_on_failure
write_json = function(path, data)
    local ok, content = pcall(vim.json.encode, data)

    if not ok then
        return false, "failed to encode JSON: " .. tostring(content)
    end

    return write_file_atomic(path, content)
end

---@param id Sess.SessionId
---@return boolean, string?
validate_id = function(id)
    if type(id) ~= "string" then
        return false, "session id must be a string"
    end

    if id == "" then
        return false, "session id cannot be empty"
    end

    -- Session ids become directory names; keep them deliberately portable.
    if not id:match("^[%w_-]+$") then
        return false, "invalid session id: " .. id
    end

    return true
end

-- Inventory both leaf names without following them or reading legacy Vimscript.
local function snapshot_entry(paths, parent)
    local destination = descriptor_mode and descriptor_path(parent, SESSION_FILE) or paths.session
    local legacy = descriptor_mode and descriptor_path(parent, LEGACY_SESSION_FILE)
        or join(parent, LEGACY_SESSION_FILE)
    local stat, stat_err, stat_code = vim.uv.fs_lstat(destination)
    local legacy_stat, legacy_err, legacy_code = vim.uv.fs_lstat(legacy)
    if stat and legacy_stat then
        return nil,
            "ambiguous session snapshot: both session.json and session.vim exist",
            "ambiguous"
    end
    if not stat and stat_code ~= "ENOENT" then
        return nil, "unreadable session snapshot: " .. tostring(stat_err), "unavailable"
    end
    if not legacy_stat and legacy_code ~= "ENOENT" then
        return nil, "could not inspect legacy snapshot: " .. tostring(legacy_err), "unavailable"
    end
    if legacy_stat then
        return nil, "unsupported legacy session snapshot (session.vim)", "unsupported"
    end
    if not stat then
        return nil, "missing session snapshot: " .. paths.session, "missing"
    end
    if stat.type ~= "file" then
        return nil,
            "unreadable session snapshot (expected a regular file): " .. paths.session,
            "unavailable"
    end
    return stat
end

---@class Sess.SnapshotReadEntry
---@field id Sess.SessionId
---@field bytes string
---@field stamp table
---@field record table

local function read_snapshot_at(paths, parent, candidate)
    local entry, err, status = snapshot_entry(paths, parent)
    if not entry then
        return nil, err, status
    end
    if entry.size > SNAPSHOT_MAX_BYTES then
        return nil, "invalid session snapshot: file is too large", "invalid"
    end

    local content, read_err, _, stat = read_file(paths.session, SNAPSHOT_MAX_BYTES, parent, true)
    if not content then
        return nil, "unreadable session snapshot: " .. tostring(read_err), "unavailable"
    end
    local stamp = file_stamp(stat)
    if not stamp_matches(file_stamp(entry), stamp) then
        return nil, "unreadable session snapshot: file changed while opening", "unavailable"
    end
    -- Full safe read first; identity and exact bytes both have to match.
    if
        candidate
        and stamp.dev ~= nil
        and stamp.ino ~= nil
        and stamp.ino ~= 0
        and stamp.dev == candidate.stamp.dev
        and stamp.ino == candidate.stamp.ino
        and content == candidate.bytes
    then
        return candidate.record, nil, nil, stamp, content
    end
    local checked, check_err = check_snapshot_json(content)
    if not checked then
        return nil, "invalid session snapshot: " .. check_err, "invalid"
    end
    local record, decode_err = decode_json(content)
    if not record then
        return nil, "invalid session snapshot: " .. decode_err, "invalid"
    end
    local valid, validation_err, validation_status = require("sess.snapshot").validate(record)
    if not valid then
        return nil, validation_err, validation_status
    end
    return record, nil, nil, stamp, content
end

local function write_snapshot_at(paths, parent, content, previous)
    local parent_path = descriptor_mode and descriptor_path(parent) or parent
    local pattern = join(parent_path, "." .. SESSION_FILE .. ".tmp-XXXXXX")
    local fd, temporary = make_temporary(pattern)
    if not fd then
        return false, temporary
    end
    if descriptor_mode then
        temporary = descriptor_path(parent, vim.fs.basename(temporary))
    end

    local created = vim.uv.fs_fstat(fd)
    local err
    if not created or created.type ~= "file" then
        err = "could not identify temporary snapshot file"
    else
        local written, write_err = write_all(fd, content)
        if not written then
            err = write_err
        else
            local synced, sync_err = vim.uv.fs_fsync(fd)
            if not synced then
                err = sync_err or "failed to sync temporary snapshot"
            end
        end
    end
    local final = vim.uv.fs_fstat(fd)
    local function matches_temporary(stat)
        return same_file(created, final)
            and same_file(final, stat)
            and stamp_matches(file_stamp(final), file_stamp(stat))
    end
    local function fail(reason)
        -- The name can be changed independently of the descriptor we wrote.
        if matches_temporary(vim.uv.fs_lstat(temporary)) then
            reason = unlink_with_error(temporary, reason)
        end
        return false, reason
    end

    local closed, close_err = close_descriptor(fd, "temporary snapshot")
    if not closed then
        err = append_error(err, close_err)
    end
    if err then
        return fail(err)
    end

    -- Verify that the destination still matches the validated input before
    -- replacing it. This is not a cross-process locking protocol.
    local entry, entry_err, status = snapshot_entry(paths, parent)
    if
        (entry and not stamp_matches(previous, file_stamp(entry)))
        or (not entry and status == "missing" and previous)
    then
        return fail("session snapshot changed before replacement")
    end
    if not entry and status ~= "missing" then
        return fail(entry_err)
    end

    if not matches_temporary(vim.uv.fs_lstat(temporary)) then
        return false, "snapshot temporary file was replaced or could not be verified"
    end
    if final.size ~= #content then
        return fail("snapshot temporary file has an unexpected size")
    end

    local destination = descriptor_mode and descriptor_path(parent, SESSION_FILE) or paths.session
    local renamed, rename_err = vim.uv.fs_rename(temporary, destination)
    if not renamed then
        return fail(rename_err)
    end
    return true
end

---@param id Sess.SessionId
---@param record table
---@param create_identity? table Directory owned by an in-progress create; do not replace a snapshot.
---@return boolean, string?, boolean? committed True on a post-rename close failure.
function M.replace_snapshot(id, record, create_identity)
    local valid, validation_err = require("sess.snapshot").validate(record)
    if not valid then
        return false, validation_err
    end
    local encoded, content = pcall(vim.json.encode, record)
    if not encoded then
        return false, "failed to encode session snapshot: " .. tostring(content)
    end
    if #content > SNAPSHOT_MAX_BYTES then
        return false, "invalid session snapshot: file is too large"
    end
    -- The encoder already supplies the JSON grammar; check the byte-level
    -- constraints (notably UTF-8 filenames) without decoding the new record.
    local checked, check_err = check_snapshot_json(content)
    if not checked then
        return false, "invalid session snapshot: " .. check_err
    end

    local paths = session_paths(id)
    local parent, parent_err = open_storage_dir(paths.dir)
    if not parent then
        return false, parent_err
    end

    local err, committed = nil, false
    local parent_stat
    if create_identity then
        local stat_parent = descriptor_mode and vim.uv.fs_fstat or vim.uv.fs_lstat
        parent_stat = stat_parent(parent)
    end
    if create_identity and not matches_directory(parent_stat, create_identity) then
        err = "created session directory changed: " .. id
    else
        local current, read_err, status, previous = read_snapshot_at(paths, parent)
        if create_identity and current then
            err = "session snapshot already exists: " .. id
        elseif current or status == "missing" then
            committed, err = write_snapshot_at(paths, parent, content, previous)
        else
            err = read_err
        end
    end
    if descriptor_mode then
        local closed, close_err = close_descriptor(parent, "session directory")
        if not closed then
            return false, append_error(err, close_err), committed
        end
    end
    return committed, err
end

-- Initialization

local function close_root_descriptor()
    if root_fd then
        -- The root may be retained in either the pending queue or the bounded
        -- retained-handle collection. This owner is allowed to retry both states;
        -- ordinary callers still cannot issue a second close themselves.
        local closed, close_err = close_descriptor(root_fd, "storage directory", true)
        if not closed then
            return false, close_err
        end
        root_fd = nil
    end
    descriptor_prefix = nil
    directory_open_flags, file_open_flags = nil, nil
    descriptor_mode = false
    return true
end

local function retry_retained_descriptors()
    local errors = {}
    for fd, state in pairs(descriptor_states) do
        if state.cleanup_pending then
            local closed, close_err = close_descriptor(fd, state.label, true)
            if not closed then
                errors[#errors + 1] = close_err
            end
        end
    end
    if #errors > 0 then
        return false, table.concat(errors, "; ")
    end
    return true
end

local function establish_root_descriptor()
    local capabilities = DESCRIPTOR_FLAGS[vim.uv.os_uname().sysname]
    if not capabilities then
        directory_open_flags, file_open_flags = nil, nil
        -- Some libuv targets do not expose portable O_DIRECTORY/O_NOFOLLOW
        -- values. Keep initialization usable there, but route persistence
        -- through the bounded path fallback and document its race limitation.
        descriptor_mode = false
        return true
    end

    directory_open_flags = capabilities.directory
    file_open_flags = O_RDONLY + capabilities.no_follow + capabilities.nonblock
    -- The root descriptor is persistent rather than an operation-local handle;
    -- it still gets tracked so a failed close remains retryable, but it does
    -- not consume the transient descriptor capacity while the store is live.
    local fd, err = open_descriptor(root_path, directory_open_flags, 0, false)
    if not fd then
        return false, "failed to open storage descriptor: " .. tostring(err)
    end

    for _, prefix in ipairs({ "/proc/self/fd", "/dev/fd" }) do
        local candidate = prefix .. "/" .. tostring(fd)
        local stat = vim.uv.fs_stat(candidate)
        if stat and stat.type == "directory" then
            root_fd = fd
            descriptor_prefix = prefix
            descriptor_mode = true
            return true
        end
    end

    local closed, close_err = close_descriptor(fd, "storage directory")
    -- A descriptor namespace is not guaranteed even on a POSIX target (for
    -- example in a restricted container). Use the same bounded fallback as
    -- other platforms instead of making normal initialization unusable.
    if not closed then
        -- Keep ownership visible to close_root_descriptor so a later init can
        -- retry this failed close instead of losing the handle.
        root_fd = fd
        descriptor_mode = false
        return false, close_err
    end
    descriptor_mode = false
    return true
end

---@param path string
---@return boolean, string?
function M.init(path)
    if type(path) ~= "string" or vim.trim(path) == "" then
        return false, "storage path must be a non-empty string"
    end

    if root_fd then
        local closed, close_err = close_root_descriptor()
        if not closed then
            return false, close_err
        end
    end
    local closed, close_err = retry_retained_descriptors()
    if not closed then
        return false, close_err
    end
    descriptor_mode = false
    root_path = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
    invalidate_catalog()
    invalidate_marks()

    local ok, err = ensure_private_dir(root_path, "storage directory")
    if not ok then
        return false, err
    end

    ok, err = establish_root_descriptor()
    if not ok then
        return false, err
    end

    ok, err = ensure_private_dir(sessions_path(), "sessions directory")
    if not ok then
        local closed, close_err = close_root_descriptor()
        return false, append_error(err, closed and nil or close_err)
    end

    ok, err = ensure_private_dir(trash_path(), "trash directory")
    if not ok then
        local closed, close_err = close_root_descriptor()
        return false, append_error(err, closed and nil or close_err)
    end

    return true
end

function M.root()
    return root_path
end

local function validate_workspace(record, anchor)
    if type(record) ~= "table" or record.version ~= 1 then
        return false, "unsupported workspace record version"
    end
    if record.anchor ~= anchor then
        return false, "workspace record anchor does not match " .. tostring(anchor)
    end
    for field in pairs(record) do
        if
            field ~= "version"
            and field ~= "anchor"
            and field ~= "active_ids"
            and field ~= "current_id"
            and field ~= "previous_id"
            and field ~= "pinned"
            and field ~= "created_at"
            and field ~= "last_used_at"
        then
            return false, "invalid workspace record: unexpected field " .. tostring(field)
        end
    end
    if record.pinned ~= nil and type(record.pinned) ~= "boolean" then
        return false, "invalid workspace record: pinned must be a boolean"
    end
    for _, field in ipairs({ "created_at", "last_used_at" }) do
        local value = record[field]
        if
            value ~= nil
            and (type(value) ~= "number" or value < 0 or value >= math.huge or value % 1 ~= 0)
        then
            return false, "invalid workspace record: " .. field .. " must be a timestamp"
        end
    end
    if type(record.active_ids) ~= "table" or not vim.islist(record.active_ids) then
        return false, "invalid workspace record: active_ids must be a list"
    end
    local seen = {}
    for _, id in ipairs(record.active_ids) do
        local valid, err = validate_id(id)
        if not valid then
            return false, "invalid workspace record: " .. err
        end
        if seen[id] then
            return false, "invalid workspace record: duplicate session id " .. id
        end
        seen[id] = true
    end
    if record.current_id ~= nil then
        local valid, err = validate_id(record.current_id)
        if not valid then
            return false, "invalid workspace record: " .. err
        end
        if not seen[record.current_id] then
            return false, "invalid workspace record: current_id must be active"
        end
    end
    if record.previous_id ~= nil then
        local valid, err = validate_id(record.previous_id)
        if not valid then
            return false, "invalid workspace record: " .. err
        end
        if record.previous_id == record.current_id then
            return false, "invalid workspace record: previous_id must differ from current_id"
        end
    end
    return true
end

local function workspace_path(anchor)
    if not path_utils.is_absolute(anchor) or path_utils.identity(anchor) ~= anchor then
        return nil, "workspace anchor must be a normalized absolute directory"
    end
    return join(join(root_path, "workspaces"), vim.fn.sha256(anchor) .. ".json")
end

local function open_workspace_dir(directory, create)
    local location = descriptor_mode and descriptor_path(root_fd, "workspaces") or directory
    if not descriptor_mode then
        local trusted, err = trusted_fallback_dir(root_path, "storage directory")
        if not trusted then
            return nil, err
        end
    end
    local stat, err, code = vim.uv.fs_lstat(location)
    if not stat and code == "ENOENT" then
        if not create then
            return nil, nil
        end
        local made, make_err, make_code = vim.uv.fs_mkdir(location, 448) -- 0700
        if not made and make_code ~= "EEXIST" then
            return nil, "failed to create workspaces directory: " .. tostring(make_err)
        end
    elseif not stat then
        return nil, "failed to access workspaces directory: " .. tostring(err)
    elseif stat.type ~= "directory" then
        return nil, "untrusted workspaces directory: " .. directory
    end
    return open_storage_dir(directory)
end

local function read_workspace(path, anchor, fd)
    local content, err, code, stat = read_file(path, WORKSPACE_MAX_BYTES, fd, true)
    if not content then
        if code == "ENOENT" then
            return true
        end
        return false, "failed to read workspace record: " .. tostring(err)
    end
    local decoded, record = pcall(vim.json.decode, content)
    if not decoded or type(record) ~= "table" then
        return false, "invalid workspace JSON: " .. path
    end
    local record_path = workspace_path(record.anchor)
    if not record_path or record_path ~= path then
        return false, "workspace record anchor does not match " .. tostring(anchor or path)
    end
    local valid, validation_err = validate_workspace(record, anchor or record.anchor)
    if not valid then
        return false, validation_err
    end
    local identity = { stat.dev, stat.ino, stat.ctime.sec, stat.ctime.nsec, vim.fn.sha256(content) }
    return true, nil, record, identity
end

---@return boolean, string?, Sess.WorkspaceRecord?
function M.read_workspace(anchor)
    assert_initialized()
    local path, err = workspace_path(anchor)
    if not path then
        return false, err
    end
    local directory, directory_err = open_workspace_dir(vim.fs.dirname(path), false)
    if not directory then
        return directory_err == nil, directory_err
    end
    local fd = descriptor_mode and directory or nil
    local ok, read_err, record, identity = read_workspace(path, anchor, fd)
    if fd then
        local closed, close_err = close_descriptor(fd, "workspaces directory")
        if not closed then
            return false, append_error(read_err, close_err)
        end
    end
    return ok, read_err, record, identity
end

function M.list_workspace_entries()
    assert_initialized()
    local path = join(root_path, "workspaces")
    local directory, err = open_workspace_dir(path, false)
    local entries, diagnostics = {}, {}
    if not directory then
        return entries, err, diagnostics
    end
    local fd = descriptor_mode and directory or nil
    local scan
    scan, err = vim.uv.fs_scandir(fd and descriptor_path(fd) or path)
    if scan then
        local name, scan_err = vim.uv.fs_scandir_next(scan)
        while name do
            if #name == 69 and name:match("^[0-9a-f]+%.json$") then
                local ok, read_err, record, identity = read_workspace(join(path, name), nil, fd)
                if record then
                    entries[#entries + 1] = { record = record, identity = identity }
                elseif not ok then
                    diagnostics[#diagnostics + 1] = name .. ": " .. read_err
                end
            end
            name, scan_err = vim.uv.fs_scandir_next(scan)
        end
        err = scan_err
    else
        err = "failed to list workspaces: " .. tostring(err)
    end
    if fd then
        local closed, close_err = close_descriptor(fd, "workspaces directory")
        if not closed then
            err = append_error(err, close_err)
        end
    end
    table.sort(entries, function(a, b)
        return a.record.anchor < b.record.anchor
    end)
    return entries, err, diagnostics
end

---@return boolean, string?, string[]?, string[]?
function M.list_workspaces()
    local entries, err, diagnostics = M.list_workspace_entries()
    if err then
        return false, err, nil, diagnostics
    end
    local anchors = {}
    for _, entry in ipairs(entries) do
        local anchor = entry.record.anchor
        if vim.fn.isdirectory(anchor) == 1 then
            anchors[#anchors + 1] = anchor
        else
            diagnostics[#diagnostics + 1] = "workspace directory does not exist: " .. anchor
        end
    end
    return true, nil, anchors, diagnostics
end

local function write_workspace(path, anchor, record, fd)
    local valid, validation_err = validate_workspace(record, anchor)
    if not valid then
        return false, validation_err
    end
    local encoded, content = pcall(vim.json.encode, record)
    if not encoded then
        return false, "failed to encode workspace record: " .. tostring(content)
    end
    if #content > WORKSPACE_MAX_BYTES then
        return false, "workspace record exceeds its storage limit (1 MiB)"
    end
    return write_file_atomic(path, content, fd)
end

local function acquire_workspace_lock(location, lock_path)
    -- Use one atomic mkdir protocol even when descriptor storage is unavailable,
    -- so writers using the path fallback still contend with descriptor writers.
    -- A lock is never stolen: only the writer whose mkdir succeeded removes it.
    local made, err, code = vim.uv.fs_mkdir(location, 448) -- 0700
    if made then
        return true
    end
    if code == "EEXIST" then
        local stat, stat_err, stat_code = vim.uv.fs_lstat(location)
        if stat and stat.type ~= "directory" then
            return false, "untrusted workspace mutation lock path: " .. lock_path
        end
        if stat or stat_code == "ENOENT" then
            return false, "workspace mutation is already in progress: " .. lock_path
        end
        err = stat_err
    end
    return false, "failed to acquire workspace mutation lock: " .. tostring(err)
end

local function release_workspace_lock(location, fd)
    local err
    if not fd then
        local trusted
        trusted, err = trusted_fallback_dir(vim.fs.dirname(location), "workspaces directory")
        if not trusted then
            return "failed to release workspace mutation lock: " .. err
        end
    end
    local removed
    removed, err = vim.uv.fs_rmdir(location)
    if not removed then
        return "failed to release workspace mutation lock: " .. tostring(err)
    end
end

local function missing_workspace(skip_missing)
    if skip_missing then
        return true, nil, "saved workspace was removed; publication skipped", false
    end
    return false, "saved workspace changed or is no longer available"
end

local function mutate_workspace(anchor, create, expected, mutate, skip_missing)
    assert_initialized()
    local path, err = workspace_path(anchor)
    if not path then
        return false, err
    end
    local directory, directory_err = open_workspace_dir(vim.fs.dirname(path), create)
    if not directory then
        if directory_err then
            return false, directory_err
        end
        return missing_workspace(skip_missing)
    end
    -- Acquire, inspect, and commit through the same no-follow directory.
    -- Unusable records are never permission to replace or remove them.
    local fd = descriptor_mode and directory or nil
    local lock_path = path .. ".lock"
    local lock = fd and descriptor_path(fd, vim.fs.basename(lock_path)) or lock_path
    local ok, write_err = acquire_workspace_lock(lock, lock_path)
    local diagnostic, committed, cleanup_err
    if ok then
        local called
        called, ok, write_err, diagnostic, committed = pcall(function()
            local read, read_err, record, identity = read_workspace(path, anchor, fd)
            if not read then
                return false, read_err
            end
            if not create and not record then
                return missing_workspace(skip_missing)
            end
            if expected ~= nil and not vim.deep_equal(expected, identity) then
                return false, "saved workspace changed or is no longer available"
            end
            return mutate(path, record, fd)
        end)
        if not called then
            ok, write_err = false, tostring(ok)
        end
        cleanup_err = release_workspace_lock(lock, fd)
    end
    if fd then
        local closed, close_err = close_descriptor(fd, "workspaces directory")
        if not closed then
            cleanup_err = append_error(cleanup_err, close_err)
        end
    end
    if not ok then
        return false, append_error(write_err, cleanup_err)
    end
    return true, nil, append_error(diagnostic, cleanup_err), committed
end

---@param record Sess.WorkspaceRecord
---@param require_existing boolean? Skip publication when the saved record is absent.
---@return boolean, string?, string?, boolean? committed
function M.write_workspace(anchor, record, require_existing)
    local valid, err = validate_workspace(record, anchor)
    if not valid then
        return false, err
    end
    local skip_missing = require_existing == true
    local ok, write_err, diagnostic, committed = mutate_workspace(
        anchor,
        not skip_missing,
        nil,
        function(path, previous, fd)
            local published = vim.tbl_extend("force", {}, record)
            -- Live membership has no metadata. Keep changes from the stored record.
            if previous then
                published.pinned = previous.pinned
                published.created_at = previous.created_at
                published.last_used_at = previous.last_used_at
            else
                published.created_at = published.created_at or os.time()
                published.last_used_at = published.last_used_at or published.created_at
            end
            return write_workspace(path, anchor, published, fd)
        end,
        skip_missing
    )
    if not ok then
        return false, write_err
    end
    return true, nil, diagnostic, committed ~= false
end

function M.toggle_workspace_pin(anchor, expected)
    return mutate_workspace(anchor, false, expected, function(path, record, fd)
        record.pinned = not record.pinned
        return write_workspace(path, anchor, record, fd)
    end)
end

function M.touch_workspace(anchor, expected)
    return mutate_workspace(anchor, false, expected, function(path, record, fd)
        local now = os.time()
        if (record.last_used_at or 0) >= now then
            return true
        end
        record.last_used_at = now
        return write_workspace(path, anchor, record, fd)
    end)
end

function M.delete_workspace(anchor, expected)
    return mutate_workspace(anchor, false, expected, function(path, _, fd)
        local location = fd and descriptor_path(fd, vim.fs.basename(path)) or path
        local removed, err = vim.uv.fs_unlink(location)
        if not removed then
            return false, "failed to delete workspace: " .. tostring(err)
        end
        return true
    end)
end

-- Callers must pass a fixed root record name, not a user-supplied path.
local function write_root_record(name, record, max_size)
    local encoded, content = pcall(vim.json.encode, record)
    if not encoded then
        return false, "failed to encode " .. name .. ": " .. tostring(content)
    end
    if max_size and #content > max_size then
        return false, name .. " exceeds its storage limit"
    end
    if not descriptor_mode then
        return write_file_atomic_path(join(root_path, name), content)
    end

    -- The retained root descriptor needs no fallible post-rename close. Every
    -- failure therefore precedes publication and leaves the old record intact.
    local destination = descriptor_path(root_fd, name)
    local fd, temporary = make_temporary(descriptor_path(root_fd, "." .. name .. ".tmp-XXXXXX"))
    if not fd then
        return false, temporary
    end
    local written, write_err = write_all(fd, content)
    local synced, sync_err
    if written then
        synced, sync_err = vim.uv.fs_fsync(fd)
    end
    local closed, close_err = close_descriptor(fd, "temporary " .. name)
    if not written or not synced or not closed then
        local err = write_err or sync_err or (not synced and "failed to sync " .. name)
        err = append_error(err, closed and nil or close_err)
        return false, unlink_with_error(temporary, err)
    end
    local renamed, rename_err = vim.uv.fs_rename(temporary, destination)
    if not renamed then
        return false, unlink_with_error(temporary, rename_err)
    end
    return true
end

local function valid_sidebar_width(width)
    return width == nil or (type(width) == "number" and width > 0 and width % 1 == 0)
end

---@return { version: integer, open: boolean, width: integer? }?, string?
function M.read_sidebar_state()
    assert_initialized()
    local trusted, trust_err = trusted_dir(root_path, "storage directory")
    if not trusted then
        return nil, trust_err
    end
    local path = join(root_path, "sidebar.json")
    local stat, stat_err, code = vim.uv.fs_lstat(path)
    if not stat then
        if code == "ENOENT" then
            return nil
        end
        return nil, "failed to access sidebar state: " .. tostring(stat_err)
    end
    if stat.type ~= "file" then
        return nil, "untrusted sidebar state path (expected a regular file): " .. path
    end
    local record, read_err = read_json(path, 128)
    if not record then
        return nil, "failed to read sidebar state: " .. tostring(read_err)
    end
    if
        record.version ~= 1
        or type(record.open) ~= "boolean"
        or not valid_sidebar_width(record.width)
    then
        return nil, "invalid sidebar state in " .. path
    end
    return record
end

---@param changes { open: boolean?, width: integer? }
---@return boolean, string?
function M.write_sidebar_state(changes)
    if changes.open ~= nil and type(changes.open) ~= "boolean" then
        return false, "sidebar visibility must be a boolean"
    end
    if not valid_sidebar_width(changes.width) then
        return false, "sidebar width must be a positive integer"
    end
    local saved, err = M.read_sidebar_state()
    if err then
        return false, err
    end
    saved = saved or { version = 1, open = false }
    local updated = vim.tbl_extend("force", saved, changes)
    if vim.deep_equal(saved, updated) then
        return true
    end
    return write_root_record("sidebar.json", updated)
end

-- Marks are a separate registry: reassignment never rewrites session records.

local function validate_marks(data)
    if type(data) ~= "table" or data.version ~= 1 then
        return nil, "unsupported mark registry version"
    end
    if type(data.marks) ~= "table" then
        return nil, "mark registry must contain a marks object"
    end
    for mark_value, id in pairs(data.marks) do
        local valid, err = mark.validate(mark_value)
        if not valid then
            return nil, "invalid mark registry: " .. err
        end
        valid, err = validate_id(id)
        if not valid then
            return nil, "invalid mark registry: " .. err
        end
    end
    return data.marks
end

-- lstat keeps symlinks visible; fs_stat would follow live links and treat
-- dangling links as a missing registry.
local function validate_mark_registry_path(path)
    local stat, err, code = vim.uv.fs_lstat(path)
    if not stat then
        if code == "ENOENT" then
            return true, false, nil
        end
        return false, "failed to access mark registry: " .. tostring(err or path)
    end
    if stat.type ~= "file" then
        return false, "untrusted mark registry path (expected a regular file): " .. path
    end
    return true, true, file_stamp(stat)
end

local function same_mark_stamp(left, right)
    if not left or not right then
        return left == right
    end
    return stamp_matches(left, right)
end

function M.read_marks()
    assert_initialized()
    local trusted, trust_err = trusted_dir(root_path, "storage directory")
    if not trusted then
        return nil, trust_err
    end
    local path = join(root_path, "marks.json")
    local safe, present_or_err, stamp = validate_mark_registry_path(path)
    if not safe then
        invalidate_marks()
        return nil, present_or_err
    end
    if marks_cache and same_mark_stamp(marks_cache_stamp, stamp) then
        return vim.deepcopy(marks_cache)
    end
    if not present_or_err then
        marks_cache = {}
        marks_cache_stamp = nil
        return {}
    end
    local data, read_err = read_json(path)
    if not data then
        invalidate_marks()
        return nil, read_err
    end
    local valid, validation_err = validate_marks(data)
    if not valid then
        invalidate_marks()
        return nil, validation_err
    end
    marks_cache = vim.deepcopy(valid)
    marks_cache_stamp = stamp
    return vim.deepcopy(valid)
end

function M.write_marks(marks)
    assert_initialized()
    local trusted, trust_err = trusted_dir(root_path, "storage directory")
    if not trusted then
        return false, trust_err
    end
    local path = join(root_path, "marks.json")
    local safe, safe_err = validate_mark_registry_path(path)
    if not safe then
        return false, safe_err
    end
    local data = { version = 1, marks = marks }
    local valid, err = validate_marks(data)
    if not valid then
        return false, err
    end
    -- Encode an empty registry as an object, not a JSON array.
    if next(marks) == nil then
        data.marks = vim.empty_dict()
    end
    -- Atomic replacement may commit before reporting a descriptor cleanup
    -- failure. Invalidate before writing so every outcome rereads the current
    -- on-disk registry rather than returning a stale cached copy.
    invalidate_marks()
    return write_json(path, data)
end

-- Session discovery

---@return Sess.SessionId[], string?
function M.list()
    assert_initialized()

    local trusted, trust_err = trusted_dir(sessions_path(), "sessions directory")
    if not trusted then
        return {}, trust_err
    end

    local ok, entries = pcall(vim.fn.readdir, sessions_path())
    if not ok then
        return {}, tostring(entries)
    end

    ---@type Sess.SessionId[]
    local result = {}

    for _, name in ipairs(entries) do
        local child = join(sessions_path(), name)
        local stat = vim.uv.fs_lstat(child)
        if stat and stat.type == "directory" then
            table.insert(result, name)
        elseif stat and stat.type ~= "file" then
            return {}, "untrusted session path: " .. child
        end
    end

    table.sort(result)

    return result
end

local function read_session_metadata(id, include_stat)
    local content, err, code, stat = read_file(session_paths(id).metadata, nil, nil, include_stat)
    if not content then
        return nil, err, code
    end
    local data, decode_err = decode_json(content)
    if not data then
        return nil, decode_err, nil, stat
    end
    local metadata, validation_err = validate_metadata(data)
    return metadata, validation_err, nil, stat
end

local function rebuild_catalog(ids, diagnostics, required_id)
    local records, skipped = {}, {}
    for _, id in ipairs(ids) do
        local valid, id_err = validate_id(id)
        if not valid then
            diagnostics[#diagnostics + 1] = "failed to load session " .. id .. ": " .. id_err
            skipped[id] = false
        else
            local metadata, validation_err, code, stat = read_session_metadata(id, true)
            if not metadata and id == required_id then
                return {}, validation_err, diagnostics
            end
            if metadata then
                records[id] = catalog_record(metadata, file_stamp(stat))
            else
                diagnostics[#diagnostics + 1] = "failed to load session "
                    .. id
                    .. ": "
                    .. tostring(validation_err)
                if stat then
                    skipped[id] = file_stamp(stat)
                elseif code == "ENOENT" then
                    skipped[id] = false
                end
            end
        end
    end

    if required_id and not records[required_id] then
        return {}, "metadata file is unavailable: " .. required_id, diagnostics
    end
    local catalog_ok, catalog_err = write_catalog(records)
    if not catalog_ok then
        if required_id then
            return {}, catalog_err, diagnostics
        end
        diagnostics[#diagnostics + 1] = "failed to persist session catalog: "
            .. tostring(catalog_err)
        -- Return the usable records, but retry a transient publication failure
        -- on the next read instead of retaining the diagnostic in memory.
        return records, nil, diagnostics
    end
    catalog_cache = records
    catalog_diagnostics = diagnostics
    catalog_skipped = skipped
    return records, nil, diagnostics
end

local function catalog_matches_store(records, ids, stamps, skipped)
    local seen = {}
    for _, id in ipairs(ids) do
        local valid = validate_id(id)
        seen[id] = true
        if not valid then
            if not skipped or skipped[id] ~= false then
                return false
            end
        else
            local record = records[id]
            local stamp = stamps[id]
            if stamp == nil then
                stamp = metadata_stamp(session_paths(id).metadata)
                if stamp == nil then
                    return false
                end
                stamps[id] = stamp
            end
            if record then
                if not stamp_matches(stamp, catalog_record_stamp(record)) then
                    return false
                end
            elseif not skipped or skipped[id] == nil or not vim.deep_equal(stamp, skipped[id]) then
                return false
            end
        end
    end
    for id in pairs(skipped or {}) do
        if not seen[id] then
            return false
        end
    end
    for id in pairs(records) do
        if not seen[id] then
            return false
        end
    end
    return true
end

local function load_catalog(required_id)
    local ids, list_err = M.list()
    -- Share observations only between the two index checks in this load.
    local stamps = {}
    if catalog_cache then
        if
            not list_err
            and (not required_id or catalog_cache[required_id])
            and catalog_matches_store(catalog_cache, ids, stamps, catalog_skipped)
        then
            return catalog_cache, nil, catalog_diagnostics or {}
        end
        invalidate_catalog()
        if list_err then
            return {}, list_err, {}
        end
    end

    local path = catalog_file_path()
    local safe, present_or_err = validate_catalog_path(path)
    local initial_diagnostics = {}
    if not safe then
        initial_diagnostics[1] = "invalid session catalog: " .. tostring(present_or_err)
    elseif present_or_err then
        local data, read_err = read_json(path)
        if data and data.version == CATALOG_VERSION and type(data.sessions) == "table" then
            local valid_records = true
            for id, record in pairs(data.sessions) do
                local valid_id = validate_id(id)
                if
                    not valid_id
                    or type(record) ~= "table"
                    or type(record.metadata) ~= "table"
                    or not validate_metadata(record.metadata)
                    or type(record.size) ~= "number"
                    or type(record.mtime_sec) ~= "number"
                    or (record.mtime_nsec ~= nil and type(record.mtime_nsec) ~= "number")
                    or (record.dev ~= nil and type(record.dev) ~= "number")
                    or (record.ino ~= nil and type(record.ino) ~= "number")
                    or (record.ctime_sec ~= nil and type(record.ctime_sec) ~= "number")
                    or (record.ctime_nsec ~= nil and type(record.ctime_nsec) ~= "number")
                then
                    valid_records = false
                    break
                end
            end
            if valid_records then
                if
                    not list_err
                    and (not required_id or data.sessions[required_id])
                    and catalog_matches_store(data.sessions, ids, stamps)
                then
                    catalog_cache = data.sessions
                    catalog_diagnostics = {}
                    return catalog_cache, nil, catalog_diagnostics
                end
                if list_err then
                    return {}, list_err, {}
                end
            else
                initial_diagnostics[1] = "invalid session catalog: invalid records"
            end
        else
            initial_diagnostics[1] = "invalid session catalog: "
                .. tostring(read_err or "unsupported format")
        end
    end

    if list_err then
        return {}, list_err, initial_diagnostics
    end
    return rebuild_catalog(ids, initial_diagnostics, required_id)
end

---@return table<string, Sess.SessionMetadata>?, string?, string[]
function M.list_metadata()
    assert_initialized()
    local records, err, diagnostics = load_catalog()
    if err then
        return {}, err, diagnostics
    end
    local result = {}
    for id, record in pairs(records) do
        result[id] = vim.deepcopy(record.metadata)
    end
    return result, nil, vim.deepcopy(diagnostics or {})
end

---@param id Sess.SessionId
---@return boolean, string?
function M.exists(id)
    local trusted, trust_err = trusted_dir(sessions_path(), "sessions directory")
    if not trusted then
        return false, trust_err
    end

    local stat, err, code = vim.uv.fs_lstat(session_paths(id).dir)
    if not stat then
        if code == "ENOENT" then
            return false
        end

        return false, err
    end

    if stat.type ~= "directory" then
        return false, "session path is not a directory: " .. id
    end

    return true
end

-- Deleted session discovery and restoration

---@param key string
---@return Sess.SessionId?, Sess.Timestamp?, string?
local function parse_trash_key(key)
    -- The id is deliberately captured greedily so ids containing '-' remain
    -- compatible with the historical <id>-<time>-<counter> layout.
    local id, timestamp = key:match("^(.+)%-(%d+)%-%d+$")
    if not id then
        return nil, nil, "unsupported trash entry name: " .. key
    end

    local valid, err = validate_id(id)
    if not valid then
        return nil, nil, err
    end

    local deleted_at = tonumber(timestamp)
    if not deleted_at or deleted_at < 0 or deleted_at ~= math.floor(deleted_at) then
        return nil, nil, "invalid trash deletion timestamp: " .. timestamp
    end

    -- Reject timestamps that the UI cannot format instead of allowing a
    -- malformed trash directory to crash the deleted-session picker.
    local date_ok, date = pcall(os.date, "*t", deleted_at)
    if not date_ok or type(date) ~= "table" then
        return nil, nil, "invalid trash deletion timestamp: " .. timestamp
    end

    return id, deleted_at, nil
end

local function inspect_trash_record(path, parent, entry_stat)
    if descriptor_mode and not matches_directory(vim.uv.fs_fstat(parent), entry_stat) then
        return nil, "trash entry changed while opening: " .. path
    end

    local metadata, err = read_json(join(path, METADATA_FILE), nil, parent)
    if not metadata then
        return nil, err
    end
    local valid_metadata, validation_err = validate_metadata(metadata)
    if not valid_metadata then
        return nil, validation_err
    end

    local record, snapshot_err, _, stamp =
        read_snapshot_at({ session = join(path, SESSION_FILE) }, parent)
    if not record then
        return nil, snapshot_err
    end
    return valid_metadata, nil, stamp
end

---@param key string
---@return Sess.TrashEntry?, string?, uv.fs_stat.result?
local function read_trash_entry(key)
    local path, path_err = trash_entry_path(key)
    if not path then
        return nil, path_err
    end

    local id, deleted_at, parse_err = parse_trash_key(key)
    if not id then
        return nil, parse_err
    end

    local entry_stat = vim.uv.fs_lstat(path)
    if not entry_stat then
        return nil, "trash entry does not exist: " .. key
    end
    if entry_stat.type ~= "directory" then
        return nil, "untrusted trash entry path: " .. key
    end

    local parent, parent_err = open_storage_dir(path)
    if not parent then
        return nil, parent_err
    end
    local metadata, err, stamp = inspect_trash_record(path, parent, entry_stat)
    if descriptor_mode then
        local closed, close_err = close_descriptor(parent, "trash entry directory")
        if not closed then
            return nil, append_error(err, close_err)
        end
    end
    if not metadata then
        return nil, err
    end

    return {
        key = key,
        id = id,
        metadata = metadata,
        deleted_at = deleted_at,
        identity = {
            entry_stat.dev,
            entry_stat.ino,
            entry_stat.ctime.sec,
            entry_stat.ctime.nsec,
            stamp,
        },
    },
        nil,
        entry_stat
end

---@return Sess.TrashEntry[], string?, string[]
function M.list_trash()
    assert_initialized()

    local trusted, trust_err = trusted_dir(trash_path(), "trash directory")
    if not trusted then
        return {}, trust_err, {}
    end

    local ok, names = pcall(vim.fn.readdir, trash_path())
    if not ok then
        return {}, tostring(names), {}
    end

    local entries, diagnostics = {}, {}
    for _, key in ipairs(names) do
        local entry_path = join(trash_path(), key)
        local stat = vim.uv.fs_lstat(entry_path)
        if stat and stat.type == "directory" then
            local entry, err = read_trash_entry(key)
            if entry then
                table.insert(entries, entry)
            else
                table.insert(diagnostics, "skipping trash entry " .. key .. ": " .. tostring(err))
            end
        elseif stat then
            table.insert(diagnostics, "skipping trash entry " .. key .. ": untrusted path")
        end
    end

    table.sort(entries, function(a, b)
        return a.deleted_at > b.deleted_at or (a.deleted_at == b.deleted_at and a.key < b.key)
    end)

    return entries, nil, diagnostics
end

---@param key string
---@return Sess.TrashEntry?, string?
function M.read_trash(key)
    assert_initialized()
    local trusted, trust_err = trusted_dir(trash_path(), "trash directory")
    if not trusted then
        return nil, trust_err
    end
    local entry, err = read_trash_entry(key)
    return entry, err
end

---@param key string
---@param expected Sess.TrashEntry?
---@return boolean, string?, Sess.TrashEntry?
function M.restore(key, expected)
    assert_initialized()

    local trusted, trust_err = trusted_dir(trash_path(), "trash directory")
    if not trusted then
        return false, trust_err
    end
    trusted, trust_err = trusted_dir(sessions_path(), "sessions directory")
    if not trusted then
        return false, trust_err
    end

    local entry, err = M.read_trash(key)
    if not entry then
        return false, err
    end
    if expected and not vim.deep_equal(entry, expected) then
        return false, "deleted session changed during restore: " .. tostring(key)
    end
    local existing, existing_err = M.exists(entry.id)
    if existing then
        return false, "destination session already exists: " .. entry.id
    end
    if existing_err then
        return false, existing_err
    end

    local source = trash_entry_path(key)
    local destination = session_paths(entry.id).dir
    local destination_stat = vim.uv.fs_lstat(destination)
    if destination_stat then
        return false, "untrusted destination session path: " .. destination
    end
    local ok, rename_err = vim.uv.fs_rename(source, destination)
    if not ok then
        return false, rename_err
    end

    invalidate_catalog()
    return true, nil, entry
end

-- Session creation / deletion

-- Reserve the catalog while checking uniqueness and creating a new record. The
-- lock has an owner record so a process killed after mkdir can be recovered,
-- while a live owner is never stolen.
local held_create_lock
local LOCK_STALE_AFTER = 60

local agent_recovery_file = "agent-recovery.json"
local agent_recovery_limit = 8 * 1024 * 1024
local session_recovery_token_file = "recovery-token"
local session_recovery_token_bytes = 16

function M.read_agent_recovery()
    assert_initialized()
    local trusted, err = trusted_dir(root_path, "storage directory")
    if not trusted then
        return nil, err
    end
    local path = join(root_path, agent_recovery_file)
    local stat, stat_err, code = vim.uv.fs_lstat(path)
    if not stat then
        if code == "ENOENT" then
            return nil, nil
        end
        return nil, stat_err
    end
    if stat.type ~= "file" then
        return nil, "untrusted agent recovery record path: " .. path
    end
    return read_json(path, agent_recovery_limit)
end

function M.write_agent_recovery(record)
    if not held_create_lock then
        return false, "agent recovery writes require the catalog lock"
    end
    if not descriptor_mode then
        return false, "agent recovery requires a local descriptor-backed store"
    end
    local written, err = write_root_record(agent_recovery_file, record, agent_recovery_limit)
    if not written then
        return false, err
    end
    local synced, sync_err = vim.uv.fs_fsync(root_fd)
    if not synced then
        return false,
            "agent recovery record published but directory sync failed: " .. tostring(sync_err)
    end
    return true
end

local function lock_owner_path(lock_path)
    return join(lock_path, "owner.json")
end

local function owner_is_live(owner)
    if type(owner) ~= "table" or type(owner.pid) ~= "number" or owner.pid < 1 then
        return false
    end
    if owner.pid == vim.uv.getpid() then
        return true
    end
    local result, kill_err = vim.uv.kill(owner.pid, 0)
    -- libuv bindings have returned either 0 or true for a successful signal
    -- probe. ESRCH proves that the process is gone; permission and other
    -- errors are deliberately treated as live/unknown so a foreign owner is
    -- never stolen merely because it cannot be inspected.
    if result == 0 or result == true then
        return true
    end
    return not tostring(kill_err or ""):match("ESRCH")
end

local function lock_is_old(stat)
    return stat
        and stat.mtime
        and type(stat.mtime.sec) == "number"
        and os.time() - stat.mtime.sec >= LOCK_STALE_AFTER
end

local function remove_stale_lock(lock_path, stat)
    local owner_path = lock_owner_path(lock_path)
    local owner_stat = vim.uv.fs_lstat(owner_path)
    local owner
    local owner_err
    if owner_stat then
        owner, owner_err = read_json(owner_path)
        if owner and owner_is_live(owner) then
            return false, "session creation is already in progress"
        end
        if not owner and not lock_is_old(stat) then
            -- Never steal a fresh lock whose owner cannot be verified. This
            -- covers a live process killed or paused before its owner record
            -- was published; recovery becomes possible after the stale age.
            return false, "session creation lock owner cannot be verified: " .. tostring(owner_err)
        end

        local removed, remove_err = vim.uv.fs_unlink(owner_path)
        if not removed then
            return false,
                "failed to remove stale session creation lock owner: " .. tostring(remove_err)
        end
    elseif not lock_is_old(stat) then
        -- The lock directory is published only after its owner record is
        -- written. A missing owner on a fresh lock is therefore an in-flight
        -- publication, not permission to steal the lock.
        return false, "session creation lock owner is not yet published"
    end

    local removed, remove_err = vim.uv.fs_rmdir(lock_path)
    if not removed then
        return false, "failed to remove stale session creation lock: " .. tostring(remove_err)
    end
    return true
end

local function acquire_create_lock()
    local lock_path = join(root_path, ".create.lock")
    for _ = 1, 3 do
        local stat = vim.uv.fs_lstat(lock_path)
        if not stat then
            local token = tostring(vim.uv.hrtime()) .. "-" .. tostring(math.random())
            local owner = { pid = vim.uv.getpid(), token = token, created_at = os.time() }
            local made, make_err = vim.uv.fs_mkdir(lock_path, 448)
            if made then
                local wrote, write_err = write_json(lock_owner_path(lock_path), owner)
                if wrote then
                    held_create_lock = owner
                    return true, lock_path
                end

                -- mkdir is the ownership reservation. If publishing metadata
                -- fails, remove it only while it is still empty/owned; any
                -- cleanup failure remains safely recoverable through stale
                -- owner handling rather than being silently ignored.
                local removed, remove_err = vim.uv.fs_unlink(lock_owner_path(lock_path))
                local removed_dir, remove_dir_err = vim.uv.fs_rmdir(lock_path)
                local cleanup = ""
                if not removed and vim.uv.fs_lstat(lock_owner_path(lock_path)) then
                    cleanup = cleanup .. "; failed to clean lock owner: " .. tostring(remove_err)
                end
                if not removed_dir then
                    cleanup = cleanup
                        .. "; failed to clean lock directory: "
                        .. tostring(remove_dir_err)
                end
                return false,
                    "failed to publish session creation lock owner: "
                        .. tostring(write_err)
                        .. cleanup
            end
            stat = vim.uv.fs_lstat(lock_path)
            if not stat then
                return false, "failed to create session creation lock: " .. tostring(make_err)
            end
        end

        if stat.type ~= "directory" then
            return false, "untrusted session creation lock path"
        end
        local recovered, recover_err = remove_stale_lock(lock_path, stat)
        if not recovered then
            return false, recover_err
        end
    end
    return false, "session creation lock changed while recovering"
end

local function release_create_lock(lock_path)
    local owner_path = lock_owner_path(lock_path)
    local owner = read_json(owner_path)
    if not owner or not held_create_lock or owner.token ~= held_create_lock.token then
        return false, "session creation lock owner changed"
    end

    local removed, remove_err = vim.uv.fs_unlink(owner_path)
    if not removed then
        local marker, marker_err = write_json(owner_path, {
            released = true,
            token = held_create_lock.token,
            released_at = os.time(),
        })
        local diagnostic = tostring(remove_err)
        if not marker then
            diagnostic = diagnostic
                .. "; failed to publish release marker: "
                .. tostring(marker_err)
        end
        return false, diagnostic
    end

    local released, release_err = vim.uv.fs_rmdir(lock_path)
    if released then
        held_create_lock = nil
        return true
    end

    -- The owner was removed, but a failed rmdir can leave the lock wedged.
    -- Publish a completion tombstone so a later owner can safely recover it.
    local marker, marker_err = write_json(owner_path, {
        released = true,
        token = held_create_lock.token,
        released_at = os.time(),
    })
    local diagnostic = tostring(release_err)
    if not marker then
        diagnostic = diagnostic .. "; failed to publish release marker: " .. tostring(marker_err)
    end
    return false, diagnostic
end

function M.with_create_lock(callback)
    assert_initialized()

    local trusted, trust_err = trusted_dir(root_path, "storage directory")
    if not trusted then
        return false, trust_err
    end

    local acquired, acquire_err = acquire_create_lock()
    -- Detached terminal reporters also take this lock. Allow brief contention
    -- without running editor callbacks or waiting on a lock we already hold.
    for _ = 1, 2 do
        local contended = acquire_err == "session creation is already in progress"
            or acquire_err == "session creation lock owner is not yet published"
        if acquired or held_create_lock or not contended then
            break
        end
        vim.uv.sleep(25)
        acquired, acquire_err = acquire_create_lock()
    end
    if not acquired then
        return false, "session creation is already in progress: " .. tostring(acquire_err)
    end

    local called, first, second, third, fourth = pcall(callback)
    local released, release_err = release_create_lock(acquire_err)
    held_create_lock = nil
    if not released then
        local cleanup = "failed to release session creation lock: " .. tostring(release_err)
        if not called then
            return false, append_error(tostring(first), cleanup)
        end
        if not first then
            -- Failed callbacks expose their primary error in the second slot;
            -- callers do not inspect success-only cleanup diagnostics then.
            return first, append_error(second, cleanup), third, fourth
        end
        -- A committed record/result must not be discarded merely because
        -- cleanup failed. Preserve every callback return value and expose the
        -- cleanup warning in the diagnostics slot.
        return first, second, third, cleanup
    end

    if not called then
        return false, tostring(first)
    end

    return first, second, third, fourth
end

local function read_or_ensure_recovery_token(path, parent, ensure)
    local hex_length = 2 * session_recovery_token_bytes
    local token, err, code, stat = read_file(path, hex_length, parent, true)
    if token then
        if #token ~= hex_length or not token:match("^[0-9a-f]+$") or stat.mode % 64 ~= 0 then
            return nil, "invalid or non-private session recovery token: " .. path
        end
    elseif code ~= "ENOENT" then
        return nil, err
    elseif ensure then
        local random, random_err = vim.uv.random(session_recovery_token_bytes)
        if not random then
            return nil, "failed to generate session recovery token: " .. tostring(random_err)
        end
        token = random:gsub(".", function(byte)
            return ("%02x"):format(byte:byte())
        end)
        local written, write_err = write_file_atomic(path, token, parent)
        if not written then
            return nil, write_err
        end
    end
    if ensure then
        -- Retry the directory sync even for an existing token: a prior write
        -- might have published the file but failed to make the rename durable.
        local synced, sync_err = vim.uv.fs_fsync(parent)
        if not synced then
            return nil, "failed to sync session recovery token directory: " .. tostring(sync_err)
        end
    end
    return token
end

---Read a session's incarnation token, or provision it under the create lock.
---Only a missing token in an existing session returns nil without an error.
---@param id Sess.SessionId
---@param ensure boolean?
---@return string?, string?
function M.session_recovery_token(id, ensure)
    local valid, err = validate_id(id)
    if not valid then
        return nil, err
    end
    local paths = session_paths(id)
    if ensure and not descriptor_mode then
        return nil, "session recovery token writes require a local descriptor-backed store"
    end
    if ensure and not held_create_lock then
        local token, lock_err, _, diagnostic = M.with_create_lock(function()
            return M.session_recovery_token(id, true)
        end)
        if diagnostic then
            return nil, diagnostic
        end
        return token or nil, lock_err
    end

    local parent, parent_err, code = open_storage_dir(paths.dir)
    if not parent then
        return nil, code == "ENOENT" and ("session does not exist: " .. id) or parent_err
    end
    local token, token_err =
        read_or_ensure_recovery_token(join(paths.dir, session_recovery_token_file), parent, ensure)
    if descriptor_mode then
        local closed, close_err = close_descriptor(parent, "session directory")
        if not closed then
            return nil, append_error(token_err, close_err)
        end
    end
    return token, token_err
end

-- Use the same lock as soft deletion and restoration. Only validated trash
-- records are eligible; unknown or corrupt files are not aged out.
---@param retention_days integer|false Validated setup option.
---@return boolean, string?, integer, string[]
function M.cleanup_trash(retention_days)
    if retention_days == false then
        return true, nil, 0, {}
    end
    local cutoff = os.time() - retention_days * 86400
    local removed, diagnostics = 0, {}
    local ok, err, _, lock_diagnostic = M.with_create_lock(function()
        local entries, scan_err, issues = M.list_trash()
        diagnostics = issues
        if scan_err then
            return false, scan_err
        end
        -- list_trash sorts newest first.
        local oldest = entries[#entries]
        if not oldest or oldest.deleted_at > cutoff then
            return true
        end

        local parent, parent_err = open_storage_dir(trash_path())
        if not parent then
            return false, parent_err
        end
        local directory = descriptor_mode and descriptor_path(parent) or parent
        local called, purge_err = pcall(function()
            for _, entry in ipairs(entries) do
                if entry.deleted_at <= cutoff then
                    local fresh, read_err, entry_stat = read_trash_entry(entry.key)
                    local path = join(directory, entry.key)
                    local path_stat = vim.uv.fs_lstat(path)
                    if
                        not entry_stat
                        or not vim.deep_equal(fresh, entry)
                        or not path_stat
                        or path_stat.type ~= "directory"
                        or path_stat.dev ~= entry_stat.dev
                        or path_stat.ino ~= entry_stat.ino
                    then
                        diagnostics[#diagnostics + 1] = "skipping trash entry "
                            .. entry.key
                            .. ": "
                            .. (read_err or "entry changed during cleanup")
                    elseif vim.fn.delete(path, "rf") ~= 0 then
                        return "failed to permanently delete trash entry: " .. entry.key
                    else
                        removed = removed + 1
                    end
                end
            end
        end)
        if descriptor_mode then
            local closed, close_err = close_descriptor(parent, "trash directory")
            if not closed then
                purge_err = append_error(purge_err, close_err)
            end
        end
        if not called or purge_err then
            return false, purge_err
        end
        return true
    end)
    if lock_diagnostic then
        diagnostics[#diagnostics + 1] = lock_diagnostic
    end
    return ok, err, removed, diagnostics
end

---@param id Sess.SessionId
---@return boolean, string?
function M.create(id)
    assert_initialized()

    local trusted, trust_err = trusted_dir(sessions_path(), "sessions directory")
    if not trusted then
        return false, trust_err
    end

    local existing, existing_err = M.exists(id)
    if existing then
        return false, "session already exists: " .. id
    end
    if existing_err then
        return false, existing_err
    end

    local paths = session_paths(id)

    local ok = vim.uv.fs_mkdir(paths.dir, 448) -- 0700

    if not ok then
        -- fs_mkdir can fail if the parent disappeared etc.
        return false, "failed to create session directory: " .. paths.dir
    end

    invalidate_catalog()
    return true
end

function M.session_identity(id)
    local exists, err = M.exists(id)
    if not exists then
        return nil, err or ("session does not exist: " .. id)
    end
    local info, stat_err = vim.uv.fs_lstat(session_paths(id).dir)
    if not info or info.type ~= "directory" then
        return nil, stat_err or ("untrusted session path: " .. id)
    end
    return { dev = info.dev, ino = info.ino }
end

function M.check_delete(id, hard)
    assert_initialized()

    local trusted, trust_err = trusted_dir(sessions_path(), "sessions directory")
    if not trusted then
        return false, trust_err
    end
    if not hard then
        trusted, trust_err = trusted_dir(trash_path(), "trash directory")
        if not trusted then
            return false, trust_err
        end
    end

    local exists, exists_err = M.exists(id)
    if not exists then
        return false, exists_err or ("session does not exist: " .. id)
    end
    if not hard then
        local writable, access_err = vim.uv.fs_access(trash_path(), "wx")
        if not writable then
            return false, access_err
        end
    end
    return true
end

---@param id Sess.SessionId
---@param hard boolean?
---@return boolean, string?
function M.delete(id, hard)
    local ready, err = M.check_delete(id, hard)
    if not ready then
        return false, err
    end
    local paths = session_paths(id)

    if hard then
        local session_stat = vim.uv.fs_lstat(paths.dir)
        if not session_stat or session_stat.type ~= "directory" then
            return false, "untrusted session path: " .. paths.dir
        end
        if vim.fn.delete(paths.dir, "rf") ~= 0 then
            return false, "failed to permanently delete session: " .. id
        end

        invalidate_catalog()
        return true
    end

    -- Move the entire session into trash. Avoid replacing a pre-existing entry
    -- if a clock or test double returns the same timestamp twice.
    local timestamp = tostring(os.time())
    local counter = vim.uv.hrtime()
    local destination =
        join(trash_path(), id .. "-" .. timestamp .. "-" .. string.format("%.0f", counter))
    while vim.uv.fs_lstat(destination) do
        counter = counter + 1
        destination =
            join(trash_path(), id .. "-" .. timestamp .. "-" .. string.format("%.0f", counter))
    end

    local ok, err = vim.uv.fs_rename(paths.dir, destination)

    if not ok then
        return false, err
    end

    invalidate_catalog()
    return true
end

---@param old_id Sess.SessionId
---@param new_id Sess.SessionId
---@return boolean, string?
function M.rename(old_id, new_id)
    assert_initialized()

    local trusted, trust_err = trusted_dir(sessions_path(), "sessions directory")
    if not trusted then
        return false, trust_err
    end

    local valid, err = validate_id(new_id)
    if not valid then
        return false, err
    end

    local old_exists, old_err = M.exists(old_id)
    if not old_exists then
        return false, old_err or ("session does not exist: " .. old_id)
    end

    local new_exists, new_err = M.exists(new_id)
    if new_exists then
        return false, "destination session already exists: " .. new_id
    end
    if new_err then
        return false, new_err
    end

    local old_path = session_paths(old_id).dir
    local new_path = session_paths(new_id).dir

    local ok, rename_err = vim.uv.fs_rename(old_path, new_path)

    if not ok then
        return false, rename_err
    end

    invalidate_catalog()
    return true
end

-- Metadata

local function valid_git_count(value)
    return type(value) == "number" and value >= 0 and value % 1 == 0
end

local function valid_git_status(record)
    return record.version == 1
        and type(record.cwd) == "string"
        and type(record.branch) == "string"
        and #record.branch > 0
        and #record.branch <= 4096
        and not record.branch:find("%c")
        and (record.ahead == nil or valid_git_count(record.ahead))
        and valid_git_count(record.staged)
        and valid_git_count(record.unstaged)
        and valid_git_count(record.untracked)
end

function M.read_git_status(id, cwd)
    local valid, err = validate_id(id)
    if not valid then
        return nil, err
    end
    local exists, exists_err = M.exists(id)
    if not exists then
        return nil, exists_err
    end
    local path = session_paths(id).git_status
    local stat, stat_err, code = vim.uv.fs_lstat(path)
    if not stat then
        return nil, code ~= "ENOENT" and stat_err or nil
    end
    if stat.type ~= "file" then
        return nil, "untrusted Git status path for session " .. id
    end
    local record, read_err = read_json(path, 16384)
    if not record then
        return nil, read_err
    end
    if not valid_git_status(record) then
        return nil, "invalid saved Git status for session " .. id
    end
    return record.cwd == cwd and record or nil
end

function M.write_git_status(id, cwd, identity, status)
    local record = vim.tbl_extend("force", status, { version = 1, cwd = cwd })
    if not valid_git_status(record) then
        return false, "invalid Git status for session " .. id
    end
    local written, err, _, lock_diagnostic = M.with_create_lock(function()
        local live, identity_err = M.session_identity(id)
        if not live then
            return false, identity_err
        end
        if not vim.deep_equal(live, identity) then
            return false, "session changed during Git status check: " .. id
        end
        local metadata, metadata_err = M.read_metadata(id)
        if not metadata then
            return false, metadata_err
        end
        if metadata.cwd ~= cwd then
            return false, "working directory changed for session " .. id
        end
        local saved, read_err = M.read_git_status(id, cwd)
        if read_err then
            return false, read_err
        end
        if vim.deep_equal(saved, record) then
            return true
        end
        return write_json(session_paths(id).git_status, record)
    end)
    return written, err or lock_diagnostic, written and record or nil
end

---@param id Sess.SessionId
---@return Sess.SessionMetadata?, string?
function M.read_metadata(id)
    local exists, exists_err = M.exists(id)
    if not exists then
        return nil, exists_err or ("session does not exist: " .. id)
    end

    local metadata, err = read_session_metadata(id)
    return metadata, err
end

---@param id Sess.SessionId
---@param metadata Sess.SessionMetadata
---@return boolean, string?, boolean? committed_on_failure
function M.write_metadata(id, metadata)
    if not M.exists(id) then
        return false, "session does not exist: " .. id
    end

    if type(metadata) ~= "table" then
        return false, "session metadata must be a table"
    end

    local copied, copied_metadata = pcall(vim.deepcopy, metadata)
    if not copied then
        return false, "failed to copy session metadata: " .. tostring(copied_metadata)
    end

    if copied_metadata.version == nil then
        copied_metadata.version = consts.get_version()
    end

    local validated_metadata, validation_err = validate_metadata(copied_metadata)
    if not validated_metadata then
        return false, validation_err
    end

    local written, write_err, committed = write_json(session_paths(id).metadata, validated_metadata)
    if not written then
        invalidate_catalog()
        return false, write_err, committed
    end
    -- Index the current on-disk bytes, which a competing writer may have replaced.
    local _, index_err = load_catalog(id)
    if index_err then
        invalidate_catalog()
        return false, index_err, true
    end
    return true
end

-- Never unlink entries of a failed create. rmdir checks emptiness atomically.
local function cleanup_created_directory(id, identity)
    local parent, parent_err = open_storage_dir(sessions_path())
    if not parent then
        return false, parent_err
    end

    local dir = descriptor_mode and descriptor_path(parent, id) or session_paths(id).dir
    local stat, err = vim.uv.fs_lstat(dir)
    local removed
    if matches_directory(stat, identity) then
        removed, err = vim.uv.fs_rmdir(dir)
    else
        err = err or ("created session directory changed: " .. id)
    end
    if descriptor_mode then
        local closed, close_err = close_descriptor(parent, "sessions directory")
        if not closed then
            err = append_error(err, close_err)
        end
    end
    invalidate_catalog()
    return not not removed and not err, err
end

---@param id Sess.SessionId
---@param metadata Sess.SessionMetadata
---@param initial_snapshot? table
---@return boolean, string?
function M.create_with_metadata(id, metadata, initial_snapshot)
    local ok, err = M.create(id)

    if not ok then
        return false, err
    end

    local identity, identity_err = M.session_identity(id)
    if not identity then
        return false, identity_err
    end
    local function fail(reason)
        local removed, cleanup_err = cleanup_created_directory(id, identity)
        if not removed then
            reason = append_error(
                reason,
                "failed to clean up created session: " .. tostring(cleanup_err)
            )
        end
        return false, reason
    end

    if initial_snapshot then
        local called, written, write_err = pcall(M.replace_snapshot, id, initial_snapshot, identity)
        if not called or not written then
            return fail(called and write_err or written)
        end
        local paths = session_paths(id)
        if not matches_directory(vim.uv.fs_lstat(paths.dir), identity) then
            return false, "created session directory changed: " .. id
        end
        if metadata_stamp(paths.metadata) ~= false then
            return false,
                "created session metadata already exists or could not be inspected: " .. id
        end
    end

    -- Metadata is the catalog publication step. Snapshot failure cannot leave
    -- a published session behind, and failures never remove a nonempty directory.
    local committed
    ok, err, committed = M.write_metadata(id, metadata)
    if not ok and not committed then
        return fail(err)
    end
    return ok, err
end

-- Get session path

---@param id Sess.SessionId
---@return string?, string?
function M.get_session_path(id)
    if not M.exists(id) then
        return nil, "session does not exist: " .. id
    end

    return session_paths(id).session
end

local snapshot_reuse_key = {}

---@param id Sess.SessionId
---@param reuse? table Private scratch slot for one load, before exposing or mutating the returned record.
---@return table?, string?, Sess.SnapshotStatus?
function M.read_session(id, reuse)
    reuse = type(reuse) == "table" and reuse or nil
    local candidate
    if reuse then
        local cached = rawget(reuse, snapshot_reuse_key)
        rawset(reuse, snapshot_reuse_key, nil)
        if cached and cached.id == id then
            candidate = cached
        end
    end

    local paths = session_paths(id)
    local parent, parent_err, code = open_storage_dir(paths.dir)
    if not parent then
        if code == "ENOENT" then
            return nil, "missing session snapshot: " .. paths.session, "unavailable"
        end
        return nil, "unreadable session snapshot: " .. tostring(parent_err), "unavailable"
    end

    local record, err, status, stamp, content = read_snapshot_at(paths, parent, candidate)
    if descriptor_mode then
        local closed, close_err = close_descriptor(parent, "session directory")
        if not closed then
            return nil, append_error(err, close_err), "unavailable"
        end
    end
    if reuse and record then
        -- Retain at most one candidate, bounded by the snapshot read/schema limits.
        rawset(
            reuse,
            snapshot_reuse_key,
            { id = id, bytes = content, stamp = stamp, record = record }
        )
    end
    if status == "missing" then
        status = "unavailable"
    end
    return record, err, status
end

---@param id Sess.SessionId
---@return boolean, string?, Sess.SnapshotStatus?
function M.validate_snapshot(id)
    local record, err, status = M.read_session(id)
    return record ~= nil, err, status
end

---@param id Sess.SessionId
---@return Sess.SnapshotStatus, string?
function M.inspect_snapshot(id)
    local record, err, status = M.read_session(id)
    return record and "available" or status, err
end

-- Validate IDs before any path construction, even on less common entry points.
M.validate_id = validate_id

for _, name in ipairs({
    "exists",
    "create",
    "replace_snapshot",
    "delete",
    "rename",
    "read_metadata",
    "write_metadata",
    "create_with_metadata",
    "get_session_path",
    "read_session",
}) do
    local operation = M[name]
    M[name] = function(id, ...)
        local valid, err = validate_id(id)
        if not valid then
            if name == "read_session" then
                return nil, err, "unavailable"
            end
            if name == "read_metadata" or name == "get_session_path" then
                return nil, err
            end

            return false, err
        end

        return operation(id, ...)
    end
end

return M
