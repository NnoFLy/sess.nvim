local display = require("sess.ui.display")
local icons = require("sess.ui.icons")
local layout = require("telescope._extensions.sess.layout")
local rows = require("sess.ui.rows")
local agent_status = require("sess.ui.agent_status")
local workload_status = require("sess.ui.workload_status")

local M = {}

function M.highlighted(parts, text)
    if type(parts) ~= "table" then
        return text
    end
    -- Sess fits rows in screen cells; Telescope's highlight offsets are bytes.
    local highlights = {}
    local offset = 0
    for _, part in ipairs(parts) do
        if part.highlight then
            local length = #part.text:gsub("%s+$", "")
            if length > 0 then
                highlights[#highlights + 1] = { { offset, offset + length }, part.highlight }
            end
        end
        offset = offset + #part.text
    end
    if #highlights == 0 then
        return text
    end
    return function()
        return text, highlights
    end
end

function M.workspace(anchor, current, detail, record)
    local name = vim.fs.basename(anchor)
    return {
        name = name ~= "" and name or anchor,
        path = vim.fs.dirname(anchor),
        state = current and "current" or "inactive",
        detail = detail,
        workspace = record,
    }
end

local function pad(text, width)
    return text .. string.rep(" ", width - display.display_width(text))
end

--- Render the same compact columns for non-session results: state, name, context, detail.
--- Only display values are abbreviated; action payloads and search text stay intact.
function M.columns(items, options, prefix)
    local symbols = icons.for_display(options)
    local highlights = options.highlights or {}
    local ellipsis = vim.o.ambiwidth == "double" and "." or symbols.ellipsis
    local max_name, max_context, max_detail, marker_width = 0, 0, 0, 0
    local max_metadata, pin_width = 0, 0
    local max_status, compact_status, max_owner, group_width, workload_width = 0, 0, 0, 0, 0
    local formatted = {}
    local width = math.max(0, options.available_width or vim.o.columns)
    local prefix_width = display.display_width(prefix or "")
    if width <= prefix_width then
        prefix, prefix_width = nil, 0
    end
    local show_metadata = options.show_metadata ~= false
        and layout.display_mode(options, options.result_width or width) ~= "compact"
    width = width - prefix_width
    local now = os.time()
    for key, item in pairs(items) do
        local name = vim.fn.strtrans(item.name)
        group_width = math.max(group_width, display.display_width(item.group or ""))
        local workload_marker = item.workload and workload_status.marker(item.workload, symbols)
        if workload_marker and not item.agent then
            workload_width = math.max(workload_width, display.display_width(workload_marker))
        end
        local owner = item.owner and vim.fn.strtrans(item.owner) or ""
        local status, compact
        if item.agent then
            compact = agent_status.parts(
                item.agent,
                vim.tbl_extend("force", options, { style = "compact" })
            )
            status = item.workload and compact or agent_status.parts(item.agent, options)
            max_status = math.max(max_status, display.display_width(status[1].text))
            compact_status = math.max(compact_status, display.display_width(compact[1].text))
        end
        max_owner = math.max(max_owner, display.display_width(owner))
        local context = display.format_path(item.path, options.path_style)
        if item.owner then
            context = context ~= "" and (item.owner .. " " .. symbols.separator .. " " .. context)
                or item.owner
        end
        context = vim.fn.strtrans(context)
        local detail = vim.fn.strtrans(item.detail or "")
        local marker = item.agent and symbols.agent
            or symbols.terminal[item.terminal_icon_kind]
            or symbols.state[item.state]
            or ""
        local metadata
        if item.workspace then
            pin_width = display.display_width(symbols.metadata.pinned)
            if show_metadata then
                metadata =
                    rows.format_session_metadata(item.workspace, now, symbols.separator, "unknown")
                max_metadata = math.max(max_metadata, display.display_width(metadata))
            end
        end
        max_name = math.max(max_name, display.display_width(name))
        max_context = math.max(max_context, display.display_width(context))
        max_detail = math.max(max_detail, display.display_width(detail))
        marker_width = math.max(marker_width, display.display_width(marker))
        formatted[key] = {
            name = name,
            context = context,
            detail = detail,
            owner = owner,
            status = status,
            compact = compact,
            metadata = metadata,
            marker = marker,
            workload_marker = workload_marker,
        }
    end

    local group_space = group_width > 0 and group_width + 2 or 0
    if width < group_space + 4 then
        group_space = 0
    end
    if width - group_space <= marker_width + 1 then
        marker_width = 0
    end
    local content_width = width - group_space - (marker_width > 0 and marker_width + 1 or 0)
    if marker_width > 0 and pin_width > 0 and content_width > pin_width + 1 then
        content_width = content_width - pin_width - 1
    else
        pin_width = 0
    end
    local status_width, use_compact = 0, false
    if max_status > 0 then
        local min_identity = math.min(max_name, 4)
            + (max_owner > 0 and math.min(max_owner, 4) + 2 or 0)
        use_compact = content_width < min_identity + 2 + max_status
        local wanted = use_compact and compact_status or max_status
        if content_width >= wanted + 2 + math.min(max_name, 1) then
            status_width = wanted
            content_width = content_width - status_width - 2
        end
    end
    -- Agent status gets priority. Then reserve space for process results on
    -- other rows, provided there's still room to distinguish identities.
    if workload_width > 0 and content_width >= workload_width + 10 then
        content_width = content_width - workload_width - 2
    end
    local name_width =
        math.min(max_name, math.max(16, math.floor(content_width / 2)), content_width)
    if max_status > 0 and max_owner > 0 then
        name_width = math.min(
            name_width,
            math.max(math.min(4, max_name), content_width - math.min(4, max_owner) - 2)
        )
    end
    local width_after_name = content_width - name_width
    local detail_width = max_detail + 2 > width_after_name and 0 or max_detail
    local trailing_width = detail_width > 0 and detail_width + 2 or 0
    local metadata_fits = max_metadata > 0
        and detail_width > 0
        and name_width
                + trailing_width
                + max_metadata
                + 2
                + (max_context > 0 and math.min(8, max_context) + 2 or 0)
            <= content_width
    if metadata_fits then
        trailing_width = trailing_width + max_metadata + 2
    end
    local context_width = math.min(max_context, width_after_name - trailing_width - 2)
    if context_width < math.min(max_status > 0 and 4 or 8, max_context) then
        context_width = 0
    end
    if context_width <= 0 then
        name_width = math.min(max_name, content_width - trailing_width)
    end

    return function(key, attention_now)
        local item, value = items[key], formatted[key]
        local parts, age, elapsed, elapsed_index = {}, nil, nil, nil
        local function add(text, highlight)
            parts[#parts + 1] = { text = text, highlight = highlight }
        end
        if prefix then
            add(prefix, "Comment")
        end
        if group_space > 0 then
            add(pad(item.group or "", group_width) .. "  ", "Title")
        end
        if pin_width > 0 then
            local pinned = item.workspace and item.workspace.pinned
            add(
                pad(pinned and symbols.metadata.pinned or "", pin_width) .. " ",
                pinned and highlights.metadata or nil
            )
        end
        if marker_width > 0 then
            local marker_hl = (item.agent or item.terminal_icon_kind) and highlights.name
                or highlights[item.state]
            add(pad(value.marker, marker_width) .. " ", marker_hl)
        end
        local name = display.truncate_middle(value.name, name_width, ellipsis)
        local show_context = context_width > 0 and value.context ~= ""
        local show_detail = detail_width > 0 and value.detail ~= ""
        local show_status = status_width > 0 and value.status ~= nil
        add(
            (show_context or show_detail or show_status) and pad(name, name_width) or name,
            highlights.name
        )
        if show_context or (show_detail or show_status) and context_width > 0 then
            local context = value.context
            if
                max_status > 0
                and display.display_width(context) > context_width
                and value.owner ~= ""
            then
                local prefix = value.owner .. " " .. symbols.separator .. " "
                local path_width = context_width - display.display_width(prefix)
                context = path_width >= 4
                        and vim.startswith(context, prefix)
                        and prefix .. display.truncate_middle(
                            context:sub(#prefix + 1),
                            path_width,
                            ellipsis
                        )
                    or value.owner
            end
            context = display.truncate_middle(context, context_width, ellipsis)
            add("  ")
            add(
                (show_detail or show_status) and pad(context, context_width) or context,
                highlights.cwd
            )
        end
        if show_detail then
            add("  ")
            add(value.detail, highlights[item.detail_highlight or "metadata"] or highlights.cwd)
        end
        if metadata_fits and value.metadata then
            local gap = width + prefix_width - display.display_width(value.metadata)
            for _, part in ipairs(parts) do
                gap = gap - display.display_width(part.text)
            end
            add(string.rep(" ", gap))
            add(value.metadata, highlights.metadata)
        end
        if show_status then
            local status = use_compact and value.compact[1] or value.status[1]
            add("  ")
            add(status.text, status.highlight)
            if not use_compact then
                if
                    not item.workload
                    and attention_now
                    and attention_now ~= options.attention_now
                then
                    elapsed = agent_status.parts(
                        item.agent,
                        vim.tbl_extend("force", options, { attention_now = attention_now })
                    )[2]
                else
                    elapsed = value.status[2]
                end
                elapsed_index = #parts + 1
            end
        end
        if value.workload_marker and not show_status then
            local remaining = width + prefix_width - 2
            for _, part in ipairs(parts) do
                remaining = remaining - display.display_width(part.text)
            end
            if display.display_width(value.workload_marker) <= remaining then
                add("  ")
                add(value.workload_marker, item.workload.highlight)
            end
        end
        if item.reported_directory then
            local directory = vim.fn.strtrans(display.format_path(item.reported_directory))
            if directory ~= value.name and item.reported_directory ~= value.name then
                local remaining = width + prefix_width - 2
                for _, part in ipairs(parts) do
                    remaining = remaining - display.display_width(part.text)
                end
                if remaining >= math.min(8, display.display_width(directory)) then
                    add("  ")
                    add(display.truncate_middle(directory, remaining, ellipsis), "Comment")
                end
            end
        end
        -- Elapsed time is optional; do not let it crowd out the directory.
        if elapsed then
            local remaining = width + prefix_width
            for _, part in ipairs(parts) do
                remaining = remaining - display.display_width(part.text)
            end
            if display.display_width(elapsed.text) <= remaining then
                table.insert(parts, elapsed_index, elapsed)
                age = elapsed.text
            end
        end
        local text = table.concat(vim.tbl_map(function(part)
            return part.text
        end, parts))
        return M.highlighted(parts, text), age
    end
end

return M
