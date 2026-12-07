local storage = require("sess.storage")

local M = { history_limit = 2000 }
local uv = vim.uv
local prefix = "sess-v1-"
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
    "s/[^a-zA-Z0-9._+-]/?/g:pane_current_command",
}, "}|#{")
local format = "#{" .. fields .. "}"

local function socket(create)
    local uid = uv.getuid and uv.getuid()
    if not uid then
        return nil, create and "persistent terminals require a local Unix session store" or nil
    end
    local root = uv.fs_realpath(storage.root())
    if not root then
        return nil, "cannot resolve the persistent terminal store path"
    end

    local dir = "/tmp/sess.nvim-" .. uid
    local stat, err, code = uv.fs_lstat(dir)
    if not stat and code == "ENOENT" and create then
        local _, mkdir_err, mkdir_code = uv.fs_mkdir(dir, 448)
        if mkdir_err and mkdir_code ~= "EEXIST" then
            return nil, mkdir_err
        end
        stat, err, code = uv.fs_lstat(dir)
    end
    if not stat then
        return nil, code ~= "ENOENT" and err or nil
    end
    if stat.type ~= "directory" or stat.uid ~= uid or bit.band(stat.mode, 511) ~= 448 then
        return nil, "untrusted persistent terminal socket directory: " .. dir
    end

    local path = dir .. "/" .. vim.fn.sha256(root):sub(1, 32)
    stat, err, code = uv.fs_lstat(path)
    if stat and (stat.type ~= "socket" or stat.uid ~= uid) then
        return nil, "untrusted persistent terminal socket: " .. path
    end
    if not stat and code ~= "ENOENT" then
        return nil, err
    end
    return (stat or create) and path or nil
end

local function argv(path, args)
    return vim.list_extend({ "tmux", "-S", path, "-f", "/dev/null", "-u" }, args)
end

local function invoke(args, options)
    if vim.fn.executable("tmux") ~= 1 then
        return nil, "tmux is required for persistent terminals"
    end
    local ok, result = pcall(function()
        return vim.system(args, options):wait(3000)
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

local function run(path, args)
    return invoke(argv(path, args), args[1] == "-N" and { env = { LC_ALL = "C" } } or {})
end

local function ownership(name)
    local token, owner = name:match("^" .. vim.pesc(prefix) .. "([0-9a-f]+)%-([%w_-]+)$")
    if token and #token == 32 and storage.validate_id(owner) then
        return token, owner
    end
end

local function record(line)
    local values = vim.split(line, "|", { plain = true })
    local name, session, windows, window, panes, linked, pane, pid, dead, status, signal, finished, server, command =
        unpack(values, 1, 14)
    local token, owner = ownership(name)
    if #values ~= 14 or not token then
        return nil, owner
    end
    if
        windows ~= "1"
        or panes ~= "1"
        or linked ~= "0"
        or not session:match("^%$%d+$")
        or not window:match("^@%d+$")
        or not pane:match("^%%%d+$")
        or (not pid:match("^%d+$") and (dead ~= "1" or pid ~= ""))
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
    }
end

function M.same(a, b)
    return a.name == b.name
        and a.id == b.id
        and a.owner == b.owner
        and a.session == b.session
        and a.window == b.window
        and a.pane == b.pane
        and a.server == b.server
        and (not a.running or not b.running or a.pid == b.pid)
        and (
            a.running
            or b.running
            or (a.finished == b.finished and a.status == b.status and a.signal == b.signal)
        )
end

function M.discover(owner, explicit)
    if explicit and not (uv.getuid and uv.getuid()) then
        return nil, "persistent terminals require a local Unix session store"
    end
    local path, socket_err = socket(false)
    if socket_err then
        return nil, socket_err
    end
    if explicit and vim.fn.executable("tmux") ~= 1 then
        return nil, "tmux is required for persistent terminals"
    end
    if not path then
        return {}, nil, {}
    end
    local output, err = run(path, { "-N", "list-panes", "-a", "-F", format })
    if not output then
        if err == "tmux: no server running on " .. path or err == "tmux: no sessions" then
            return {}, nil, {}
        end
        return nil, err
    end

    local found, diagnostics = {}, {}
    for line in output:gmatch("[^\n]+") do
        local value, claimed_owner = record(line)
        if not value and (not claimed_owner or claimed_owner == owner) then
            diagnostics[#diagnostics + 1] =
                "skipped a malformed or unowned terminal in the managed tmux server"
        elseif value and value.owner == owner then
            found[#found + 1] = value
        end
    end
    return found, nil, diagnostics
end

function M.resolve(expected)
    local path, socket_err = socket(false)
    if path and type(expected.pane) == "string" and expected.pane:match("^%%%d+$") then
        local output, err =
            run(path, { "-N", "display-message", "-p", "-t", expected.pane, format })
        if not output then
            return nil, err
        end
        local line = output:match("^([^\n]+)\n$")
        local value = line and record(line)
        if value and M.same(expected, value) and (expected.running or not value.running) then
            return value
        end
    end
    return nil, socket_err or ("persistent terminal is missing or changed: " .. expected.id)
end

-- tmux's argv parser treats a trailing semicolon as a command separator.
-- A suffix keeps the opaque values in their arguments. The fixed launcher
-- strips it and invokes the prebuilt shell argument vector.
local launch = [=[
cwd=${1%x}
shift
unset NVIM NVIM_LISTEN_ADDRESS
cd "$cwd" || exit 126
count=$#
while [ "$count" -gt 0 ]; do
    arg=${1%x}
    shift
    set -- "$@" "$arg"
    count=$((count - 1))
done
exec "$@"
]=]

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

function M.create(owner, cwd, shell, command, command_flags)
    if vim.fn.executable("tmux") ~= 1 then
        return nil, "tmux is required for persistent terminals"
    end
    local shell_args = shell_words(shell)
    local executable = shell_args[1] and vim.fn.exepath(shell_args[1]) or ""
    if
        not storage.validate_id(owner)
        or type(cwd) ~= "string"
        or cwd:sub(1, 1) ~= "/"
        or vim.fn.isdirectory(cwd) ~= 1
        or type(command) ~= "string"
        or command:find("\0", 1, true)
        or executable == ""
    then
        return nil,
            "persistent terminal requires a valid session, cwd, shell executable, and command"
    end
    shell_args[1] = vim.fn.fnamemodify(executable, ":p")
    if command ~= "" then
        vim.list_extend(shell_args, shell_words(command_flags or "-c"))
        shell_args[#shell_args + 1] = command
    end
    local path, err = socket(true)
    if not path then
        return nil, err
    end
    local random, random_err = uv.random(16)
    if not random then
        return nil, "cannot generate terminal identity: " .. tostring(random_err)
    end
    local id = random:gsub(".", function(byte)
        return ("%02x"):format(byte:byte())
    end)
    local name = prefix .. id .. "-" .. owner
    local args = {
        "set-option",
        "-g",
        "status",
        "off",
        ";",
        "set-option",
        "-g",
        "prefix",
        "None",
        ";",
        "set-option",
        "-g",
        "prefix2",
        "None",
        ";",
        "set-option",
        "-g",
        "default-terminal",
        "screen-256color",
        ";",
        "set-option",
        "-gw",
        "window-size",
        "smallest",
        ";",
        "set-option",
        "-gw",
        "history-limit",
        tostring(M.history_limit),
        ";",
        "set-option",
        "-gw",
        "remain-on-exit",
        "on",
        ";",
        "new-session",
        "-dEP",
        "-F",
        format,
        "-s",
        name,
        "/bin/sh",
        "-c",
        launch,
        "sess-terminal",
        cwd .. "x",
    }
    vim.list_extend(
        args,
        vim.tbl_map(function(arg)
            return arg .. "x"
        end, shell_args)
    )
    local output, create_err = run(path, args)
    local value = output and record(vim.trim(output))
    if value and value.id == id and value.owner == owner then
        return value
    end
    return nil,
        "could not confirm creation of terminal "
            .. id
            .. ": "
            .. (create_err or "unexpected tmux response")
            .. "; check :Sess terms before retrying"
end

-- Recheck inside tmux in the same command sequence as the action. Pane IDs
-- alone are reused on restart. The session name includes the creation nonce.
local function guarded(expected, action, completed)
    local actual, err = M.resolve(expected)
    if not actual then
        return nil, err
    end
    local path, socket_err = socket(false)
    if not path then
        return nil, socket_err or "managed tmux server disappeared"
    end
    local condition = "#{==:#{session_name}," .. actual.name .. "}"
    for _, field in ipairs({
        { "session_id", actual.session },
        { "window_id", actual.window },
        { "pid", actual.server },
        { "window_linked", 0 },
        { "window_panes", 1 },
        { "session_windows", 1 },
    }) do
        condition = "#{&&:" .. condition .. ",#{==:#{" .. field[1] .. "}," .. field[2] .. "}}"
    end
    if completed and actual.running then
        return nil, "persistent terminal is still running: " .. actual.id
    end
    if actual.running then
        condition = "#{&&:#{==:#{pane_pid}," .. actual.pid .. "}," .. condition .. "}"
    else
        local expected_exit =
            table.concat({ actual.finished, actual.status or "", actual.signal or "" }, "|")
        local exit_fields = "#{pane_dead_time}|#{pane_dead_status}|#{pane_dead_signal}"
        condition = "#{&&:#{==:" .. exit_fields .. "," .. expected_exit .. "}," .. condition .. "}"
    end
    local marker = "SESS_TARGET_CHANGED_" .. actual.id
    local args = argv(path, {
        "-N",
        "if-shell",
        "-F",
        "-t",
        actual.pane,
        condition,
        action,
        "display-message -p " .. marker,
    })
    return args, nil, marker
end

function M.attach(expected)
    local args, err = guarded(expected, "attach-session -E -t =" .. expected.name)
    return args, err
end

function M.attached(expected, pid)
    local path, socket_err = socket(false)
    if not path then
        return false, socket_err or "managed tmux server disappeared"
    end
    local output, err =
        run(path, { "-N", "list-clients", "-F", "#{client_pid}|#{session_name}|#{pid}" })
    if not output then
        return false, err
    end
    local target = table.concat({ pid, expected.name, expected.server }, "|")
    return vim.list_contains(vim.split(output, "\n", { plain = true }), target)
end

local function execute(expected, action, completed)
    local args, err, marker = guarded(expected, action, completed)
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

function M.capture(expected)
    return execute(expected, "capture-pane -p -e -S - -t " .. expected.pane)
end

function M.remove(expected)
    return execute(expected, "kill-session -t =" .. expected.name, true)
end

return M
