local api = require("sess.api")
local confirm_entries = require("sess.ui.confirm_entries")

local function buffer_label(buffer)
    return buffer.name ~= "" and buffer.name or ("[No Name] #" .. buffer.buf)
end

-- Shared by commands and Telescope. All choices are gathered before the core
-- writes files or closes resources, so cancelling either prompt aborts unload.
local function confirm(request)
    if request.kind == "persistent_terminals" then
        return require("sess.ui.terminal").confirm_session(request)
    end
    local entries = vim.tbl_map(buffer_label, request.buffers)
    local name = request.session.metadata.name
    if request.kind == "jobs" then
        local choice = confirm_entries(
            ("Stop running terminal jobs (including shells) and unload %s?"):format(name),
            ("Running terminal jobs: %d"):format(#entries),
            entries,
            "&Stop and unload\n&Cancel",
            2
        )

        return choice == 1 and "stop" or "cancel"
    end

    local choice = confirm_entries(
        ("Unsaved buffers in %s:"):format(name),
        ("Unsaved buffers: %d"):format(#entries),
        entries,
        "&Save\n&Discard\n&Cancel",
        3
    )
    if choice == 2 then
        return "discard"
    end
    if choice ~= 1 then
        return "cancel"
    end

    local paths = {}
    for _, buffer in ipairs(request.buffers) do
        if buffer.name == "" then
            local path = vim.fn.input({
                prompt = "Save buffer " .. buffer.buf .. " as: ",
                default = request.session.metadata.cwd .. "/",
                completion = "file",
            })
            if vim.trim(path) == "" then
                return "cancel"
            end
            paths[buffer.buf] = path
        end
    end

    return "save", paths
end

return function(target, is_alive)
    return api.session.unload(target, {
        confirm = function(request)
            local choice, paths = confirm(request)
            if is_alive and not is_alive() then
                return "cancel"
            end
            return choice, paths
        end,
    })
end
