local M = {}

local agents = {
    amp = "amp", agy = "agy", antigravity = "agy", claude = "claude",
    ["claude-code"] = "claude", cline = "cline", codex = "codex",
    ["codex-cli"] = "codex", copilot = "copilot", cursor = "cursor",
    ["cursor-agent"] = "cursor", devin = "devin", droid = "droid",
    gemini = "gemini", grok = "grok", hermes = "hermes", kilo = "kilo",
    kimi = "kimi", kiro = "kiro", letta = "letta", maki = "maki",
    muse = "muse", omp = "omp", opencode = "opencode",
    ["opencode-cli"] = "opencode", pi = "pi", qoder = "qodercli",
    qodercli = "qodercli", qwen = "qwen",
}

local package_entries = {
    ["/node_modules/@google/gemini-cli/dist/index.js"] = "gemini",
    ["/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"] = "pi",
    ["/node_modules/@earendil-works/pi-coding-agent/dist/cli.js"] = "pi",
    ["/node_modules/@mariozechner/pi-coding-agent/dist/bundle/cli.js"] = "pi",
    ["/node_modules/@mariozechner/pi-coding-agent/dist/cli.js"] = "pi",
}

for _, target in ipairs({
    "aarch64-apple-darwin",
    "x86_64-apple-darwin",
    "aarch64-unknown-linux-musl",
    "x86_64-unknown-linux-musl",
    "aarch64-pc-windows-msvc",
    "x86_64-pc-windows-msvc",
}) do
    agents["codex-" .. target] = "codex"
end

local shells = { bash = true, cmd = true, fish = true, nu = true, powershell = true, pwsh = true, sh = true, zsh = true }
local wrappers = {
    env = true, exec = true, nohup = true, npm = true, npx = true, pnpm = true,
    ruby = true, setsid = true, sudo = true, timeout = true, bun = true,
    deno = true, node = true, python = true, python3 = true,
}
local MAX_TREE_DEPTH = 8
local MAX_VISITED_PROCESSES = 256
local MAX_TMUX_CLIENT_PROBES = 2
local MAX_COMMAND_TOKENS = 64
local MAX_COMMAND_BYTES = 32768
local MAX_TOKEN_BYTES = 4096
local MAX_CHILDREN = 256
local MAX_DIAGNOSTIC_BYTES = 160

local function probe_diagnostic(message)
    message = tostring(message)
    if #message > MAX_DIAGNOSTIC_BYTES then message = message:sub(1, MAX_DIAGNOSTIC_BYTES) end
    return message
end

local function basename(value)
    value = value:gsub("\\", "/")
    return value:match("([^/]+)$") or value
end

local function identify_token(value)
    if type(value) ~= "string" or #value > MAX_TOKEN_BYTES then
        return nil
    end
    local path = "/" .. value:gsub("\\", "/"):lower()
    for entry, agent in pairs(package_entries) do
        if path:sub(-#entry) == entry then
            return agent
        end
    end
    local command = basename(path)
    local opts = require("sess.api.opts")
    if opts.agent_program(command) then
        return command
    end
    for _, extension in ipairs({ "%.cmd$", "%.exe$", "%.bat$", "%.js$", "%.mjs$", "%.cjs$" }) do
        command = command:gsub(extension, "")
    end
    return agents[command]
end

function M.identify(value)
    if type(value) ~= "string" or #value > MAX_TOKEN_BYTES then
        return nil
    end
    return identify_token(value:match("^%s*([^%s%z]+)"))
end

local function values(command, allow_prefix)
    if type(command) == "table" then
        local result = {}
        local bytes, count = 0, #command
        local function truncated(message)
            return allow_prefix and result or nil, probe_diagnostic(message)
        end
        if count <= MAX_COMMAND_TOKENS then
            for key in pairs(command) do
                if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > count then
                    return nil, probe_diagnostic("process command argv is malformed")
                end
            end
        elseif not allow_prefix then
            return truncated("process command argv was truncated")
        end
        for index = 1, math.min(count, MAX_COMMAND_TOKENS) do
            local value = command[index]
            if type(value) ~= "string" then
                return nil, probe_diagnostic("process command argv contains a malformed token")
            end
            bytes = bytes + #value
            if #value > MAX_TOKEN_BYTES then
                return truncated("process command argv token is too long")
            end
            if bytes > MAX_COMMAND_BYTES then
                return truncated("process command argv was truncated")
            end
            result[#result + 1] = value
        end
        if count > MAX_COMMAND_TOKENS then
            return truncated("process command argv was truncated")
        end
        return result
    end
    if type(command) ~= "string" then
        return nil, probe_diagnostic("process command line is malformed")
    end
    if #command > MAX_COMMAND_BYTES then
        return nil, probe_diagnostic("process command line was truncated")
    end
    local result = {}
    local bytes = 0
    for value in command:gmatch("[^%z%s]+") do
        if #value > MAX_TOKEN_BYTES then
            return nil, probe_diagnostic("process command token is too long")
        end
        bytes = bytes + #value
        if #result >= MAX_COMMAND_TOKENS or bytes > MAX_COMMAND_BYTES then
            return nil, probe_diagnostic("process command line was truncated")
        end
        result[#result + 1] = value
    end
    return result
end

local function agent_from_parts(parts, incomplete)
    if #parts == 0 then
        return nil, incomplete
    end
    local executable = basename(parts[1]):lower()
    local agent = identify_token(parts[1])
    if agent then return agent end

    -- Shell payloads are opaque text, not argv entries. Looking through them
    -- turns commands such as `sh -c 'echo codex'` into false identities.
    if shells[executable] then return nil end
    if not wrappers[executable] then return nil end

    local function next_command(first, mode)
        local index = first
        local skipped_value = false
        local wrapper_value_options = {
            ["-p"] = true,
            ["--package"] = true,
            ["--prefix"] = true,
            ["--cache"] = true,
            ["--userconfig"] = true,
            ["--registry"] = true,
            ["--node-options"] = true,
        }
        local runtime_value_options = {
            ["-r"] = true,
            ["--require"] = true,
            ["--import"] = true,
            ["--loader"] = true,
            ["--experimental-loader"] = true,
            ["--import-map"] = true,
            ["--config"] = true,
            ["--project"] = true,
        }
        local runtime_payload_options = {
            ["-c"] = true,
            ["-e"] = true,
            ["-m"] = true,
            ["--eval"] = true,
            ["--command"] = true,
            ["--module"] = true,
        }
        while index <= #parts do
            local value = parts[index]
            if value == "--" then return index + 1 end
            if value:match("^[A-Za-z_][A-Za-z0-9_]*=") then
                index = index + 1
            elseif value:sub(1, 1) == "-" then
                if mode == "runtime" and runtime_payload_options[value] then
                    -- Arguments to evaluated code or modules cannot identify a script.
                    return nil
                end
                local requires_value = (mode == "sudo"
                        and (value == "-u" or value == "--user" or value == "-g" or value == "--group"
                            or value == "-C" or value == "--chdir" or value == "-r" or value == "--role"))
                    or (mode == "env" and (value == "-u" or value == "--unset" or value == "-C" or value == "--chdir"))
                    or ((mode == "exec" or mode == "nohup") and (value == "-a" or value == "--argv0"))
                    or ((mode == "package" or mode == "exec") and wrapper_value_options[value])
                    or (mode == "runtime" and runtime_value_options[value])
                if mode == "runtime" and not requires_value then
                    local option, attached = value:match("^([^=]+)=(.*)$")
                    local attached_value = option
                        and attached ~= ""
                        and runtime_value_options[option]
                    local node_flag = executable == "node"
                        and (value == "--no-warnings" or value == "--enable-source-maps")
                    if not attached_value and not node_flag then
                        -- Runtime flags are not executable positions. Unknown
                        -- flags may consume a value, so stop rather than
                        -- inspecting a later token as though it were the script.
                        return nil
                    end
                    index = index + 1
                else
                    index = index + (requires_value and 2 or 1)
                end
            elseif mode == "timeout" and not skipped_value then
                -- timeout's first positional argument is a duration, not a
                -- command. Do not inspect it or later payload text as an argv
                -- command unless a structural command token follows.
                skipped_value = true
                index = index + 1
            else
                return index
            end
        end
        return index
    end

    local command_index
    if executable == "env" then
        command_index = next_command(2, "env")
    elseif executable == "exec" or executable == "nohup" or executable == "setsid" then
        command_index = next_command(2, executable)
    elseif executable == "sudo" then
        command_index = next_command(2, "sudo")
    elseif executable == "timeout" then
        command_index = next_command(2, "timeout")
    else
        -- Runtime and package-manager wrappers identify only their structural
        -- command position, never an arbitrary option value or payload.
        local runtime = executable == "node" or executable == "deno" or executable == "bun"
            or executable == "python" or executable == "python3" or executable == "ruby"
        local package_wrapper = executable == "npm" or executable == "npx" or executable == "pnpm"
        local mode = executable
        if runtime then
            mode = "runtime"
        elseif package_wrapper then
            mode = "package"
        end
        command_index = next_command(2, mode)
    end
    if not command_index then
        return nil
    end
    if command_index > #parts then
        return nil, incomplete
    end

    local candidate = identify_token(parts[command_index])
    if candidate then return candidate end
    -- A nested recognized wrapper (for example `env exec codex`) is safe to
    -- inspect because its command position is still structurally known.
    local nested = basename(parts[command_index]):lower()
    if wrappers[nested] then
        local nested_parts = {}
        for index = command_index, #parts do nested_parts[#nested_parts + 1] = parts[index] end
        return agent_from_parts(nested_parts, incomplete)
    end
    return nil
end

local function command_agent(command, allow_prefix, read_diagnostic)
    local parts, incomplete = values(command, allow_prefix)
    if not parts then
        return nil, incomplete
    end
    return agent_from_parts(parts, incomplete or read_diagnostic)
end

function M.command_agent(command)
    return command_agent(command, false)
end

local function discovery_command_agent(command, read_diagnostic)
    -- Job discovery only needs the structural command position. An oversized
    -- payload after that position does not make the identity probe incomplete.
    -- Foreground verification continues to require fully validated argv.
    return command_agent(command, true, read_diagnostic)
end

local function read_file(path, allow_prefix)
    local fd = vim.uv.fs_open(path, "r", 0)
    if not fd then
        return nil
    end
    local raw = vim.uv.fs_read(fd, MAX_COMMAND_BYTES + 1, 0)
    vim.uv.fs_close(fd)
    if raw and #raw > MAX_COMMAND_BYTES then
        return allow_prefix and raw:sub(1, MAX_COMMAND_BYTES) or nil,
            probe_diagnostic("process file contents were truncated")
    end
    return raw
end

local function read_argv(pid, allow_prefix)
    local raw, diagnostic = read_file("/proc/" .. pid .. "/cmdline", allow_prefix)
    if diagnostic and raw then
        -- Drop any argument cut by the byte limit. A partial script path or
        -- executable name is not evidence of an agent.
        raw = raw:match("^(.*%z)")
    end
    if not raw or raw == "" then
        return nil, diagnostic
    end
    if raw:sub(-1) ~= "\0" then
        return nil, probe_diagnostic("process argv is not NUL-terminated")
    end
    return vim.split(raw:sub(1, -2), "\0", { plain = true }), diagnostic
end

local function valid_pid(pid)
    return type(pid) == "number" and pid % 1 == 0 and pid > 0
end

function M.process(pid)
    if not valid_pid(pid) then
        return nil, probe_diagnostic("process id is malformed")
    end
    local ok, process = pcall(vim.api.nvim_get_proc, pid)
    if ok and type(process) == "table" then
        -- nvim_get_proc() does not expose argv on all supported versions.
        -- Supplement the bounded process record with /proc cmdline when it is
        -- available so wrapper-launched agents can still be identified.
        if process.cmdline == nil and process.cmd == nil then
            local command, read_diagnostic = read_argv(pid, true)
            if command then
                process.cmdline = command
            end
            if read_diagnostic then
                process.cmdline_diagnostic = read_diagnostic
            end
        end
        process.executable = vim.uv.fs_readlink("/proc/" .. pid .. "/exe")
        return process
    end
    local command, read_diagnostic = read_argv(pid, true)
    if not command and read_diagnostic then
        return nil, read_diagnostic
    end
    local executable = vim.uv.fs_readlink("/proc/" .. pid .. "/exe")
    if not command and not executable then
        return nil
    end
    return { cmdline = command, executable = executable, cmdline_diagnostic = read_diagnostic }
end

function M.children(pid)
    if not valid_pid(pid) then return {}, probe_diagnostic("process id is malformed") end
    local ok, children = pcall(vim.api.nvim_get_proc_children, pid)
    if ok and type(children) == "table" and #children > 0 then
        if #children > MAX_CHILDREN then return {}, probe_diagnostic("process child list was truncated") end
        for key in pairs(children) do
            if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > #children then
                return {}, probe_diagnostic("process child list is malformed")
            end
        end
        local result = {}
        for _, child in ipairs(children) do
            if not valid_pid(child) then return {}, probe_diagnostic("process child list is malformed") end
            result[#result + 1] = child
        end
        return result
    end
    local raw, read_diagnostic = read_file("/proc/" .. pid .. "/task/" .. pid .. "/children")
    if read_diagnostic then return {}, read_diagnostic end
    local result = {}
    for token in (raw or ""):gmatch("%S+") do
        if #result >= MAX_CHILDREN then return {}, probe_diagnostic("process child list was truncated") end
        if not token:match("^%d+$") then return {}, probe_diagnostic("process child list is malformed") end
        local child = tonumber(token)
        if not valid_pid(child) then return {}, probe_diagnostic("process child list is malformed") end
        result[#result + 1] = child
    end
    return result
end

local function tty_process(pid)
    if not valid_pid(pid) then
        return nil
    end
    local raw = read_file("/proc/" .. pid .. "/stat")
    -- comm is parenthesized and can itself contain spaces and parentheses.
    local comm, fields
    if raw then
        comm, fields = raw:match("^%d+ %((.*)%) (.+)$")
    end
    if not fields then
        return nil
    end
    local parts = vim.split(fields, " ", { plain = true })
    if parts[1] == "Z" or parts[1] == "X" or not parts[20] or not parts[20]:match("^%d+$") then
        return nil
    end
    return {
        comm = comm,
        state = parts[1],
        group = tonumber(parts[3]),
        session = parts[4],
        tty = parts[5],
        foreground = tonumber(parts[6]),
        start = parts[20],
    }
end

function M.generation(pid)
    local info = tty_process(pid)
    return info and (pid .. ":" .. info.start) or nil
end

-- A process name or a job's launch command alone cannot authorize a PTY
-- response. Resolve a recognized process in the current foreground group.
function M.foreground_agent(pid)
    local owner = tty_process(pid)
    if not owner or owner.tty == "0" or not valid_pid(owner.foreground) then
        return nil
    end
    local visited = 0
    local function find(current, depth)
        if depth > MAX_TREE_DEPTH or visited >= MAX_VISITED_PROCESSES then
            return nil
        end
        visited = visited + 1
        local info = tty_process(current)
        if
            not info
            or info.group ~= owner.foreground
            or info.tty ~= owner.tty
            or info.session ~= owner.session
        then
            return nil
        end
        local executable = vim.uv.fs_readlink("/proc/" .. current .. "/exe")
        local agent = identify_token(executable)
        local runtime = executable and basename(executable)
        if
            not agent
            and (
                runtime == "node"
                or runtime == "bun"
                or runtime == "deno"
                or (runtime and runtime:match("^python%d*%.?%d*$"))
            )
        then
            local args = read_argv(current)
            if args then
                -- Pi sets process.title before negotiation. Node overwrites
                -- argv with that title and NUL padding on Linux.
                if
                    runtime == "node"
                    and info.comm == "pi"
                    and args[1] == "pi"
                    and (not args[2] or args[2] == "")
                then
                    agent = "pi"
                else
                    args[1] = runtime:match("^python") and "python3" or runtime
                    agent = M.command_agent(args)
                end
            end
        end
        if not agent and shells[runtime] then
            -- A shebang-launched executable can have the shell as /proc/exe.
            -- Accept only a literal executable script operand, never -c text.
            local args = read_argv(current)
            local script = args and args[2]
            if script and script:sub(1, 1) == "/" and vim.fn.executable(script) == 1 then
                agent = identify_token(script)
            end
        end
        local verified = tty_process(current)
        if
            agent
            and verified
            and verified.state ~= "T"
            and verified.state ~= "t"
            and verified.start == info.start
            and verified.group == info.group
            and verified.tty == info.tty
            and verified.session == info.session
        then
            return agent, current .. ":" .. info.start
        end
        for _, child in ipairs(M.children(current)) do
            local name, run = find(child, depth + 1)
            if name then
                return name, run
            end
        end
    end
    local agent, run = find(owner.foreground, 0)
    local current = tty_process(pid)
    if
        current
        and current.start == owner.start
        and current.foreground == owner.foreground
        and current.tty == owner.tty
        and current.session == owner.session
    then
        return agent, run, true
    end
end

function M.tree_agent(pid, resolve_client)
    local seen = {}
    local visited = 0
    local diagnostics = {}
    local client_probes = 0
    local function add_diagnostic(message)
        if message and #diagnostics == 0 then
            diagnostics[1] = message
        end
    end
    local function visit(current, depth, follow_client)
        if
            not current
            or seen[current]
            or depth > MAX_TREE_DEPTH
            or visited >= MAX_VISITED_PROCESSES
        then
            return nil
        end
        seen[current] = true
        visited = visited + 1
        local process, process_diagnostic = M.process(current)
        add_diagnostic(process_diagnostic)
        if process then
            local command = process.cmdline or process.cmd
            local agent
            local command_diagnostic = process.cmdline_diagnostic
            if command then
                agent, command_diagnostic = discovery_command_agent(command, command_diagnostic)
            end
            add_diagnostic(command_diagnostic)
            agent = agent or identify_token(process.executable) or identify_token(process.name)
            if agent then
                return agent
            end
            local tmux = (process.executable and basename(process.executable) == "tmux")
                or process.name == "tmux: client"
                or process.name == "tmux"
                or (
                    type(command) == "table"
                    and type(command[1]) == "string"
                    and basename(command[1]) == "tmux"
                )
            if follow_client and tmux and client_probes < MAX_TMUX_CLIENT_PROBES then
                if process.cmdline_diagnostic then
                    -- A partial command line cannot establish the client's socket.
                    add_diagnostic(process.cmdline_diagnostic)
                else
                    client_probes = client_probes + 1
                    local pane = resolve_client(current, command)
                    if pane then
                        -- Follow one client into its active pane. The pane's tree
                        -- can contain another tmux client with a different screen.
                        return visit(pane.pid, depth + 1, false), pane
                    end
                end
            end
        end
        local children, children_diagnostic = M.children(current)
        add_diagnostic(children_diagnostic)
        table.sort(children)
        local unmatched_pane
        for _, child in ipairs(children) do
            local found, pane = visit(child, depth + 1, follow_client)
            if found then
                return found, pane
            end
            unmatched_pane = unmatched_pane or pane
        end
        return nil, unmatched_pane
    end
    local agent, pane = visit(pid, 0, resolve_client ~= nil)
    return agent, diagnostics[1], pane
end

function M.job_agent(job_id, resolve_client)
    if type(job_id) ~= "number" then
        return nil, probe_diagnostic("job id is malformed")
    end
    local diagnostic
    local called, info = pcall(vim.fn.job_info, job_id)
    if called and type(info) == "table" then
        if info.status and info.status ~= "run" and info.status ~= "running" then
            return nil
        end
        local agent, command_diagnostic = discovery_command_agent(info.cmd)
        diagnostic = command_diagnostic
        if agent then
            return agent, diagnostic
        end
    end
    local got_pid, pid = pcall(vim.fn.jobpid, job_id)
    if got_pid and valid_pid(pid) then
        local agent, tree_diagnostic, pane = M.tree_agent(pid, resolve_client)
        return agent, tree_diagnostic or diagnostic, pane
    end
    return nil, diagnostic
end

return M
