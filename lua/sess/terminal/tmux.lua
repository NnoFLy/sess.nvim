local opts = require("sess.api.opts")
local storage = require("sess.storage")

local M = { completion_prompt = "Press Enter to close." }
local uv = vim.uv
local legacy_prefix = "sess-v1-"
local bootstrap_window = "sess-bootstrap"
local pane_command = "s/[^a-zA-Z0-9._+-]/?/g:pane_current_command"
-- Keep untrusted title text on one line and bound the output at the source.
local pane_title = "#{s/[\1-\31\127]/ /g:#{=200:pane_title}}"
local fields = table.concat({
    "session_name",
    "session_id",
    "session_windows",
    "window_id",
    "window_panes",
    "window_linked",
    "pane_id",
    "pane_pid",
    "pane_dead",
    "pane_dead_status",
    "pane_dead_signal",
    "pane_dead_time",
    "pid",
    pane_command,
    "==:#{window_name}," .. bootstrap_window,
    "s/[^a-f0-9]/?/g:@sess-start-cwd",
    "==:#{@sess-interactive},1",
    "s/[^a-f0-9]/?/g:@sess-agent-resume",
    "==:#{@sess-auto-close},1",
}, "}|#{")
local format = "#{" .. fields .. "}"

local function store_namespace()
    local path = storage.root()
    local root = path and uv.fs_realpath(path)
    if not root then
        return nil, "cannot resolve the persistent terminal store path"
    end
    return vim.fn.sha256(root):sub(1, 32)
end

local function legacy_socket(uid, namespace)
    local dir = "/tmp/sess.nvim-" .. uid
    local path = dir .. "/" .. namespace
    local socket, err, code = uv.fs_lstat(path)
    if not socket then
        return nil, code ~= "ENOENT" and err or nil
    end
    local parent = uv.fs_lstat(dir)
    if
        not parent
        or parent.type ~= "directory"
        or parent.uid ~= uid
        or bit.band(parent.mode, 511) ~= 448
        or socket.type ~= "socket"
        or socket.uid ~= uid
    then
        return nil, "untrusted legacy persistent terminal socket: " .. path
    end
    return path
end

local function server_name()
    return opts.get().integrations.tmux.server_name or "default"
end

function M.server_socket()
    local tmpdir = vim.env.TMUX_TMPDIR
    local location = tmpdir and tmpdir ~= "" and tmpdir or "/tmp"
    local root = uv.fs_realpath(location) or location
    return root .. "/tmux-" .. uv.getuid() .. "/" .. server_name()
end

local function server_missing()
    local _, _, code = uv.fs_lstat(M.server_socket())
    return code == "ENOENT"
end

local function argv(args, socket)
    return vim.list_extend({ "tmux", socket and "-S" or "-L", socket or server_name(), "-u" }, args)
end

local function invoke(args, options, timeout)
    if vim.fn.executable("tmux") ~= 1 then
        return nil, "tmux is required for persistent terminals"
    end
    local ok, result = pcall(function()
        return vim.system(args, options):wait(timeout or 3000)
    end)
    if not ok then
        return nil, "cannot run tmux: " .. tostring(result)
    end
    if result.code ~= 0 then
        return nil,
            "tmux: " .. vim.trim(result.stderr ~= "" and result.stderr or ("exit " .. result.code))
    end
    return result.stdout
end

local function invoke_async(args, callback)
    if vim.fn.executable("tmux") ~= 1 then
        callback(nil, "tmux is required for persistent terminals")
        return
    end
    local finished = false
    local on_exit = vim.schedule_wrap(function(result)
        if finished then
            return
        end
        finished = true
        if result.code ~= 0 then
            local message = vim.trim(result.stderr or "")
            callback(nil, "tmux: " .. (message ~= "" and message or ("exit " .. result.code)))
            return
        end
        callback(result.stdout)
    end)
    local started, process =
        pcall(vim.system, args, { timeout = 3000, env = { LC_ALL = "C" } }, on_exit)
    if not started then
        callback(nil, "cannot run tmux: " .. tostring(process))
        return
    end
    return function()
        if not finished then
            finished = true
            pcall(process.kill, process, 15)
        end
    end
end

local function run(args, socket)
    return invoke(argv(args, socket), args[1] == "-N" and { env = { LC_ALL = "C" } } or {})
end

local function ownership(name, prefix)
    local token, owner = name:match("^" .. vim.pesc(prefix) .. "([0-9a-f]+)%-([%w_-]+)$")
    if token and #token == 32 and storage.validate_id(owner) then
        return token, owner
    end
end

local function absolute_path(value)
    if value:sub(1, 1) == "/" and not value:find("\0", 1, true) then
        return vim.fs.normalize(value, { expand_env = false })
    end
end

local function decode_path(encoded)
    if encoded:match("^[a-f0-9]+$") and #encoded % 2 == 0 then
        local decoded = encoded:gsub("..", function(byte)
            return string.char(tonumber(byte, 16))
        end)
        return absolute_path(decoded)
    end
end

local function record(line, prefix, allow_exiting)
    local values = vim.split(line, "|", { plain = true })
    if #values ~= 19 then
        return nil
    end
    local name, session, windows, window, panes, linked, pane, pid, dead, status, signal, finished, server, command, bootstrap =
        unpack(values, 1, 15)
    local token, owner = ownership(name, prefix)
    if not token then
        return nil, owner
    end
    local exiting = allow_exiting
        and dead == "0"
        and pid == ""
        and status == ""
        and signal == ""
        and finished == ""
    if
        (prefix ~= legacy_prefix and bootstrap ~= "0")
        or windows ~= "1"
        or panes ~= "1"
        or linked ~= "0"
        or not session:match("^%$%d+$")
        or not window:match("^@%d+$")
        or not pane:match("^%%%d+$")
        or (not pid:match("^%d+$") and not exiting and (dead ~= "1" or pid ~= ""))
        or not server:match("^%d+$")
        or (dead ~= "0" and dead ~= "1")
        or (status ~= "" and not status:match("^%d+$"))
        or (signal ~= "" and not signal:match("^%d+$"))
        or (dead == "1" and not finished:match("^%d+$"))
    then
        return nil, owner
    end
    return {
        id = token,
        owner = owner,
        name = name,
        legacy = prefix == legacy_prefix,
        session = session,
        window = window,
        pane = pane,
        pid = tonumber(pid),
        server = tonumber(server),
        running = dead == "0",
        status = tonumber(status),
        signal = tonumber(signal),
        finished = tonumber(finished),
        command = command ~= "" and command:sub(1, 48) or nil,
        start_cwd = decode_path(values[16]),
        interactive = values[17] == "1" or nil,
        agent_terminal = #values[18] == 32 and values[18]:match("^[a-f0-9]+$") or nil,
        auto_close = values[19] == "1" or nil,
    }
end

local function same_pane(a, b)
    return a.name == b.name
        and a.id == b.id
        and a.owner == b.owner
        and a.legacy == b.legacy
        and a.session == b.session
        and a.window == b.window
        and a.pane == b.pane
        and a.server == b.server
end

function M.same(a, b)
    return same_pane(a, b)
        and (not a.running or not b.running or a.pid == b.pid)
        and (
            a.running
            or b.running
            or (a.finished == b.finished and a.status == b.status and a.signal == b.signal)
        )
end

local function no_sessions(err)
    return err == "tmux: no sessions"
        or err:match("^tmux: no server running on ")
        or err:match("^tmux: error connecting to .* %(No such file or directory%)$")
end

local function discover(owner, prefix, socket, found, diagnostics)
    local output, err = run({
        "-N",
        "list-panes",
        "-a",
        "-F",
        format,
        "-f",
        "#{m:" .. prefix .. "*,#{session_name}}",
    }, socket)
    if not output then
        if no_sessions(err) then
            return true
        end
        return nil, err
    end

    for line in output:gmatch("[^\n]+") do
        local value, claimed_owner = record(line, prefix)
        if not value and (not owner or not claimed_owner or claimed_owner == owner) then
            diagnostics[#diagnostics + 1] =
                "skipped a malformed or unowned terminal in the managed tmux server"
        elseif value and (not owner or value.owner == owner) then
            found[#found + 1] = value
        end
    end
    return true
end

function M.discover(owner, explicit)
    local uid = uv.getuid and uv.getuid()
    if not uid then
        if explicit then
            return nil, "persistent terminals require a local Unix session store"
        end
        return {}, nil, {}
    end
    local namespace, namespace_err = store_namespace()
    if not namespace then
        return nil, namespace_err
    end
    local found, diagnostics = {}, {}
    if explicit or not server_missing() then
        local ok, err = discover(owner, "sess-v2-" .. namespace .. "-", nil, found, diagnostics)
        if not ok then
            return nil, err
        end
    end
    local socket, err = legacy_socket(uid, namespace)
    if socket then
        local ok
        ok, err = discover(owner, legacy_prefix, socket, found, diagnostics)
        if not ok then
            diagnostics[#diagnostics + 1] = "could not read legacy persistent terminals: " .. err
        end
    elseif err then
        diagnostics[#diagnostics + 1] = err
    end
    return found, nil, diagnostics
end

local function resolve_endpoint(expected)
    local namespace, err = store_namespace()
    if not namespace then
        return nil, err
    end
    local changed = "persistent terminal is missing or changed: " .. expected.id
    if type(expected.pane) ~= "string" or not expected.pane:match("^%%%d+$") then
        return nil, changed
    end
    if expected.legacy then
        local uid = uv.getuid and uv.getuid()
        local socket
        if uid then
            socket, err = legacy_socket(uid, namespace)
        end
        if not socket then
            return nil, err or changed
        end
        return legacy_prefix, nil, socket
    end
    return "sess-v2-" .. namespace .. "-"
end

local function resolve_query(expected, require_exact_pane)
    local prefix, err, socket = resolve_endpoint(expected)
    if not prefix then
        return nil, err
    end
    -- The directory is the entire payload after the title line, so filename
    -- characters cannot be interpreted as metadata fields or additional panes.
    local payload = format .. "\n" .. pane_title .. "\n#{pane_current_path}"
    if require_exact_pane then
        -- display-message may fall back to another pane when the target is gone.
        local filter = "#{==:#{pane_id}," .. expected.pane .. "}"
        return { "-N", "list-panes", "-a", "-F", payload, "-f", filter }, prefix, socket
    end
    return { "-N", "display-message", "-p", "-t", expected.pane, payload }, prefix, socket
end

local function resolve_output(expected, output, prefix, socket, allow_exiting)
    local line, title, cwd = output:match("^([^\n]+)\n([^\n]*)\n(.*)\n$")
    local value = line and record(line, prefix, allow_exiting and expected.running)
    if value and value.running and not value.pid then
        -- tmux may clear the PID before marking the pane dead. Never return
        -- this as running; only requery a pane whose other identity fields match.
        return nil, same_pane(expected, value)
    end
    if value and M.same(expected, value) and (expected.running or not value.running) then
        value.cwd = absolute_path(cwd)
        value.title = title
        value.flag = socket and "-S" or "-L"
        value.endpoint = socket or server_name()
        return value
    end
end

local function resolve(expected)
    local args, prefix, socket = resolve_query(expected)
    if not args then
        return nil, prefix
    end
    for attempt = 1, 2 do
        local output, err = run(args, socket)
        if not output then
            return nil, err
        end
        local value, exiting = resolve_output(expected, output, prefix, socket, attempt == 1)
        if value then
            return value, nil, socket
        end
        if not exiting then
            break
        end
    end
    return nil, "persistent terminal is missing or changed: " .. expected.id
end

function M.resolve(expected)
    local record, err = resolve(expected)
    return record, err
end

function M.directory_async(expected, callback)
    if not expected.running then
        callback(nil)
        return
    end
    local args, prefix, socket = resolve_query(expected, true)
    if not args then
        callback(nil)
        return
    end
    return invoke_async(argv(args, socket), function(output)
        local value = output and resolve_output(expected, output, prefix, socket)
        callback(value and value.running and value.cwd or nil)
    end)
end

function M.report_pane(socket, pane)
    if type(socket) ~= "string" or type(pane) ~= "string" then
        return nil, "missing tmux socket or pane"
    end
    local stat = uv.fs_lstat(socket)
    if not stat or stat.type ~= "socket" or stat.uid ~= uv.getuid() then
        return nil, "the reported tmux socket is unavailable or untrusted"
    end
    if not pane:match("^%%%d+$") then
        return nil, "invalid reported tmux pane"
    end
    local namespace, err = store_namespace()
    if not namespace then
        return nil, err
    end
    local output, query_err = run({ "-N", "display-message", "-p", "-t", pane, format }, socket)
    local actual = output and record(output:gsub("\n$", ""), "sess-v2-" .. namespace .. "-")
    if not actual or actual.pane ~= pane or not actual.agent_terminal then
        return nil, query_err or "the reported pane does not belong to an enabled Sess terminal"
    end
    return actual
end

function M.check_completion(expected, callback, client_exited)
    local require_exact_pane = expected.interactive and client_exited
    local args, prefix, socket = resolve_query(expected, require_exact_pane)
    if not args then
        callback(false)
        return
    end
    local on_exit = vim.schedule_wrap(function(result)
        if result.code ~= 0 or not result.stdout then
            local err = vim.trim(result.stderr or "")
            local missing = result.code == 1
                and (err == "can't find pane: " .. expected.pane or no_sessions("tmux: " .. err))
            missing = not not missing
            callback(expected.interactive and missing, nil, missing)
            return
        end
        if require_exact_pane and result.stdout == "" then
            callback(true, nil, true)
            return
        end
        local value = resolve_output(expected, result.stdout, prefix, socket)
        local completed = value
            and not value.running
            and (not value.pid or value.pid == expected.pid)
        callback(completed == true, value and value.running and value or nil, true)
    end)
    local started =
        pcall(vim.system, argv(args, socket), { timeout = 3000, env = { LC_ALL = "C" } }, on_exit)
    if not started then
        callback(false)
    end
end

local function client_endpoint(command)
    if type(command) ~= "table" then
        return nil
    end
    local socket, name
    local index = 2
    while type(command[index]) == "string" do
        -- tmux accepts grouped global flags such as -uLname and -uS path.
        local arg, consumed = command[index]:gsub("^%-[2CDlNuUvV]+", "-")
        local flag, value = arg:match("^(-[LSfTc])(.*)$")
        if flag then
            if value == "" then
                index = index + 1
                value = command[index]
                if type(value) ~= "string" then
                    return nil
                end
            end
            if flag == "-S" then
                socket = value
            end
            if flag == "-L" then
                name = value
            end
        elseif arg ~= "-" or consumed == 0 then
            break
        end
        index = index + 1
    end
    if socket then
        return "-S", socket
    end
    if name then
        return "-L", name
    end
end

local function valid_live_endpoint(flag, endpoint)
    if type(endpoint) ~= "string" then
        return false
    end
    if flag == "-S" then
        if endpoint:sub(1, 1) ~= "/" or not uv.getuid then
            return false
        end
        local stat = uv.fs_lstat(endpoint)
        return stat ~= nil and stat.type == "socket" and stat.uid == uv.getuid()
    end
    return flag == "-L"
        and endpoint ~= "."
        and endpoint ~= ".."
        and endpoint:match("^[%w_.-]+$") ~= nil
end

local function client_pane(pid, flag, endpoint)
    if not valid_live_endpoint(flag, endpoint) then
        return nil
    end
    local format = "#{client_pid}|#{pane_id}|#{pane_pid}|#{pane_dead}|#{pid}|#{"
        .. pane_command
        .. "}|"
        .. pane_title
    local output = invoke(
        { "tmux", flag, endpoint, "-N", "list-clients", "-F", format },
        { env = { LC_ALL = "C" } },
        200
    )
    for line in (output or ""):gmatch("[^\n]+") do
        local client, pane, pane_pid, server, name, title =
            line:match("^(%d+)|(%%%d+)|(%d+)|0|(%d+)|([%w._+?-]*)|(.*)$")
        if
            client
            and tonumber(client) == pid
            and tonumber(pane_pid) > 0
            and tonumber(server) > 0
        then
            return {
                pane = pane,
                pid = tonumber(pane_pid),
                server = tonumber(server),
                command = name,
                title = title,
                client = pid,
                flag = flag,
                endpoint = endpoint,
            }
        end
    end
end

function M.client_pane(pid, command)
    local flag, endpoint = client_endpoint(command)
    if flag then
        if flag == "-S" and endpoint:sub(1, 1) ~= "/" then
            local cwd = uv.fs_readlink("/proc/" .. pid .. "/cwd")
            if not cwd or cwd:sub(1, 1) ~= "/" then
                return nil
            end
            endpoint = cwd .. "/" .. endpoint
        end
        return client_pane(pid, flag, endpoint)
    end
    local inherited = (vim.env.TMUX or ""):match("^(.*),%d+,%d+$")
    return (inherited and client_pane(pid, "-S", inherited)) or client_pane(pid, "-L", "default")
end

local live_format = "#{pid}|#{pane_id}|#{pane_pid}|#{pane_dead}|"
    .. "#{s/[^a-z]/?/g:#{=16:pane_program_state}}|"
    .. "#{s/[^A-Za-z0-9._+-]/?/g:#{=33:pane_program_name}}|"
    .. pane_title

function M.capture_live(pane)
    local endpoint, flag = pane.endpoint, pane.flag
    if
        type(pane.pane) ~= "string"
        or not pane.pane:match("^%%%d+$")
        or not valid_live_endpoint(flag, endpoint)
    then
        return nil
    end

    -- The metadata frames bracket the live grid in the same server command
    -- queue. The final frame supplies the title and optional native status.
    local target = pane.pane
    local query = { "display-message", "-p", "-t", target, live_format }
    local args = { "tmux", flag, endpoint, "-u", "-N" }
    vim.list_extend(args, query)
    vim.list_extend(args, { ";", "capture-pane", "-p", "-t", target, ";" })
    vim.list_extend(args, query)
    local chunks, bytes = {}, 0
    local ok, result = pcall(function()
        return vim.system(args, {
            env = { LC_ALL = "C" },
            timeout = 200,
            stderr = false,
            stdout = function(err, data)
                if err then
                    bytes = math.huge
                end
                if not data then
                    return
                end
                bytes = bytes + #data
                if bytes <= 262144 then
                    chunks[#chunks + 1] = data
                end
            end,
        }):wait()
    end)
    if not ok or result.code ~= 0 or bytes > 262144 then
        return nil
    end

    local first, grid, last = table.concat(chunks):match("^([^\n]+)\n(.*)\n([^\n]+)\n$")
    local identity = table.concat({ pane.server, target, pane.pid, 0, "" }, "|")
    if not first or not vim.startswith(first, identity) or not vim.startswith(last, identity) then
        return nil
    end
    if pane.client then
        local current = client_pane(pane.client, flag, endpoint)
        if
            not current
            or current.pane ~= target
            or current.server ~= pane.server
            or current.pid ~= pane.pid
        then
            return nil
        end
    end
    local status, name, title = last:sub(#identity + 1):match("^([^|]*)|([^|]*)|(.*)$")
    if not status then
        return nil
    end
    return grid, title, status, name
end

-- tmux's argv parser treats a trailing semicolon as a command separator.
-- A suffix keeps the opaque values in their arguments. The fixed launcher
-- strips it and invokes the prebuilt shell argument vector.
local launch = [=[
cwd=${1%x}
rc=${2%x}
startup=${3%x}
agent=${4%x}
shift 4
unset NVIM NVIM_LISTEN_ADDRESS
unset SESS_AGENT_ROOT SESS_AGENT_REPORT SESS_AGENT_NVIM SESS_AGENT_BIN
cd "$cwd" || exit 126
count=$#
while [ "$count" -gt 0 ]; do
    arg=${1%x}
    shift
    set -- "$@" "$arg"
    count=$((count - 1))
done
if [ -n "$agent" ]; then
    # Launch only the trusted executable, with no workload arguments. A
    # startup failure falls through to the shell in this same pane.
    "$agent"
    status=$?
    if [ "$status" -eq 0 ] || [ "$status" -gt 128 ]; then
        exit "$status"
    fi
    printf '\nSess: agent exited with status %s; opening a shell.\n' "$status" >&2
fi
case "$startup" in
bash)
    exec "$@" 3<<SESS_BASHRC
$rc
SESS_BASHRC
    ;;
zsh)
    dir=$(mktemp -d "${TMPDIR:-/tmp}/sess-zsh.XXXXXXXXXX") || exit 126
    if ! (umask 077; printf '%s\n' "$rc" > "$dir/.zshrc"); then
        rm -f -- "$dir/.zshrc"
        rmdir -- "$dir"
        exit 126
    fi
    export SESS_SAVED_ZDOTDIR="${ZDOTDIR-}" SESS_HAD_ZDOTDIR="${ZDOTDIR+x}"
    export ZDOTDIR="$dir"
    ;;
esac
exec "$@"
]=]

local env_with_chdir
local function launch_args(cwd, startup, agent)
    if env_with_chdir == nil then
        local ok, supported = pcall(function()
            local process = vim.system({ "/usr/bin/env", "-C", "/", "/bin/sh", "-c", ":" })
            return process:wait(1000).code == 0
        end)
        env_with_chdir = ok and supported
    end

    local args = {
        "/bin/sh",
        "-c",
        launch,
        "sess-terminal",
        cwd .. "x",
        (startup and startup.script or "") .. "x",
        (startup and startup.mode or "") .. "x",
        (agent or "") .. "x",
    }
    if env_with_chdir then
        -- tmux 3.8 can fork from a deleted server cwd. Enter the project before
        -- starting a shell. The "/." keeps a trailing semicolon out of tmux's parser.
        return vim.list_extend({ "/usr/bin/env", "-C", cwd .. "/." }, args)
    end
    return args
end

-- Match the quoting used by Neovim's 'shell' and 'shellcmdflag' options.
local function shell_words(option)
    local words, word, quoted, started = {}, {}, false, false
    local index = 1
    while index <= #option do
        local char = option:sub(index, index)
        local following = option:sub(index + 1, index + 1)
        if char == '"' then
            quoted, started = not quoted, true
        elseif quoted and char == "\\" and (following == "\\" or following == '"') then
            word[#word + 1] = following
            index = index + 1
        elseif not quoted and (char == " " or char == "\t") then
            if started then
                words[#words + 1] = table.concat(word)
                word, started = {}, false
            end
        else
            word[#word + 1], started = char, true
        end
        index = index + 1
    end
    if started then
        words[#words + 1] = table.concat(word)
    end
    return words
end

local function hex(value)
    return (value:gsub(".", function(byte)
        return ("%02x"):format(byte:byte())
    end))
end

function M.allocate_id()
    local random, err = uv.random(16)
    if not random then
        return nil, "cannot generate terminal identity: " .. tostring(err)
    end
    return hex(random)
end

local function should_auto_close(command)
    -- Recognize only a literal leading executable, not shell expansions or wrappers.
    local executable = command:match("^%s*(%S+)")
    if not executable or not executable:match("^[a-zA-Z0-9._+/-]+$") then
        return false
    end
    local name = vim.fs.basename(executable)
    return vim.tbl_contains(opts.get().integrations.tmux.auto_close_commands, name)
end

local function create(owner, cwd, command, shell_args, startup, recovery)
    if not (uv.getuid and uv.getuid()) then
        return nil, "persistent terminals require a local Unix session store"
    end
    if vim.fn.executable("tmux") ~= 1 then
        return nil, "tmux is required for persistent terminals"
    end
    if
        not storage.validate_id(owner)
        or type(cwd) ~= "string"
        or cwd:sub(1, 1) ~= "/"
        or vim.fn.isdirectory(cwd) ~= 1
        or type(command) ~= "string"
        or command:find("\0", 1, true)
    then
        return nil, "persistent terminal requires a valid session, cwd, and command"
    end
    local namespace, err = store_namespace()
    if not namespace then
        return nil, err
    end
    local prefix = "sess-v2-" .. namespace .. "-"
    local id, id_err
    if recovery then
        id = recovery.physical
    else
        id, id_err = M.allocate_id()
    end
    if not id then
        return nil, id_err
    end
    local name = prefix .. id .. "-" .. owner
    local target = "=" .. name .. ":"
    local auto_close = should_auto_close(command)
    -- Set the session's history limit before creating the workload pane.
    -- Keep the initial window alive until the same command queue replaces it.
    local args = {
        "new-session",
        "-dE",
        "-s",
        name,
        "-n",
        bootstrap_window,
        "/bin/sh",
        "-c",
        "exec sleep 60",
    }
    for _, option in ipairs({
        { "status", "off" },
        { "prefix", "None" },
        { "prefix2", "None" },
        { "destroy-unattached", "off" },
        { "detach-on-destroy", "on" },
        { "history-limit", tostring(opts.get().integrations.tmux.history_limit) },
        { "@sess-start-cwd", hex(cwd) },
        { "@sess-interactive", command == "" and "1" or "0" },
        { "@sess-auto-close", auto_close and "1" or "0" },
    }) do
        vim.list_extend(args, { ";", "set-option", "-t", target, option[1], option[2] })
    end
    if recovery then
        vim.list_extend(
            args,
            { ";", "set-option", "-t", target, "@sess-agent-resume", recovery.logical }
        )
        for key, value in pairs({
            SESS_FINISH_ROOT = recovery.root,
            SESS_FINISH_REPORT = recovery.report,
            SESS_FINISH_NVIM = vim.v.progpath,
            SESS_FINISH_SOCKET = M.server_socket(),
        }) do
            -- As with the workload argv, avoid tmux's trailing-semicolon rule.
            vim.list_extend(args, { ";", "set-environment", "-t", target, key, value .. "x" })
        end
    end
    vim.list_extend(args, {
        ";",
        "new-window",
        "-k",
        "-t",
        target .. "{start}",
    })
    vim.list_extend(args, launch_args(cwd, startup, recovery and recovery.executable))
    vim.list_extend(
        args,
        vim.tbl_map(function(arg)
            return arg .. "x"
        end, shell_args)
    )
    vim.list_extend(args, {
        ";",
        "set-option",
        "-w",
        "-t",
        target,
        "remain-on-exit",
        (command ~= "" or recovery) and "on" or "off",
        ";",
        "set-option",
        "-w",
        "-t",
        target,
        "remain-on-exit-format",
        (command == "" or auto_close) and "" or M.completion_prompt,
        ";",
        "set-option",
        "-w",
        "-t",
        target,
        "window-size",
        "smallest",
    })
    if recovery then
        vim.list_extend(args, {
            ";",
            "set-hook",
            "-t",
            target,
            "pane-died",
            [[run-shell -b 'SESS_AGENT_ROOT="${SESS_FINISH_ROOT%x}" SESS_AGENT_NVIM="${SESS_FINISH_NVIM%x}" SESS_AGENT_SOCKET="${SESS_FINISH_SOCKET%x}" "${SESS_FINISH_REPORT%x}" finish "#{pane_id}"]]
                .. (recovery.dismiss and " shell'" or "'"),
        })
    end
    vim.list_extend(args, { ";", "display-message", "-p", "-t", target, format })
    local output, create_err = run(args)
    local value = output and record(vim.trim(output), prefix)
    if value and value.id == id and value.owner == owner then
        return value
    end
    return nil,
        "could not confirm creation of terminal "
            .. id
            .. ": "
            .. (create_err or "unexpected tmux response")
            .. "; check :Sess term: before retrying"
end

local function supports_interactive_startup(name)
    return name == "bash" or name == "zsh" or name == "fish"
end

local function custom_shell_startup(custom, cwd, name, args)
    if not supports_interactive_startup(name) then
        return nil, "custom_shell.shell must be a bash, zsh, or fish executable"
    end

    local source = ""
    if custom.script_file then
        local path = custom.script_file
        if path:sub(1, 1) ~= "/" then
            if type(cwd) ~= "string" or cwd:sub(1, 1) ~= "/" then
                return nil, "custom_shell.script_file requires a valid terminal cwd"
            end
            path = cwd .. "/" .. path
        end
        local stat = uv.fs_stat(path)
        if not stat or stat.type ~= "file" or vim.fn.filereadable(path) ~= 1 then
            return nil, "cannot read custom_shell.script_file: " .. path
        end
        if name == "fish" then
            local quoted = "'" .. path:gsub("\\", "\\\\"):gsub("'", "\\'") .. "'"
            source = ("builtin test -r %s; or exit 126\nbuiltin source %s\n"):format(quoted, quoted)
        else
            local quoted = "'" .. path:gsub("'", "'\\''") .. "'"
            source = ("[[ -r %s ]] || exit 126\nbuiltin source %s\n"):format(quoted, quoted)
        end
    end

    local script = source .. (custom.script or "")
    if name == "bash" then
        vim.list_extend(args, { "--noprofile", "--rcfile", "/dev/fd/3", "-i" })
        return { mode = "bash", script = "exec 3<&-\n" .. script }
    end
    if name == "fish" then
        vim.list_extend(args, { "--no-config", "-i" })
        if script ~= "" then
            vim.list_extend(args, { "-C", script })
        end
        return {}
    end

    -- Zsh has no rcfile flag. Its private .zshrc is already open when it
    -- restores ZDOTDIR and removes the temporary directory.
    vim.list_extend(args, { "-d", "-i" })
    return {
        mode = "zsh",
        script = [=[
if ! command rm -f -- "$ZDOTDIR/.zshrc" || ! command rmdir -- "$ZDOTDIR"; then
    exit 126
fi
if [[ -n "$SESS_HAD_ZDOTDIR" ]]; then
    export ZDOTDIR="$SESS_SAVED_ZDOTDIR"
else
    unset ZDOTDIR
fi
unset SESS_HAD_ZDOTDIR SESS_SAVED_ZDOTDIR
]=] .. script,
    }
end

function M.create(owner, cwd, shell, command, command_flags, recovery)
    if type(command) ~= "string" then
        return nil, "persistent terminal requires a valid shell executable and command"
    end
    local config = opts.get().integrations.tmux
    local custom = config.custom_shell
    local use_custom = custom.shell and (command == "" or config.interactive_commands)
    local shell_args = use_custom and { custom.shell } or shell_words(shell)
    local executable = shell_args[1] and vim.fn.exepath(shell_args[1]) or ""
    if executable == "" then
        return nil,
            use_custom and "cannot find custom_shell.shell: " .. custom.shell
                or "persistent terminal requires a valid shell executable and command"
    end
    shell_args[1] = vim.fn.fnamemodify(executable, ":p")
    local startup
    local name = vim.fs.basename(shell_args[1])
    if use_custom then
        local err
        startup, err = custom_shell_startup(custom, cwd, name, shell_args)
        if not startup then
            return nil, err
        end
        if command ~= "" then
            vim.list_extend(shell_args, { "-c", command })
        end
    elseif command ~= "" then
        if config.interactive_commands and supports_interactive_startup(name) then
            shell_args[#shell_args + 1] = "-i"
        end
        vim.list_extend(shell_args, shell_words(command_flags or "-c"))
        shell_args[#shell_args + 1] = command
    end
    if recovery then
        recovery.dismiss = command == ""
    end
    return create(owner, cwd, command, shell_args, startup, recovery)
end

-- Recheck inside tmux in the same command sequence as the action. Pane IDs
-- alone are reused on restart. The session name includes the creation nonce.
local function guarded_args(actual, action, required_state, socket)
    local condition = "#{==:#{session_name}," .. actual.name .. "}"
    for _, field in ipairs({
        { "session_id", actual.session },
        { "window_id", actual.window },
        { "pid", actual.server },
        { "window_linked", 0 },
        { "window_panes", 1 },
        { "session_windows", 1 },
        { "pane_id", actual.pane },
    }) do
        condition = "#{&&:" .. condition .. ",#{==:#{" .. field[1] .. "}," .. field[2] .. "}}"
    end
    if not actual.legacy then
        condition = "#{&&:" .. condition .. ",#{!=:#{window_name}," .. bootstrap_window .. "}}"
    end
    if required_state == "running" and not actual.running then
        return nil, "persistent terminal has completed: " .. actual.id
    elseif required_state == "completed" and actual.running then
        return nil, "persistent terminal is still running: " .. actual.id
    end
    if actual.running then
        condition = "#{&&:#{==:#{pane_pid}," .. actual.pid .. "}," .. condition .. "}"
        if required_state == "running" then
            condition = "#{&&:#{==:#{pane_dead},0}," .. condition .. "}"
        end
    else
        local expected_exit =
            table.concat({ actual.finished, actual.status or "", actual.signal or "" }, "|")
        local exit_fields = "#{pane_dead_time}|#{pane_dead_status}|#{pane_dead_signal}"
        condition = "#{&&:#{==:" .. exit_fields .. "," .. expected_exit .. "}," .. condition .. "}"
    end
    local marker = "SESS_TARGET_CHANGED_" .. actual.id
    local args = argv({
        "-N",
        "if-shell",
        "-F",
        "-t",
        actual.pane,
        condition,
        action,
        "display-message -p " .. marker,
    }, socket)
    return args, nil, marker
end

local function guarded(expected, action, required_state)
    local actual, err, socket = resolve(expected)
    if not actual then
        return nil, err
    end
    return guarded_args(actual, action, required_state, socket)
end

function M.attach(expected)
    local target = "=" .. expected.name .. ":"
    -- Keep application mouse reporting available through the attached client.
    local action = "set-option -t "
        .. target
        .. " key-table root; set-option -t "
        .. target
        .. " mouse on; attach-session -E -t ="
        .. expected.name
    local args, err = guarded(expected, action, "running")
    return args, err
end

function M.attached(expected, pid)
    local args, err, socket = resolve_query(expected)
    if not args then
        return false, err
    end
    local output, run_err =
        run({ "-N", "list-clients", "-F", "#{client_pid}|#{session_name}|#{pid}" }, socket)
    if not output then
        return false, run_err
    end
    local target = table.concat({ pid, expected.name, expected.server }, "|")
    return vim.list_contains(vim.split(output, "\n", { plain = true }), target)
end

local function execute(expected, action, required_state)
    local args, err, marker = guarded(expected, action, required_state)
    if not args then
        return nil, err
    end
    local output, run_err = invoke(args, { env = { LC_ALL = "C" } })
    if not output then
        return nil, run_err
    end
    if output == marker .. "\n" then
        return nil, "persistent terminal changed: " .. expected.id
    end
    return output
end

function M.retain_on_exit(expected)
    return execute(
        expected,
        "set-option -w -t " .. expected.pane .. " remain-on-exit on",
        "running"
    )
end

local function capture_action(expected, join)
    local limit = opts.get().integrations.tmux.history_limit
    return ("capture-pane -p -e %s-S %d -t %s"):format(join and "-J " or "", -limit, expected.pane)
end

function M.capture(expected)
    return execute(expected, capture_action(expected))
end

local function snapshot_action(expected, wheel, tagged, limit)
    local prefix = tagged and "display-message -p capture; " or ""
    local full_screen = wheel and "display-message -p forward" or prefix .. capture_action(expected)
    if tagged then
        -- Keep coordinates and both representations in the same tmux queue.
        -- The plain capture preserves physical rows; the styled one can reflow.
        prefix = (
            "display-message -p -t %s 'capture #{cursor_x} #{cursor_y} "
            .. "#{pane_width} #{pane_height} #{history_size} #{cursor_character}'; "
            .. "capture-pane -p -S %d -t %s ; "
        ):format(expected.pane, -limit, expected.pane)
    end
    return "if-shell -F -t "
        .. expected.pane
        .. " '#{||:#{alternate_on},#{||:#{pane_in_mode},#{mouse_any_flag}}}'"
        .. " { "
        .. full_screen
        .. " }"
        .. " { "
        .. prefix
        .. capture_action(expected, true)
        .. " }"
end

function M.capture_history(expected)
    return execute(expected, snapshot_action(expected))
end

-- A parsed running record already supplies the identity for the server-side
-- guard. Verify its namespace and fields before interpolating any of them.
local function running_endpoint(expected)
    local prefix, err, socket = resolve_endpoint(expected)
    if not prefix then
        return nil, err
    end
    local id, owner = ownership(type(expected.name) == "string" and expected.name or "", prefix)
    if
        not id
        or id ~= expected.id
        or owner ~= expected.owner
        or type(expected.legacy) ~= "boolean"
        or type(expected.session) ~= "string"
        or not expected.session:match("^%$%d+$")
        or type(expected.window) ~= "string"
        or not expected.window:match("^@%d+$")
        or type(expected.server) ~= "number"
        or not tostring(expected.server):match("^%d+$")
        or type(expected.pid) ~= "number"
        or not tostring(expected.pid):match("^%d+$")
        or expected.running ~= true
    then
        return nil, "invalid running persistent terminal identity"
    end
    return prefix, nil, socket
end

function M.capture_preview_async(expected, callback)
    local prefix, err, socket = running_endpoint(expected)
    if not prefix then
        callback(nil, err)
        return
    end
    local action = "display-message -p capture; " .. capture_action(expected)
    local args, guard_err, marker = guarded_args(expected, action, "running", socket)
    if not args then
        callback(nil, guard_err)
        return
    end
    return invoke_async(args, function(output, run_err)
        if run_err then
            callback(nil, run_err)
        elseif output == marker .. "\n" then
            callback(nil, "persistent terminal changed or has completed: " .. expected.id)
        else
            local content = output and output:match("^capture\n(.*)$")
            callback(content, not content and "tmux did not confirm the capture target" or nil)
        end
    end)
end

local function scrollback_args(expected, wheel)
    local prefix, err, socket = running_endpoint(expected)
    if not prefix then
        return nil, err
    end
    local limit = opts.get().integrations.tmux.history_limit
    local args, guard_err, marker =
        guarded_args(expected, snapshot_action(expected, wheel, true, limit), "running", socket)
    return args, guard_err, marker, limit
end

local function scrollback_output(expected, output, err, marker, limit)
    if not output or output == "forward\n" then
        return nil, err
    end
    if output == marker .. "\n" then
        return nil, "persistent terminal changed or has completed: " .. expected.id
    end
    local content = output:match("^capture\n(.*)$")
    if content then
        return content -- keyboard capture of an application or a pane in copy mode
    end
    local x, y, width, height, history, character, offset =
        output:match("^capture (%d+) (%d+) (%d+) (%d+) (%d+) ([^\n]*)\n()")
    if not offset then
        return nil, "tmux did not confirm the capture target"
    end
    x, y, width, height, history =
        tonumber(x), tonumber(y), tonumber(width), tonumber(height), tonumber(history)
    local rows = {}
    -- Use the physical row count, not a delimiter that pane text could contain.
    for i = 1, height + math.min(limit, history) do
        local eol = output:find("\n", offset, true)
        if not eol then
            return nil, "tmux returned incomplete scrollback"
        end
        rows[i] = output:sub(offset, eol - 1)
        offset = eol + 1
    end
    if offset > #output then
        return nil, "tmux returned incomplete scrollback"
    end
    local anchor = width > 0
            and x <= width
            and y < height
            and {
                rows = rows,
                row = #rows - height + y + 1,
                x = x,
                y = y,
                character = character,
                width = width,
            }
        or nil
    return output:sub(offset), nil, anchor
end

function M.capture_scrollback(expected, wheel)
    local args, err, marker, limit = scrollback_args(expected, wheel)
    if not args then
        return nil, err
    end
    local output, run_err = invoke(args, { env = { LC_ALL = "C" } }, wheel and 100 or nil)
    return scrollback_output(expected, output, run_err, marker, limit)
end

function M.capture_scrollback_async(expected, callback)
    local args, err, marker, limit = scrollback_args(expected, false)
    if not args then
        callback(nil, err)
        return
    end
    invoke_async(args, function(output, run_err)
        callback(scrollback_output(expected, output, run_err, marker, limit))
    end)
end

function M.remove(expected)
    return execute(expected, "kill-session -t =" .. expected.name, "completed")
end

function M.dismiss_completed_shell(pane, socket)
    local args, err, marker =
        guarded_args(pane, "kill-session -t =" .. pane.name, "completed", socket)
    if not args then
        return false, err
    end
    local output, run_err = invoke(args, { env = { LC_ALL = "C" } })
    if output == marker .. "\n" then
        return false, "the completed terminal changed"
    end
    return output ~= nil, run_err
end

return M
