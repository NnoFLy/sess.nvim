-- Editor-adapter policy for automatic startup transitions.
local M = {}

local registration = 0
local attempted = false
local stdin_read = false
local interacted = false
local input_namespace = vim.api.nvim_create_namespace("sess.startup.input")
local launch

local function stop_listening(token)
    if token == registration then
        vim.on_key(nil, input_namespace)
    end
end

-- Consume option operands before interpreting file/command roles. In particular,
-- a config, shada, log, or socket path beginning with '+' is not a +command.
local function launch_arguments(auto)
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
            if not auto or target or explicit_input then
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
                    auto
                    and embedded
                    and vim.g.neovide == true
                    and arg == "-p"
                    and not target
                    and index == #argv
                then
                    -- Neovide appends -p even when no files were requested.
                    break
                elseif option:match("[oOp]") and not auto then
                    local digits = arg:sub(offset + 1):match("^%d*")
                    offset = offset + #digits
                elseif not option:match(auto and "[n]" or "[nRbmMAHd]") then
                    return false
                end
                offset = offset + 1
            end
        end
        index = index + 1
    end
    if auto and embedded and vim.g.neovide ~= true then
        return false
    end
    return true, target
end

local function resolve_launch(mode)
    if mode ~= "auto" then
        return { explicit_action = mode, publish_global = true }
    end
    local skip = { action = "none", publish_global = false }
    local implicit, target = launch_arguments(true)
    if not implicit then
        return skip
    elseif not target then
        return { action = "all", publish_global = true }
    end

    -- v:argf retains the absolute launch paths even if init changes cwd,
    -- the argument list, or the name of the initial argument buffer.
    local files = vim.v.argf
    if vim.v.vim_did_enter ~= 0 or not files or #files ~= 1 then
        return skip
    end
    local paths = require("sess.path")
    local directory = paths.identity(files[1])
    local buf = vim.api.nvim_get_current_buf()
    if
        not directory
        or buf ~= 1
        or paths.identity(vim.api.nvim_buf_get_name(buf)) ~= directory
        or vim.fn.isdirectory(directory) ~= 1
    then
        return skip
    end
    return {
        action = "current",
        publish_global = false,
        directory = directory,
        buf = buf,
        win = vim.api.nvim_get_current_win(),
        cwd = vim.fn.getcwd(),
    }
end

local function empty_directory_buffer(buf)
    local options = vim.bo[buf]
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    return options.buftype == ""
        and (options.filetype == "directory" or options.filetype == "")
        and options.bufhidden == ""
        and options.buflisted
        and options.modifiable
        and not options.readonly
        and not options.modified
        and #lines <= 1
        and (lines[1] or "") == ""
end

local function is_startup_directory(decision)
    local paths = require("sess.path")
    local editor = require("sess.editor")
    local directory, original = decision.directory, decision.buf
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
        local cursor = vim.api.nvim_win_get_cursor(win)
        return cursor[1] == vim.w.netrw_bannercnt
            and cursor[2] == 0
            and type(netrw) == "string"
            and netrw:match("^v%d+") ~= nil
            and (current == original or (vim.fn.bufnr("#") == original and empty_directory_buffer(
                original
            ) and vim.api.nvim_buf_get_name(current) == ""))
            and vim.bo.buftype == ""
            and (vim.bo.bufhidden == "delete" or vim.bo.bufhidden == "wipe")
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
        return undo == 0 and empty_directory_buffer(original)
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
        and vim.bo.bufhidden == ""
        and vim.bo.buflisted
        and not vim.bo.modifiable
        and vim.bo.readonly
        and undo <= 1
end

function M.may_publish_global()
    return launch ~= nil and launch.publish_global
end

local function has_unmanaged_native_session(mode)
    local snapshot = vim.v.this_session
    if snapshot == "" then
        return false
    end
    if mode == "all" and vim.v.startreason == "restart" then
        -- :restart carries v:this_session over from the old editor, but the
        -- native snapshot does not recreate Sess's managed session state.
        local id = vim.fs.basename(vim.fs.dirname(snapshot))
        return require("sess.storage").get_session_path(id) ~= snapshot
    end
    return true
end

local function check_native_session(action, state)
    local native = has_unmanaged_native_session(action)
    if native and launch.action and not state.has_managed_sessions() then
        -- Remember native startup before a later manual Sess operation changes
        -- v:this_session. A Sess-owned :restart is not a native launch.
        launch.publish_global = false
    end
    return native
end

---@param group integer Managed augroup, cleared by the event adapter on setup.
---@param mode "auto"|"none"|"current"|"all"
---@param callback fun(mode: string, directory: string?, recheck: (fun(): boolean)?)
---@param after_startup function? Runs after the initial transition, if any.
function M.setup(group, mode, callback, after_startup)
    vim.on_key(nil, input_namespace)
    registration = registration + 1
    local token = registration
    launch = launch or resolve_launch(mode)
    if launch.explicit_action and mode ~= "auto" then
        launch.explicit_action = mode
    end
    local action = launch.action or launch.explicit_action
    local state = require("sess.state")
    check_native_session(action, state)
    local function can_start()
        local native = check_native_session(action, state)
        return not interacted
            and not stdin_read
            and (launch.action ~= nil or launch_arguments(false))
            and not native
            and not state.get_current_session()
            and #state.get_active_sessions() == 0
            and not state.has_managed_sessions()
    end
    if action == "none" or attempted or vim.v.vim_did_enter ~= 0 then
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
            if launch.action then
                launch.publish_global = false
            end
        end,
    })
    vim.api.nvim_create_autocmd("VimEnter", {
        group = group,
        once = true,
        callback = function()
            local should_load = can_start()
            if not should_load then
                stop_listening(token)
                if not after_startup and not (launch.action and launch.publish_global) then
                    return
                end
            end
            local function finish()
                if token ~= registration then
                    return
                end
                stop_listening(token)
                local still_eligible = can_start()
                local function recheck_directory()
                    return token == registration and can_start() and is_startup_directory(launch)
                end
                if
                    should_load
                    and not attempted
                    and still_eligible
                    and (not launch.directory or is_startup_directory(launch))
                then
                    attempted = true
                    callback(action, launch.directory, launch.directory and recheck_directory)
                end
                if after_startup and token == registration then
                    after_startup()
                end
            end
            vim.schedule(function()
                if launch.directory and should_load then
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
