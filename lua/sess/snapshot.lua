-- Portable projection of an editor capture. Only this module translates
-- between persisted references and Neovim buffer identities.
local M = {}
local buffer = require("sess.buffer")
local path = require("sess.path")
local terminals = require("sess.terminal.views")

local version = 1
local max_tabs, max_windows, max_buffers, max_depth = 128, 1024, 4096, 32
local view_keys =
    { "lnum", "col", "coladd", "curswant", "topline", "topfill", "leftcol", "skipcol" }
local view_fields = {}
for _, key in ipairs(view_keys) do
    view_fields[key] = true
end

local record_fields = { version = true, cwd = true, tabs = true, buffers = true, selected = true }
local tab_fields = { cwd = true, name = true, windows = true, layout = true, selected = true }
local window_fields = { cwd = true, buffer = true, view = true }
local buffer_fields = {
    file = { kind = true, path = true, listed = true },
    empty = { kind = true, listed = true },
    terminal = { kind = true, id = true, listed = true },
}

local function has_only(value, fields)
    if type(value) ~= "table" or not fields then
        return false
    end
    for key in pairs(value) do
        if not fields[key] then
            return false
        end
    end
    return true
end

local function text(value, limit)
    return type(value) == "string" and #value <= limit and not value:find("\0", 1, true)
end

local function absolute(value)
    return text(value, 4096) and path.is_absolute(value)
end

local function integer(value, min, max)
    return type(value) == "number" and value >= min and value <= max and value % 1 == 0
end

local function array(value, min, max)
    return type(value) == "table" and vim.islist(value) and #value >= min and #value <= max
end

local function validate_tree(node, windows, seen, depth)
    if depth > max_depth or not array(node, 2, 3) then
        return false
    end
    local kind = node[1]
    if kind == "leaf" then
        local index = node[2]
        if #node ~= 2 or not integer(index, 1, windows) or seen[index] then
            return false
        end
        seen[index] = true
        return true
    end
    local children, weights = node[2], node[3]
    if
        (kind ~= "row" and kind ~= "col")
        or not array(children, 2, windows)
        or not array(weights, #children, #children)
    then
        return false
    end
    for i, child in ipairs(children) do
        if
            not integer(weights[i], 1, 100000) or not validate_tree(child, windows, seen, depth + 1)
        then
            return false
        end
    end
    return true
end

local function invalid(detail)
    return false, "invalid session snapshot: " .. detail, "invalid"
end

function M.validate(record)
    if type(record) ~= "table" or not integer(record.version, 1, 2147483647) then
        return invalid("missing or invalid version")
    end
    if record.version ~= version then
        return false, "unsupported session snapshot version " .. record.version, "unsupported"
    end
    if
        not has_only(record, record_fields)
        or not absolute(record.cwd)
        or not array(record.buffers, 1, max_buffers)
        or not array(record.tabs, 1, max_tabs)
        or not integer(record.selected, 1, #record.tabs)
    then
        return invalid("working directory, buffer table or tab selection")
    end
    local files, managed = {}, {}
    for i, buffer in ipairs(record.buffers) do
        if
            type(buffer) ~= "table"
            or not has_only(buffer, buffer_fields[buffer.kind])
            or type(buffer.listed) ~= "boolean"
        then
            return invalid("buffer " .. i)
        end
        if buffer.kind == "file" then
            local normalized = absolute(buffer.path) and path.normalize_absolute(buffer.path)
            if not normalized or files[normalized] then
                return invalid("invalid or duplicate file path for buffer " .. i)
            end
            files[normalized] = true
        elseif buffer.kind == "terminal" then
            if
                not text(buffer.id, 32)
                or #buffer.id ~= 32
                or not buffer.id:match("^[0-9a-f]+$")
                or managed[buffer.id]
            then
                return invalid("invalid or duplicate terminal ID for buffer " .. i)
            end
            managed[buffer.id] = true
        end
    end
    local count = 0
    for i, tab in ipairs(record.tabs) do
        if
            not has_only(tab, tab_fields)
            or not array(tab.windows, 1, max_windows)
            or not integer(tab.selected, 1, #tab.windows)
            or (tab.cwd ~= nil and not absolute(tab.cwd))
            or (tab.name ~= nil and not text(tab.name, 4096))
        then
            return invalid("tab " .. i)
        end
        count = count + #tab.windows
        if count > max_windows then
            return invalid("too many windows")
        end
        local seen = {}
        if
            not validate_tree(tab.layout, #tab.windows, seen, 1)
            or vim.tbl_count(seen) ~= #tab.windows
        then
            return invalid("split tree in tab " .. i)
        end
        for _, window in ipairs(tab.windows) do
            if
                not has_only(window, window_fields)
                or not integer(window.buffer, 1, #record.buffers)
                or (window.cwd ~= nil and not absolute(window.cwd))
                or not has_only(window.view, view_fields)
            then
                return invalid("window reference, cwd or view in tab " .. i)
            end
            for _, key in ipairs(view_keys) do
                if not integer(window.view[key], 0, 2147483647) then
                    return invalid("window view in tab " .. i)
                end
            end
        end
    end
    return true
end

local function window_view(view)
    local result = {}
    for _, key in ipairs(view_keys) do
        result[key] = view[key] or 0
    end
    return result
end

local function file_target(filename)
    local stat, err, code = vim.uv.fs_stat(filename)
    if stat then
        local identity = stat.type == "file" and stat.ino ~= 0 and stat.dev .. ":" .. stat.ino
        return stat.type, identity or nil
    end
    if code == "ENOENT" then
        local suffix = filename:sub(-1)
        if suffix == "/" or (suffix == "\\" and vim.fn.has("win32") == 1) then
            return "directory"
        end
        -- An unsaved named buffer need not exist on disk yet.
        return "file"
    end
    return nil, nil, err or code or "file status unavailable"
end

function M.project(view, owner)
    local record = { version = version, tabs = {}, buffers = {}, cwd = view.cwd, selected = 1 }
    local refs, paths, identities, terminal_ids = {}, {}, {}, {}
    local function buffer_ref(buf, visible)
        if refs[buf] then
            return refs[buf]
        end
        local valid = vim.api.nvim_buf_is_valid(buf)
        local filename = valid and vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf)
        local normalized = filename and path.normalize_absolute(filename)
        local kind, identity
        if normalized then
            local stat_err
            kind, identity, stat_err = file_target(filename)
            if stat_err then
                error("could not inspect file " .. filename .. ": " .. stat_err, 0)
            end
        end
        local id = visible and valid and terminals.snapshot_identity(buf, owner)
        local descriptor = { listed = view.listing[buf] == true }
        if id then
            descriptor.kind, descriptor.id = "terminal", id
            refs[buf] = terminal_ids[id]
        elseif kind == "file" then
            descriptor.kind, descriptor.path = "file", filename
            refs[buf] = paths[normalized] or identities[identity]
        elseif visible then
            -- No text, executable commands, job handles or plugin-specific
            -- buffer state survive restart; keep the window as an empty slot.
            descriptor.kind = "empty"
        else
            return
        end
        local index = refs[buf]
        if index then
            record.buffers[index].listed = record.buffers[index].listed or descriptor.listed
        else
            index = #record.buffers + 1
            refs[buf] = index
            record.buffers[index] = descriptor
        end
        if descriptor.path then
            paths[normalized] = index
            if identity then
                identities[identity] = index
            end
        elseif id then
            terminal_ids[id] = index
        end
        return index
    end

    for i, entry in ipairs(view.tabs) do
        local tab = { cwd = entry.cwd, name = entry.name, windows = {}, selected = 1 }
        local function tree(node)
            if node[1] == "leaf" then
                local win = node[2]
                local saved = entry.windows[win]
                local index = #tab.windows + 1
                tab.windows[index] = {
                    buffer = buffer_ref(saved.buf, true),
                    cwd = saved.cwd,
                    view = window_view(saved.view),
                }
                if win == entry.current then
                    tab.selected = index
                end
                return { "leaf", index }
            end
            return { node[1], vim.tbl_map(tree, node[2]), node[3] }
        end
        tab.layout = tree(entry.layout)
        record.tabs[i] = tab
        if view.current == entry.id then
            record.selected = i
        end
    end
    local listed = {}
    for buf, is_listed in pairs(view.listing) do
        if is_listed and not refs[buf] then
            listed[#listed + 1] = buf
        end
    end
    table.sort(listed)
    for _, buf in ipairs(listed) do
        buffer_ref(buf, false)
    end
    return record
end

-- Check availability only for cold restores; a live view takes precedence.
function M.check_restore(record)
    local checked = {}
    local function missing(cwd)
        if cwd and checked[cwd] == nil then
            checked[cwd] = vim.fn.isdirectory(cwd) == 1
        end
        return cwd and not checked[cwd] and cwd or nil
    end
    local function unavailable(cwd)
        return false, "session snapshot directory does not exist: " .. cwd
    end
    local cwd = missing(record.cwd)
    if cwd then
        return unavailable(cwd)
    end
    for _, tab in ipairs(record.tabs) do
        cwd = missing(tab.cwd)
        if cwd then
            return unavailable(cwd)
        end
        for _, window in ipairs(tab.windows) do
            cwd = missing(window.cwd)
            if cwd then
                return unavailable(cwd)
            end
        end
    end

    local files = {}
    for i, descriptor in ipairs(record.buffers) do
        if descriptor.kind == "file" then
            local kind, identity = file_target(descriptor.path)
            -- Older writers could save directory buffers as file buffers.
            if kind ~= "file" and kind ~= "directory" then
                return invalid("not a regular file for buffer " .. i)
            end
            if identity then
                if files[identity] then
                    return invalid(
                        "duplicate file identity for buffers " .. files[identity] .. " and " .. i
                    )
                end
                files[identity] = i
            end
        end
    end
    return true
end

-- The caller has validated the entire snapshot and entered the usual editor
-- transaction. File names are passed as literal arguments, never Ex strings.
function M.materialize(record, owner, scratch, diagnostics)
    local view =
        { tabs = {}, listing = {}, buffers = {}, current = record.selected, cwd = record.cwd }
    local visible = {}
    for _, tab in ipairs(record.tabs) do
        for _, window in ipairs(tab.windows) do
            visible[window.buffer] = true
        end
    end
    local refs = {}
    for index, descriptor in ipairs(record.buffers) do
        local buf
        local target = descriptor.kind == "file" and file_target(descriptor.path)
        if descriptor.kind == "file" and target ~= "file" then
            if target ~= "directory" then
                error("not a regular file: " .. descriptor.path)
            end
            if not visible[index] then
                -- Hidden directory buffers do not contribute to the layout.
                goto continue
            end
            if diagnostics then
                diagnostics[#diagnostics + 1] = "restored directory buffer as an empty window: "
                    .. descriptor.path
            end
        end
        if target == "file" then
            buf = vim.fn.bufadd(descriptor.path)
            if buf == 0 or vim.bo[buf].buftype ~= "" then
                error("could not restore file buffer: " .. descriptor.path)
            end
            if view.buffers[buf] then
                error("duplicate restored file buffer: " .. descriptor.path)
            end
        else
            local terminal = descriptor.kind == "terminal"
            buf = vim.api.nvim_create_buf(false, terminal)
            if scratch then
                scratch[buf] = {
                    tick = vim.api.nvim_buf_get_changedtick(buf),
                    buftype = terminal and "nofile" or "",
                    bufhidden = terminal and "hide" or "",
                }
            end
            if terminal then
                terminals.remember_layout_target(buf, owner, descriptor.id)
            end
        end
        refs[index] = buf
        view.listing[buf], view.buffers[buf] = descriptor.listed, true
        ::continue::
    end
    for index, tab in ipairs(record.tabs) do
        local windows = {}
        for leaf, window in ipairs(tab.windows) do
            windows[leaf] =
                { buf = refs[window.buffer], view = window_view(window.view), cwd = window.cwd }
        end
        view.tabs[index] = {
            id = index,
            layout = tab.layout,
            windows = windows,
            current = tab.selected,
            cwd = tab.cwd,
            name = tab.name,
            floats = {},
        }
    end
    return view
end

-- A failed cold load may have allocated buffers before it could return a view.
-- Never clean up named files or a scratch buffer taken over by a callback.
function M.discard_unused_scratch(scratch, diagnostics)
    for buf, original in pairs(scratch) do
        if buffer.is_pristine(buf) then
            local opts = vim.bo[buf]
            if
                vim.api.nvim_buf_get_changedtick(buf) == original.tick
                and not opts.buflisted
                and opts.buftype == original.buftype
                and opts.bufhidden == original.bufhidden
                and #vim.fn.win_findbuf(buf) == 0
            then
                local removed, err = pcall(vim.api.nvim_buf_delete, buf, {})
                if not removed then
                    diagnostics[#diagnostics + 1] = "failed to remove temporary snapshot buffer: "
                        .. tostring(err)
                end
            end
        end
    end
end

return M
