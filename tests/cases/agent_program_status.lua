if vim.uv.os_uname().sysname ~= "Linux" or vim.fn.executable("python3") ~= 1 then
    return
end

assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    agent_programs = { ["mapped-agent"] = "Example" },
}))
local api = require("sess.api")
local process = require("sess.agent.process_probe")
local sidebar = require("sess.ui.sidebar")
local _, _, session = api.session.create(fixture.directory("project"))
assert(api.session.load(session.id))

local script = [=[
import os, select, sys, tty

tty.setraw(0)
osc = b"\x1b]7501;"
st = b"\x1b\\"
reports = {
    b"w": b"app=" + os.path.basename(sys.argv[0]).encode() + b":state=working",
    b"i": b"app=codex:state=idle",
    b"d": b"app=codex:state=done",
    b"e": b"app=codex:state=error:msg=c2VjcmV0",
    b"a": b"app=codex:id=startup/trust:state=blocked:kind=permission",
    b"h": b"app=codex:id=startup/hooks:state=blocked",
    b"b": b"id=startup/trust:state=clear",
    b"c": b"id=startup:state=clear",
    b"r": b"state=clear",
    b"m": b"id=startup//trust:state=idle",
    b"n": b"app=pi:state=idle",
    b"f": b"state=idle:msg=Cg",
    b"l": b"state=idle:msg=" + b"Y" * 4100,
    b"u": b"state=working:state=idle",
    b"j": b"app=Example:state=working",
    b"k": b"app=Example:state=done",
}
os.write(1, b"\x1b[2J\x1b[H" + "› Ready\r\n  Plan mode".encode())
with open(sys.argv[2], "ab") as ack:
    ack.write(b"+")
while True:
    key = os.read(0, 1)
    if key in (b"q", b"s"):
        os.write(1, osc + b"?" + (b"\x07" if key == b"q" else st) + b"\x1b[c")
        response = b""
        while not response.endswith(b"c") and select.select([0], [], [], 1)[0]:
            response += os.read(0, 1)
        with open(sys.argv[1], "ab") as log:
            log.write(response + b"\n")
    elif key in reports:
        os.write(1, osc + reports[key] + (b"\x07" if key == b"w" else st))
    elif key == b"y":
        os.execv(sys.executable, [sys.executable, sys.argv[3], *sys.argv[1:]])
    elif key == b"z":
        os.write(1, osc + reports[b"w"] + st + osc + reports[b"d"] + st)
    elif key == b"p":
        os.write(1, b"\x1b[2J\x1b[HAnswer these questions\r\n  enter to submit all")
    elif key == b"v":
        os.write(1, b"\x1b[2J\x1b[H" + "› Ready\r\n  Plan mode".encode())
    elif key == b"x" or not key:
        break
    with open(sys.argv[2], "ab") as ack:
        ack.write(key)
]=]
local path = fixture.root .. "/codex"
local responses = fixture.root .. "/response"
local acknowledgements = fixture.root .. "/ack"
assert(vim.fn.writefile(vim.split(script, "\n", { plain = true }), path) == 0)
local win = vim.api.nvim_get_current_win()
local buf = vim.api.nvim_get_current_buf()
local job = vim.fn.jobstart({ "bash", "--noprofile", "--norc", "-i" }, { term = true })
assert(job > 0)
local pid = vim.fn.jobpid(job)
local function send(input)
    local before = vim.uv.fs_stat(acknowledgements)
    vim.api.nvim_chan_send(job, input)
    assert(
        vim.wait(1600, function()
            local current = vim.uv.fs_stat(acknowledgements)
            return current and current.size > (before and before.size or 0)
        end, 10),
        "PTY helper did not acknowledge input"
    )
end
local function launch(executable)
    send(
        ("python3 %s %s %s %s\n"):format(
            vim.fn.shellescape(executable),
            vim.fn.shellescape(responses),
            vim.fn.shellescape(acknowledgements),
            vim.fn.shellescape(path)
        )
    )
end
launch(path)
local run
assert(
    vim.wait(1000, function()
        local name, key = process.foreground_agent(pid)
        run = key
        return name == "codex" and key ~= nil
    end, 10),
    "the job's foreground Codex process was not verified"
)

local request = send
local reply = "\27]7501;?\27\\"
request("q")
local visible = vim.fn.readfile(responses, "b")[1]
assert(vim.startswith(visible, reply .. "\27[?"), vim.inspect(visible))

local placeholder = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(win, placeholder)
assert(#vim.fn.win_findbuf(buf) == 0)
request("s")
local hidden = vim.fn.readfile(responses, "b")[2]
assert(vim.startswith(hidden, reply .. "\27[?"), vim.inspect(hidden))
vim.api.nvim_win_set_buf(win, buf)

sidebar.configure({ refresh_interval = 60000 })
assert(sidebar.open())
local sidebar_buf = vim.api.nvim_get_current_buf()
sidebar.stop()
local function explain()
    local ok, err, value = api.agent.explain(session.id, "terminal:" .. buf)
    assert(ok, err)
    return value
end
local function status(expected, source)
    local last
    assert(
        vim.wait(1200, function()
            last = explain()
            return last.status == expected and last.source == source
        end, 20),
        vim.inspect(last)
    )
    return last
end

status("idle", "screen")
local refreshes = 0
vim.api.nvim_create_autocmd("User", {
    pattern = "SessAgentProgramStatusChanged",
    callback = function()
        refreshes = refreshes + 1
    end,
})
request("w")
assert(
    vim.wait(1000, function()
        return table
            .concat(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false), "\n")
            :find("working", 1, true)
    end, 20),
    "the Sidebar did not update with polling stopped"
)
status("working", "terminal-osc")
local listed, list_error, rows = api.agent.list(session.id)
assert(listed, list_error)
assert(rows[1].source == "terminal-osc" and rows[1].status_epoch == nil)
for _, key in ipairs({ "w", "w" }) do
    request(key)
    status("working", "terminal-osc")
end
vim.wait(1100, function()
    return false
end, 20)
fixture.equal(1, refreshes)
for _, key in ipairs({ "m", "f" }) do
    request(key)
    assert(vim.wait(1000, function()
        local rejected = explain()
        return rejected.status == "working"
            and vim.tbl_contains(rejected.diagnostics, "malformed terminal program report")
            and not vim.inspect(rejected):find("startup//trust", 1, true)
    end, 20))
    request("w")
    assert(vim.wait(1000, function()
        return not vim.tbl_contains(explain().diagnostics, "malformed terminal program report")
    end, 20))
end
request("l")
status("working", "terminal-osc")
request("n")
assert(vim.wait(1000, function()
    local rejected = explain()
    return rejected.status == "working"
        and vim.tbl_contains(
            rejected.diagnostics,
            "terminal program report does not match the verified foreground run"
        )
end, 20))
request("w")
request("a")
status("blocked", "terminal-osc")
request("h")
request("b")
status("blocked", "terminal-osc")
request("c")
status("working", "terminal-osc")
request("u")
status("idle", "terminal-osc")
request("p")
status("blocked", "screen")
request("v")
status("idle", "terminal-osc")
request("e")
local failure = status("unknown", "terminal-osc")
assert(vim.tbl_contains(failure.diagnostics, "terminal program reported an error"))
assert(not vim.inspect(failure):find("secret", 1, true))
request("a")
status("blocked", "terminal-osc")
request("r")
status("idle", "screen")
request("d")
status("done", "terminal-osc")
local detector = require("sess.agent.discovery")
local function completion()
    return assert(detector.explain(buf, "codex")).observation.completion
end
local reported = completion()
assert(reported.run and reported.revision)
request("a")
status("blocked", "terminal-osc")
fixture.equal(reported, completion())
request("c")
status("done", "terminal-osc")
fixture.equal(reported, completion())
local focused, focus_err, focused_agent = api.agent.focus(session.id, "terminal:" .. buf)
assert(focused, focus_err)
fixture.equal("done", focused_agent.status)
vim.api.nvim_exec_autocmds("FocusGained", {})
status("done", "terminal-osc")
local dismissed, dismiss_err, changed = api.agent.acknowledge(session.id, "terminal:" .. buf)
assert(dismissed and changed, dismiss_err)
local alias = assert(detector.explain(buf, "claude")).observation
assert(alias.state == "idle" and alias.source == "terminal-osc", vim.inspect(alias))
status("idle", "terminal-osc")
request("z")
status("done", "terminal-osc")

-- Guarded actions compare the completion occurrence, not merely the terminal.
local agent_id = "terminal:" .. buf
local function live_done()
    local ok, err, entries = api.agent.list_live()
    assert(ok, err)
    for _, entry in ipairs(entries) do
        if entry.session.id == session.id and entry.agent.id == agent_id then
            fixture.equal("done", entry.agent.status)
            assert(entry.agent.attention_key and entry.agent.attention_token)
            entry.expected_attention = true
            return entry
        end
    end
    error("expected the live native completion")
end
local function next_completion()
    local revision = completion().revision
    request("z") -- working and done arrive without a poll between them.
    assert(vim.wait(1000, function()
        local state = require("sess.agent.program_status").direct_status(buf, job, "codex", run)
        return state and state.state == "done" and state.completion_revision > revision
    end, 10))
end

sidebar.close()
vim.api.nvim_win_set_buf(win, placeholder)
request("w")
status("working", "terminal-osc")
request("d")
status("done", "terminal-osc")
local old = live_done()
assert(old.agent.seen == false and old.agent.state_since)
next_completion()
local ok_stale, stale_err = api.agent.acknowledge_live(old)
assert(not ok_stale and stale_err:find("attention changed", 1, true))
local latest = live_done()
fixture.equal(old.agent.attention_key, latest.agent.attention_key)
assert(latest.agent.attention_token ~= old.agent.attention_token and latest.agent.seen == false)
assert(not api.agent.focus_live(old))
fixture.equal(placeholder, vim.api.nvim_get_current_buf())

-- Failed explicit acknowledgement must leave the selected result unread.
local original_ack = detector.acknowledge
detector.acknowledge = function()
    return false
end
local ok_failed, failed_err = api.agent.acknowledge_live(latest)
detector.acknowledge = original_ack
assert(not ok_failed and failed_err:find("could not be acknowledged", 1, true))
fixture.equal(false, live_done().agent.seen)

-- A parked terminal remains selectable, but a stale target must not load a
-- session. A cancelled load or new completion during load must not reveal it.
local runtime = require("sess.state")
local sessions = require("sess.api.session")
local _, _, other = sessions.create(fixture.directory("other"))
local previous_buf = vim.api.nvim_get_current_buf()
assert(previous_buf ~= buf)
local saved_view = runtime.get_view(session.id)
runtime.set_view(session.id, { buffers = { [buf] = true } })
runtime.set_current_session(other)
local original_load, attempts = sessions.load, 0
sessions.load = function()
    attempts = attempts + 1
    return false, "cancelled by fixture"
end
assert(not api.agent.focus_live(old))
fixture.equal(0, attempts)
local ok_cancelled, cancelled_err = api.agent.focus_live(latest)
assert(not ok_cancelled and cancelled_err == "cancelled by fixture")
fixture.equal(1, attempts)
fixture.equal(false, live_done().agent.seen)
sessions.load = function()
    attempts = attempts + 1
    runtime.set_current_session(session)
    next_completion()
    return true
end
assert(not api.agent.focus_live(latest))
sessions.load = original_load
runtime.set_view(session.id, saved_view)
fixture.equal(2, attempts)
fixture.equal(previous_buf, vim.api.nvim_get_current_buf())
latest = live_done()
assert(latest.agent.seen == false)

local entered, enter_err, entered_agent = api.agent.focus_live(latest)
assert(entered, enter_err)
assert(entered_agent.status == "done" and entered_agent.seen == true)
status("done", "terminal-osc")
local read = live_done()
fixture.equal(latest.agent.attention_token, read.agent.attention_token)
fixture.equal(latest.agent.state_since, read.agent.state_since)
fixture.equal(true, read.agent.seen)
assert(api.agent.focus(session.id, agent_id)) -- Already focused, native remains done.
assert(not api.agent.focus_live(latest), "navigation skips seen done even with the same token")
local ok_ack, ack_err, changed_live = api.agent.acknowledge_live(read)
assert(ok_ack and changed_live, ack_err)
status("idle", "terminal-osc")

vim.api.nvim_chan_send(job, "x")
assert(vim.wait(1000, function()
    return not process.foreground_agent(pid)
end, 10))
launch(path)
assert(vim.wait(1000, function()
    local agent, key = process.foreground_agent(pid)
    return agent == "codex" and key ~= run
end, 10))
status("idle", "screen")
vim.api.nvim_chan_send(job, "x")
assert(vim.wait(1000, function()
    return not process.foreground_agent(pid)
end, 10))

local unknown = fixture.root .. "/unrecognized"
assert(vim.fn.writefile(vim.split(script, "\n", { plain = true }), unknown) == 0)
launch(unknown)
request("q")
local denied = vim.fn.readfile(responses, "b")[3]
assert(vim.startswith(denied, "\27[?"), vim.inspect(denied))
assert(not denied:find(reply, 1, true))

local mapped = fixture.root .. "/mapped-agent"
assert(vim.fn.writefile(vim.split(script, "\n", { plain = true }), mapped) == 0)
vim.api.nvim_chan_send(job, "x")
launch(mapped)
request("w")
assert(explain().source ~= "terminal-osc")
request("j")
local custom = status("working", "terminal-osc")
fixture.equal("mapped-agent", custom.name)
fixture.equal("mapped-agent", process.identify(mapped))
assert(process.identify(mapped .. ".js") == nil)
fixture.equal("codex", process.identify(path .. ".js"))
request("r")
status("unknown", "unknown")
request("k")
status("done", "terminal-osc")
local _, mapped_run = process.foreground_agent(pid)
request("y")
local replacement = status("idle", "screen")
fixture.equal("codex", replacement.name)
local _, replacement_run = process.foreground_agent(pid)
fixture.equal(mapped_run, replacement_run)

local background = fixture.directory("background-agent") .. "/codex"
assert(vim.fn.writefile({ "import time", "time.sleep(5)" }, background) == 0)
local claude = fixture.root .. "/claude"
assert(vim.fn.writefile(vim.split(script, "\n", { plain = true }), claude) == 0)
vim.api.nvim_chan_send(job, "x")
vim.api.nvim_chan_send(job, "python3 " .. vim.fn.shellescape(background) .. " &\n")
assert(vim.wait(1000, function()
    local ok, _, agent = api.agent.explain(session.id, "terminal:" .. buf)
    return ok and agent.name == "codex"
end, 20))
launch(claude)
request("w")
local foreground = status("working", "terminal-osc")
fixture.equal("codex", process.tree_agent(pid))
fixture.equal("claude", foreground.name)
fixture.equal("job-foreground", foreground.identity.source)
vim.api.nvim_chan_send(job, "x")

if vim.fn.executable("node") == 1 then
    local node_script = [[
process.title = "pi";
process.stdin.setRawMode(true);
let input = "";
process.stdin.on("data", (chunk) => {
    input += chunk;
    if (input.startsWith("\x1b]7501;?\x1b\\") && /\x1b\[\?[^c]+c/.test(input)) {
        process.stdout.write("\x1b]7501;state=working:app=pi\x1b\\");
    }
});
process.stdout.write("\x1b]7501;?\x1b\\\x1b[c");
]]
    vim.cmd.tabnew()
    local pi_buf = vim.api.nvim_get_current_buf()
    assert(vim.fn.jobstart({ "node", "-e", node_script }, { term = true }) > 0)
    assert(
        vim.wait(1000, function()
            local ok, _, pi = api.agent.explain(session.id, "terminal:" .. pi_buf)
            return ok and pi.name == "pi" and pi.status == "working" and pi.source == "terminal-osc"
        end, 20),
        "Pi's Node process title did not support native status at startup"
    )
end
