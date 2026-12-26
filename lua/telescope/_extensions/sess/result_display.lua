local display = require("sess.ui.display")
local icons = require("sess.ui.icons")
local layout = require("telescope._extensions.sess.layout")
local rows = require("sess.ui.rows")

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
        local context = display.format_path(item.path, options.path_style)
        if item.owner then
            context = context ~= "" and (item.owner .. " " .. symbols.separator .. " " .. context)
                or item.owner
        end
        context = vim.fn.strtrans(context)
        local detail = vim.fn.strtrans(item.detail or "")
        local marker = symbols.state[item.state] or ""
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
            metadata = metadata,
            marker = marker,
        }
    end

    if width <= marker_width + 1 then
        marker_width = 0
    end
    local content_width = width - (marker_width > 0 and marker_width + 1 or 0)
    if marker_width > 0 and pin_width > 0 and content_width > pin_width + 1 then
        content_width = content_width - pin_width - 1
    else
        pin_width = 0
    end
    local name_width =
        math.min(max_name, math.max(16, math.floor(content_width / 2)), content_width)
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
    if context_width < math.min(8, max_context) then
        context_width = 0
    end
    if context_width <= 0 then
        name_width = math.min(max_name, content_width - trailing_width)
    end

    return function(key)
        local item, value = items[key], formatted[key]
        local parts = {}
        local function add(text, highlight)
            parts[#parts + 1] = { text = text, highlight = highlight }
        end
        if prefix then
            add(prefix, "Comment")
        end
        if pin_width > 0 then
            local pinned = item.workspace and item.workspace.pinned
            add(
                pad(pinned and symbols.metadata.pinned or "", pin_width) .. " ",
                pinned and highlights.metadata or nil
            )
        end
        if marker_width > 0 then
            add(pad(value.marker, marker_width) .. " ", highlights[item.state])
        end
        local name = display.truncate_middle(value.name, name_width, ellipsis)
        local show_context = context_width > 0 and value.context ~= ""
        local show_detail = detail_width > 0 and value.detail ~= ""
        add((show_context or show_detail) and pad(name, name_width) or name, highlights.name)
        if show_context or show_detail and context_width > 0 then
            local context = display.truncate_middle(value.context, context_width, ellipsis)
            add("  ")
            add(show_detail and pad(context, context_width) or context, highlights.cwd)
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
        if item.reported_directory then
            local directory = vim.fn.strtrans(display.format_path(item.reported_directory))
            if directory ~= value.name and item.reported_directory ~= value.name then
                local remaining = width + prefix_width - 2
                for _, part in ipairs(parts) do
                    remaining = remaining - display.display_width(part.text)
                end
                if remaining >= math.min(8, display.display_width(directory)) then
                    add("  ")
                    add(display.truncate_middle(directory, remaining, ellipsis), highlights.cwd)
                end
            end
        end
        local text = table.concat(vim.tbl_map(function(part)
            return part.text
        end, parts))
        return M.highlighted(parts, text)
    end
end

return M
