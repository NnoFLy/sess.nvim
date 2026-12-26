if
    vim.uv.os_uname().sysname ~= "Linux"
    or vim.fn.executable("tmux") ~= 1
    or vim.fn.executable("python3") ~= 1
then
    return
end

fixture.setup()
local api = require("sess.api")
local process = require("sess.agent.process_probe")
local probe = require("sess.agent.terminal_probe")
local tmux = require("sess.terminal.tmux")
local cwd = fixture.directory("project")
local _, _, session = api.session.create(cwd)
assert(api.session.load(session.id))

local socket = fixture.root .. "/agent socket"
local function command(...)
    local args = { "tmux", "-S", socket, "-f", "/dev/null", ... }
    local result = vim.system(args, { text = true }):wait(1000)
    assert(result.code == 0, result.stderr)
    return vim.trim(result.stdout)
end
local script = [[
import os, sys, tty

tty.setraw(0)
os.write(1, b"\x1b[?1049h\x1b[2J\x1b[H" + ("› " + sys.argv[1] + "\r\n  Plan mode").encode())
if len(sys.argv) > 2:
    os.write(1, b"\x1b]7501;state=done:app=codex\x07")
states = {b"w": b"working", b"i": b"idle", b"e": b"error", b"d": b"done", b"r": b"clear"}
while True:
    key = os.read(0, 1)
    if key in states:
        os.write(1, b"\x1b]7501;state=" + states[key] + b":app=codex\x07")
    elif key == b"m":
        os.write(1, b"\x1b]7501;state=blocked:app=pi\x07")
    elif key == b"p":
        os.write(1, b"\x1b[2J\x1b[HAnswer these questions\r\n  enter to submit all")
    elif key == b"v":
        os.write(1, b"\x1b[2J\x1b[H" + ("› " + sys.argv[1] + "\r\n  Plan mode").encode())
    elif key == b"s":
        os.write(1, b"\x1b[2J\x1b[H" + (
            "• Working (46s • esc to interrupt)\r\n"
            "  └ Tip: Use the desktop app.\r\n"
            "    A wrapped detail.\r\n\r\n"
            "────────────────────────\r\n› Ask Codex to do anything\r\n"
            "────────────────────────\r\n  Plan mode"
        ).encode())
    elif key == b"t":
        os.write(1, b"\x1b[2J\x1b[HWorking...")
    elif key == b"E":
        os.write(1, b"\x1b[2J\x1b[H" + (
            "── ⠋ Working ───────────\r\n\r\n────────────────────────\r\nmodel"
        ).encode())
    elif key == b"Q":
        os.write(1, b"\x1b[2J\x1b[H" + "❯ Existing draft".encode())
    elif key == b"h":
        os.write(1, b"\x1b[2J\x1b[H" + (
            "› History\r\n• Working (2s • esc to interrupt)"
        ).encode())
    elif key == b"x" or not key:
        os.write(1, b"\x1b[?1049l")
        break
]]
local fixture_agent = fixture.root .. "/codex"
assert(vim.fn.writefile(vim.split(script, "\n", { plain = true }), fixture_agent) == 0)
local function grid(pane)
    return command("capture-pane", "-p", "-t", pane)
end
local function launch(pane, label, initial, agent_name)
    local executable = fixture_agent
    if agent_name then
        executable = fixture.root .. "/" .. agent_name
        assert(vim.fn.writefile(vim.split(script, "\n", { plain = true }), executable) == 0)
    end
    local line = "python3 " .. vim.fn.shellescape(executable) .. " " .. label
    command("send-keys", "-t", pane, "-l", line .. (initial and " initial" or ""))
    command("send-keys", "-t", pane, "Enter")
    assert(vim.wait(1000, function()
        return grid(pane):find("› " .. label, 1, true)
    end, 20))
    local pid = tonumber(command("display-message", "-p", "-t", pane, "#{pane_pid}"))
    local name, run = process.foreground_agent(pid)
    assert(name == (agent_name or "codex") and run)
    return pid, run
end
local function attach(name, endpoint)
    vim.cmd.tabnew()
    local buf = vim.api.nvim_get_current_buf()
    assert(
        vim.fn.jobstart({ "tmux", "-S", endpoint or socket, "attach-session", "-t", "=" .. name }, {
            term = true,
            env = { TERM = "xterm-256color", TMUX = "", TMUX_PANE = "" },
        }) > 0
    )
    return buf
end
local function wait_status(buf, expected, source, pid)
    local last
    assert(
        vim.wait(1600, function()
            local ok, _, value = api.agent.explain(session.id, "terminal:" .. buf)
            last = value
            return ok
                and value.status == expected
                and value.source == source
                and value.identity.pid == pid
        end, 25),
        vim.inspect(last)
    )
    return last
end

local ok, err = xpcall(function()
    local shell = { "bash", "--noprofile", "--norc", "-i" }
    local first = command(
        "new-session",
        "-d",
        "-P",
        "-F",
        "#{pane_id}",
        "-s",
        "test",
        "-c",
        cwd,
        "-x",
        "100",
        "-y",
        "35",
        unpack(shell)
    )
    local first_pid, first_run = launch(first, "First", true)
    local native = command("display-message", "-p", "-t", first, "#{pane_program_state}") == "done"
    if vim.env.SESS_TEST_TMUX_NATIVE == "1" then
        assert(native, "tmux did not expose native status")
    end
    local first_buf = attach("test")
    local second = command(
        "new-session",
        "-d",
        "-P",
        "-F",
        "#{pane_id}",
        "-s",
        "other",
        "-c",
        cwd,
        "-x",
        "100",
        "-y",
        "35",
        unpack(shell)
    )
    local second_pid = launch(second, "Other")
    local second_buf = attach("other")
    command("select-pane", "-t", first, "-T", "Action Required")
    wait_status(first_buf, "idle", "screen", first_pid)
    wait_status(second_buf, "idle", "screen", second_pid)

    local clients = command("list-clients", "-F", "#{client_pid}")
    local pane_shape =
        command("display-message", "-p", "-t", first, "#{pane_width}|#{pane_height}|#{pane_pipe}")
    command("send-keys", "-t", first, "-l", "s")
    wait_status(first_buf, "working", "screen", first_pid)
    wait_status(second_buf, "idle", "screen", second_pid)
    command("send-keys", "-t", first, "-l", "v")
    wait_status(first_buf, "unknown", "screen", first_pid)
    fixture.equal(clients, command("list-clients", "-F", "#{client_pid}"))
    fixture.equal(
        pane_shape,
        command("display-message", "-p", "-t", first, "#{pane_width}|#{pane_height}|#{pane_pipe}")
    )
    command("send-keys", "-t", first, "-l", "p")
    wait_status(first_buf, "blocked", "screen", first_pid)
    command("send-keys", "-t", first, "-l", "t")
    wait_status(first_buf, "working", "screen", first_pid)
    command("send-keys", "-t", first, "-l", "v")
    wait_status(first_buf, "unknown", "screen", first_pid)

    -- A resize and a pane switch on the same client must sample that pane's
    -- live alternate screen. The second terminal stays independent.
    command("resize-window", "-t", first, "-x", "51", "-y", "20")
    local split = command(
        "split-window",
        "-d",
        "-P",
        "-F",
        "#{pane_id}",
        "-t",
        first,
        "-c",
        cwd,
        unpack(shell)
    )
    local split_pid = launch(split, "Split")
    command("select-pane", "-t", split)
    wait_status(first_buf, "idle", "screen", split_pid)
    command("select-pane", "-t", first)
    wait_status(first_buf, "idle", "screen", first_pid)

    -- History above current activity is not a visible composer. A real
    -- composer following this work can support screen-derived completion.
    command("send-keys", "-t", first, "-l", "h")
    wait_status(first_buf, "working", "screen", first_pid)
    command("send-keys", "-t", first, "-l", "v")
    wait_status(first_buf, "done", "screen", first_pid)
    assert(api.agent.focus(session.id, "terminal:" .. first_buf))
    wait_status(first_buf, "idle", "screen", first_pid)

    do
        -- Stock tmux exercises the real grid and process checks above.
        -- Inject the optional fields at the capture boundary on older servers.
        local simulated, unavailable
        if not native then
            simulated = { state = "done", app = "codex" }
        end
        local capture = tmux.capture_live
        tmux.capture_live = function(pane)
            if pane.pane == first and unavailable then
                return nil
            end
            local output, title, state, app = capture(pane)
            if pane.pane == first and simulated then
                state, app = simulated.state, simulated.app
            end
            return output, title, state, app
        end
        local states = { w = "working", i = "idle", m = "blocked", e = "error", r = "", d = "done" }
        local function send(key)
            if simulated and states[key] then
                simulated.state, simulated.app = states[key], key == "m" and "pi" or "codex"
            end
            command("send-keys", "-t", first, "-l", key)
        end
        local source = "tmux-program-status"
        send("w")
        wait_status(first_buf, "working", source, first_pid)
        wait_status(second_buf, "idle", "screen", second_pid)
        send("i")
        wait_status(first_buf, "idle", source, first_pid)
        send("p")
        wait_status(first_buf, "blocked", "screen", first_pid)
        send("v")
        wait_status(first_buf, "idle", source, first_pid)
        send("m")
        wait_status(first_buf, "idle", "screen", first_pid)
        send("e")
        local failure = wait_status(first_buf, "unknown", source, first_pid)
        assert(vim.tbl_contains(failure.diagnostics, "terminal program reported an error"))
        send("r")
        wait_status(first_buf, "idle", "screen", first_pid)
        send("d")
        wait_status(first_buf, "done", source, first_pid)
        local detector = require("sess.agent.discovery")
        local function completion(buf)
            return assert(detector.explain(buf, "codex")).observation.completion
        end
        local alternate_endpoint = vim.fs.dirname(socket) .. "/./" .. vim.fs.basename(socket)
        local duplicate_buf = attach("test", alternate_endpoint)
        wait_status(duplicate_buf, "done", source, first_pid)
        local first_completion, duplicate_completion =
            completion(first_buf), completion(duplicate_buf)
        assert(first_completion.run and first_completion.revision)
        fixture.equal(first_completion.run, duplicate_completion.run)
        fixture.equal(first_completion.revision, duplicate_completion.revision)
        local old_epoch = first_completion.epoch
        unavailable = true
        wait_status(first_buf, "unknown", "unknown", first_pid)
        unavailable = false
        wait_status(first_buf, "done", source, first_pid)
        assert(
            completion(first_buf).epoch ~= old_epoch,
            "a capture failure must reset the notification baseline"
        )

        -- Visiting one client does not dismiss a native report. Explicit
        -- acknowledgement, however, dismisses this exact shared occurrence.
        local function alias_status(options)
            return assert(detector.explain(duplicate_buf, "codex", options)).observation.state
        end
        fixture.equal("done", alias_status({ cache = true }))
        local listed, list_err, entries = api.agent.list_live()
        assert(listed, list_err)
        local entry
        for _, candidate in ipairs(entries) do
            if candidate.agent.target.bufnr == first_buf then
                entry = candidate
                break
            end
        end
        assert(entry and entry.agent.status == "done" and entry.agent.seen == true)
        local acknowledged, ack_err, changed = api.agent.acknowledge_live(entry)
        assert(acknowledged and changed, ack_err)
        fixture.equal("idle", alias_status({ cache = true }))
        fixture.equal("idle", alias_status({ cache = false, fresh = true }))
        wait_status(first_buf, "idle", source, first_pid)
        unavailable = true
        wait_status(duplicate_buf, "unknown", "unknown", first_pid)
        unavailable = false
        wait_status(duplicate_buf, "idle", source, first_pid)
        send("w")
        wait_status(duplicate_buf, "working", source, first_pid)
        send("d")
        wait_status(duplicate_buf, "done", source, first_pid)
        wait_status(first_buf, "done", source, first_pid)
        assert(completion(first_buf).revision ~= first_completion.revision)

        -- A recycled server PID with identical pane metadata cannot inherit
        -- the prior server's completion, even if the foreground run matches.
        local generation = process.generation
        local server = tonumber(command("display-message", "-p", "-t", first, "#{pid}"))
        process.generation = function(pid)
            local value = generation(pid)
            return pid == server and value .. "-replacement" or value
        end
        local inherited = wait_status(first_buf, "idle", "screen", first_pid)
        assert(vim.tbl_contains(inherited.diagnostics, "ignored inherited tmux program status"))
        send("w")
        wait_status(first_buf, "working", source, first_pid)
        send("d")
        wait_status(first_buf, "done", source, first_pid)
        send("x")
        assert(vim.wait(1000, function()
            return not process.foreground_agent(first_pid)
        end, 15))
        local _, replacement = launch(first, "Replacement")
        assert(replacement ~= first_run)
        if native then
            fixture.equal(
                "done",
                command("display-message", "-p", "-t", first, "#{pane_program_state}")
            )
        end
        wait_status(first_buf, "idle", "screen", first_pid)
        send("w")
        wait_status(first_buf, "working", source, first_pid)
    end
    command("kill-pane", "-t", first)
    wait_status(first_buf, "idle", "screen", split_pid)
    wait_status(second_buf, "idle", "screen", second_pid)
    assert(probe.job_alive(first_buf))

    -- Substitute a Pi-shaped foreground fixture in an existing client. The
    -- fixture emits no native status, including on tmux builds that support it.
    command("send-keys", "-t", second, "-l", "x")
    assert(vim.wait(1000, function()
        return not process.foreground_agent(second_pid)
    end, 20))
    local pi_pid = launch(second, "Pi", false, "pi")
    local clients_before = command("list-clients", "-F", "#{client_pid}")
    local pane_format = "#{pane_width}|#{pane_height}|#{pane_pipe}|#{pane_program_state}"
    local pane_before = command("display-message", "-p", "-t", second, pane_format)
    assert(vim.endswith(pane_before, "|"), pane_before)
    local pi_win = vim.fn.win_findbuf(second_buf)[1]
    local other_win = vim.fn.win_findbuf(first_buf)[1]
    vim.api.nvim_set_current_win(pi_win)
    command("send-keys", "-t", second, "-l", "E")
    wait_status(second_buf, "working", "screen", pi_pid)
    vim.api.nvim_set_current_win(other_win)

    local snapshot = probe.snapshot
    local buffer_reads = 0
    probe.snapshot = function(buf)
        if buf == second_buf then
            buffer_reads = buffer_reads + 1
            return { complete = true, bottom_lines = { "❯ Out-of-date buffer" } }
        end
        return snapshot(buf)
    end
    wait_status(second_buf, "working", "screen", pi_pid)
    command("send-keys", "-t", second, "-l", "Q")
    local quiet = wait_status(second_buf, "idle", "screen", pi_pid)
    assert(
        vim.tbl_contains(
            quiet.diagnostics,
            "screen cannot distinguish a quiet wait from completion"
        )
    )
    vim.api.nvim_set_current_win(pi_win)
    wait_status(second_buf, "idle", "screen", pi_pid)
    probe.snapshot = snapshot
    fixture.equal(0, buffer_reads)
    fixture.equal(clients_before, command("list-clients", "-F", "#{client_pid}"))
    fixture.equal(pane_before, command("display-message", "-p", "-t", second, pane_format))
end, debug.traceback)
vim.system({ "tmux", "-S", socket, "kill-server" }):wait(1000)
assert(ok, err)
