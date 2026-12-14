-- Editor-adapter policy for automatic startup transitions.
local M = {}

local registration = 0
local attempted = false
local stdin_read = false
local interacted = false
local launch
local input_namespace = vim.api.nvim_create_namespace("sess.startup.input")

local function stop_listening(token)
    if token == registration then
        vim.on_key(nil, input_namespace)
    end
end

-- Consume option operands before interpreting file/command roles. In particular,
-- a config, shada, log, or socket path beginning with '+' is not a +command.
local function launch_arguments()
    local target
    local positional = false
    local embedded = false
    local argv = vim.v.argv
    local operands = { ["--listen"] = true, ["--server"] = true, ["--startuptime"] = true }
    local flags = { ["--headless"] = true, ["--clean"] = true, ["--noplugin"] = true }
    local index = 2
    while index <= #argv do
        local arg = argv[index]
        if not positional and arg == "--" then
            positional = true
        elseif positional or arg:sub(1, 1) ~= "-" or arg == "-" then
            local explicit_input = not positional and (arg == "-" or arg:sub(1, 1) == "+")
            if target or explicit_input then
                return false
            end
            target = arg
        elseif operands[arg] then
            index = index + 1
            if not argv[index] then
                return false
            end
        elseif arg == "--embed" then
            embedded = true
        elseif not flags[arg] then
            if arg:sub(1, 2) == "--" then
                return false
            end
            local offset = 2
            while offset <= #arg do
                local option = arg:sub(offset, offset)
                if option:match("[cSsltqeE]") then
                    -- Commands, sourced input, tag/quickfix requests are explicit.
                    return false
                elseif option:match("[uiwW]") then
                    if offset == #arg then
                        index = index + 1
                        if not argv[index] then
                            return false
                        end
                    end
                    break
                elseif option == "V" then
                    -- Optional verbosity/file suffix belongs to -V itself.
                    break
                elseif
                    embedded
                    and vim.g.neovide == true
                    and arg == "-p"
                    and not target
                    and index == #argv
                then
                    -- Neovide appends -p even when no files were requested.
                    break
                elseif option ~= "n" then
                    return false
                end
                offset = offset + 1
            end
        end
        index = index + 1
    end
    return true, target
end

local function resolve_launch()
    -- Restart may strip argv targets and restores its own native layout. It
    -- is not a new directory launch, even if the restarted editor is empty.
    if vim.v.vim_did_enter ~= 0 or vim.v.startreason == "restart" or vim.v.this_session ~= "" then
        return nil
    end
    local implicit, target = launch_arguments()
    if not implicit then
        return nil
    end
    local paths = require("sess.path")
    if not target then
        -- Neovim has no separate launch-cwd variable. Capture the process
        -- cwd at setup, before startup autocmds and any Sess transition.
        local anchor = paths.identity(vim.uv.cwd())
        if anchor and vim.fn.isdirectory(anchor) == 1 then
            return { anchor = anchor }
        end
        return nil
    end

    -- Neovim has already named the initial argument buffer before init.lua.
    -- If :cd ran during init, Neovim rewrites the arglist from the absolute
    -- buffer name. Corroborate that it still denotes the initial argument;
    -- never resolve the raw relative token against a potentially new cwd.
    if vim.fn.argc(-1) ~= 1 then
        return nil
    end
    local arg = vim.fn.argv(0, -1)
    local buf = vim.api.nvim_get_current_buf()
    if buf ~= 1 or (arg ~= target and vim.api.nvim_buf_is_loaded(buf)) then
        return nil
    end
    local name = vim.api.nvim_buf_get_name(buf)
    local directory = paths.identity(paths.is_absolute(target) and target or arg)
    if not directory or paths.identity(name) ~= directory or vim.fn.isdirectory(directory) ~= 1 then
        return nil
    end
    return {
        anchor = directory,
        buf = buf,
        win = vim.api.nvim_get_current_win(),
        cwd = vim.fn.getcwd(),
    }
end

local function get_bufhidden(buf)
    return vim.bo[buf].bufhidden
end

local function empty_directory_buffer(buf, bufhidden)
    local options = vim.bo[buf]
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    return options.buftype == ""
        and (options.filetype == "directory" or options.filetype == "")
        and bufhidden(buf) == ""
        and options.buflisted
        and options.modifiable
        and not options.readonly
        and not options.modified
        and #lines <= 1
        and (lines[1] or "") == ""
end

local function is_startup_directory(decision, bufhidden)
    local paths = require("sess.path")
    local editor = require("sess.editor")
    local directory, original = decision.anchor, decision.buf
    local current = vim.api.nvim_get_current_buf()
    local win = vim.api.nvim_get_current_win()
    if
        win ~= decision.win
        or #vim.api.nvim_list_tabpages() ~= 1
        or vim.fn.haslocaldir(-1, 0) ~= 0
        or vim.fn.argc(-1) ~= 1
        or not vim.api.nvim_buf_is_valid(original)
        or paths.identity(vim.api.nvim_buf_get_name(original)) ~= directory
        or vim.fn.isdirectory(directory) ~= 1
    then
        return false
    end
    local config = vim.api.nvim_win_get_config(win)
    if config.relative ~= "" or config.external or vim.bo.modified then
        return false
    end
    -- UI2 surfaces belong to the editor, not the directory or a plugin layout.
    for _, other in ipairs(vim.api.nvim_list_wins()) do
        if other ~= win and not editor.is_ui2_window(other) then
            return false
        end
    end
    -- netrw may add its own unnamed buffer; nothing else is a placeholder.
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if buf ~= original and buf ~= current and not editor.is_ui2_buffer(buf) then
            return false
        end
    end
    local undo = vim.fn.undotree().seq_last
    if vim.bo.filetype == "netrw" then
        local netrw = vim.g.loaded_netrwPlugin
        local cwd = vim.fn.getcwd()
        return type(netrw) == "string"
            and netrw:match("^v%d+") ~= nil
            and (current == original or (vim.fn.bufnr("#") == original and empty_directory_buffer(
                original,
                bufhidden
            ) and vim.api.nvim_buf_get_name(current) == ""))
            and vim.bo.buftype == ""
            and (bufhidden(current) == "delete" or bufhidden(current) == "wipe")
            and not vim.bo.buflisted
            and not vim.bo.modifiable
            and vim.bo.readonly
            and vim.b.netrw_browser_active == 1
            and paths.identity(vim.b.netrw_curdir) == directory
            and (cwd == decision.cwd or paths.identity(cwd) == directory)
            and undo <= 1
    end
    if
        current ~= original
        or vim.fn.haslocaldir() ~= 0
        or vim.api.nvim_win_get_cursor(win)[1] ~= 1
    then
        return false
    end
    local listing = vim.b.nvim_dir
    if listing == nil then
        return undo == 0 and empty_directory_buffer(original, bufhidden)
    end

    -- Neovim's built-in browser uses the stock filesystem provider on startup.
    -- Other providers and subsequent listing generations are not placeholders.
    local fs_provider = package.loaded["nvim.dir.fs"]
    return type(listing) == "table"
        and type(fs_provider) == "table"
        and type(listing.provider) == "table"
        and type(fs_provider.list) == "function"
        and listing.provider.list == fs_provider.list
        and listing.gen == 1
        and not listing.err
        and vim.bo.filetype == "directory"
        and vim.bo.buftype == "nowrite"
        and bufhidden(current) == ""
        and vim.bo.buflisted
        and not vim.bo.modifiable
        and vim.bo.readonly
        and undo <= 1
end

---@param group integer Managed augroup, cleared by the event adapter on setup.
---@param enabled boolean
---@param callback fun(anchor: string, is_safe: fun(bufhidden: (fun(buf: integer): string)?): boolean)
---@param after_startup function? Runs after the initial transition, if any.
function M.setup(group, enabled, callback, after_startup)
    vim.on_key(nil, input_namespace)
    registration = registration + 1
    local token = registration
    if launch == nil then
        launch = enabled and resolve_launch() or false
    end
    local state = require("sess.state")
    local editor = require("sess.editor")
    local function is_safe(bufhidden)
        bufhidden = bufhidden or get_bufhidden
        return not interacted
            and not stdin_read
            and vim.v.this_session == ""
            and (
                launch.buf and is_startup_directory(launch, bufhidden)
                or not launch.buf and editor.is_empty_startup(bufhidden)
            )
    end
    if not enabled or not launch or attempted or vim.v.vim_did_enter ~= 0 then
        if after_startup then
            local function schedule_ready()
                vim.schedule(function()
                    if token == registration then
                        after_startup()
                    end
                end)
            end
            if vim.v.vim_did_enter == 0 then
                vim.api.nvim_create_autocmd("VimEnter", {
                    group = group,
                    once = true,
                    callback = schedule_ready,
                })
            else
                schedule_ready()
            end
        end
        return
    end
    -- Only typed input carries user provenance. Buffer/window changes and
    -- non-typed feedkeys from plugins must not cancel startup restoration.
    vim.on_key(function(_, typed)
        if typed and typed ~= "" then
            interacted = true
            stop_listening(token)
        end
    end, input_namespace)
    vim.api.nvim_create_autocmd("StdinReadPre", {
        group = group,
        callback = function()
            stdin_read = true
        end,
    })
    vim.api.nvim_create_autocmd("VimEnter", {
        group = group,
        once = true,
        callback = function()
            local should_load = is_safe()
                and not state.has_managed_sessions()
                and not state.get_workspace_anchor()
            if not should_load then
                stop_listening(token)
                if not after_startup then
                    return
                end
            end
            local function finish()
                if token ~= registration then
                    return
                end
                stop_listening(token)
                if
                    should_load
                    and not attempted
                    and is_safe()
                    and not state.has_managed_sessions()
                    and not state.get_workspace_anchor()
                then
                    attempted = true
                    state.bind_workspace(launch.anchor)
                    callback(launch.anchor, is_safe)
                end
                if after_startup and token == registration then
                    after_startup()
                end
            end
            vim.schedule(function()
                if launch.buf and should_load then
                    -- Give directory handlers queued by startup autocmds a turn
                    -- before checking the final editor footprint.
                    vim.schedule(finish)
                else
                    finish()
                end
            end)
        end,
    })
end

return M
