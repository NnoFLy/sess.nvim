local api = require("sess.api").terminal
local ui = require("sess.ui.terminal")
local workload = require("sess.ui.workload_status")
local equal = fixture.equal

local session = { id = "owner", metadata = { name = "Owner" } }
local function entry(running, status, signal)
    local terminal = {
        id = "deadbeef12345678",
        owner = session.id,
        name = "internal-tmux-name",
        command = "command --secret=personal",
        running = running,
        status = status,
        signal = signal,
        cwd = "/current",
        start_cwd = "/start",
    }
    return {
        kind = "persistent",
        session = session,
        terminal = terminal,
        view = running and "scrollback" or "history",
        proof = {
            owner = session.id,
            identity = { dev = 1, ino = 2 },
            terminal = vim.deepcopy(terminal),
        },
    }
end

local live, clean, failed, signalled, unknown =
    entry(true), entry(false, 0), entry(false, 7), entry(false, 1, 9), entry(false)
local builtin = {
    kind = "builtin",
    session = session,
    terminal = { running = true },
    view = "attached",
    buf = 1,
    job = 2,
    name = "term:///start//12:command --secret=personal",
    proof = { owner = session.id, identity = { dev = 1, ino = 2 }, buf = 1, job = 2 },
}
local function forbid()
    error("rendering must not probe, read output, or run an action")
end
for _, name in ipairs({ "available", "preview", "open", "browse", "stop", "open_history", "remove" }) do
    api[name] = forbid
end

local function actions(selected, expected, default)
    local enabled, primary = {}, {}
    for _, action in ipairs(ui.actions(selected)) do
        if action.available then
            enabled[#enabled + 1] = action.id
            equal(nil, action.reason)
        else
            assert(type(action.reason) == "string")
        end
        if action.default then
            primary[#primary + 1] = action.id
        end
    end
    equal(expected, enabled)
    equal(default and { default } or {}, primary)
end

actions(live, { "open", "inspect", "browse", "stop" }, "open")
actions(clean, { "inspect", "history" }, "history")
local unavailable = vim.deepcopy(clean)
unavailable.can_remove = false
unavailable.remove_unavailable_reason = "test: this workload's identity cannot be verified"
local removed, remove_err = ui.execute(unavailable, "remove")
equal(false, removed)
equal(unavailable.remove_unavailable_reason, remove_err)
actions(builtin, { "open", "inspect" }, "open")
local mutated = vim.deepcopy(live)
mutated.terminal.running = false
actions(mutated, {})
local missing = vim.deepcopy(clean)
missing.proof = nil
actions(missing, {})
local incomplete = vim.deepcopy(clean)
incomplete.proof.identity = {}
actions(incomplete, {})
equal("Focus/Attach", ui.action(live, "open").label)
equal("Browse output", ui.actions(live).browse.label)
equal("Open retained history", ui.actions(clean).history.label)
equal("Focus", ui.actions(builtin).open.label)
equal("Focus/Attach — reconnects without restarting", ui.action_text(ui.action(live, "open")))
equal("Stop — keeps retained history", ui.action_text(ui.action(live, "stop")))
equal("Remove — permanently removes retained history", ui.action_text(ui.action(clean, "remove")))
local ok, err = ui.execute(mutated, "remove")
equal(false, ok)
equal(ui.actions(mutated).remove.reason, err)

for _, item in ipairs({
    { live, "running", "Identifier" },
    { clean, "exit 0", "DiagnosticOk" },
    { failed, "exit 7", "DiagnosticError" },
    { signalled, "signal 9", "DiagnosticError" },
    { unknown, "completed (result unavailable)", "Comment" },
}) do
    equal(item[2], workload.label(item[1]))
    equal(item[3], workload.parts(item[1])[1].highlight)
    equal({}, workload.parts(item[1], nil, 2))
end
equal(nil, workload.parts(failed, { highlights = { failed = false } })[1].highlight)
equal({
    "Terminal: deadbeef",
    "Session: Owner",
    "Directory: /current",
    "Start directory: /start",
    "Workload: signal 9",
    "View: history",
    "Lifetime: retained tmux history; no running workload",
}, ui.details(signalled))
equal({
    "Terminal: Built-in terminal",
    "Session: Owner",
    "Workload: running",
    "View: attached",
    "Lifetime: local Neovim job; does not survive editor exit",
}, ui.details(builtin))
equal(
    "Lifetime: persistent tmux workload; survives editor exit while tmux is running",
    ui.details(live)[7]
)
for _, lines in ipairs({ ui.details(missing), ui.details(live, { unavailable = true }) }) do
    equal("Workload: workload unavailable", lines[#lines - 1])
    equal("Lifetime: unavailable", lines[#lines])
end
equal("Terminal: safe name", ui.details(live, { name = "\27[31msafe\27[0m\nname" })[1])

if vim.uv.fs_stat("/proc/self/stat") and vim.fn.executable("/bin/sh") == 1 then
    local buf = vim.api.nvim_create_buf(false, false)
    local job = vim.api.nvim_buf_call(buf, function()
        return vim.fn.jobstart({ "/bin/sh", "-i" }, { term = true })
    end)
    assert(job > 0)
    local shell = { kind = "builtin", terminal = { running = true }, job = job }
    assert(
        vim.wait(1000, function()
            return workload.label(shell) == "idle"
        end),
        "interactive shell was not recognized as idle"
    )
    equal("sh", workload.process_name(shell))
    vim.fn.chansend(job, "sleep 0.6\n")
    assert(
        vim.wait(500, function()
            return workload.label(shell) == "running" and workload.process_name(shell) == "sleep"
        end),
        "foreground command was marked idle"
    )
    equal("sleep", workload.process_name(shell))
    assert(
        vim.wait(1500, function()
            return workload.label(shell) == "idle"
        end),
        "shell did not return to idle"
    )
    equal(true, shell.terminal.running)
    vim.fn.jobstop(job)
    vim.api.nvim_buf_delete(buf, { force = true })
end

-- Inspection revalidates the selection but never opens it or reads output.
local validate_count = 0
api.available = function(selected, action)
    validate_count = validate_count + 1
    equal(failed, selected)
    equal(nil, action)
    if validate_count == 1 then
        return true
    end
    return false, "stale; refresh and reselect the terminal"
end
local inspected, inspect_err, lines = ui.execute(failed, "inspect")
equal(true, inspected)
equal(nil, inspect_err)
equal(ui.details(failed), lines)
ok, err = ui.execute(failed, "inspect")
equal(false, ok)
equal("stale; refresh and reselect the terminal", err)
equal(2, validate_count)

for id, callback in pairs({ open = "open", history = "open_history", browse = "browse" }) do
    local expected = id == "history" and failed or live
    local called = false
    api[callback] = function(selected)
        equal(expected, selected)
        called = true
        return false, "backend failure", "backend result", { "backend diagnostic" }
    end
    local result, diagnostics
    ok, err, result, diagnostics = ui.execute(expected, id)
    equal(true, called)
    equal(false, ok)
    equal(
        id == "open"
                and "Could not reconnect terminal deadbeef12345678: backend failure; refresh and reselect the terminal to retry"
            or "backend failure",
        err
    )
    equal("backend result", result)
    equal({ "backend diagnostic" }, diagnostics)
end

local prompt
vim.fn.confirm = function(message, buttons, default)
    prompt = { message, buttons }
    equal(2, default)
    assert(not message:find("personal", 1, true))
    return 2
end
api.stop = function(selected, confirm)
    equal(live, selected)
    equal(false, confirm("stop", selected.terminal))
    return true
end
api.remove = function(selected, confirm)
    equal(failed, selected)
    equal(false, confirm("remove", selected.terminal))
    return true
end
assert(ui.execute(live, "stop"))
assert(prompt[1]:find("retained history is kept", 1, true))
assert(prompt[1]:find("deadbeef  running", 1, true))
equal("&Stop\n&Cancel", prompt[2])
failed.can_remove = true -- Simulate a backend that can prove the deletion target.
assert(ui.execute(failed, "remove"))
assert(prompt[1]:find("deadbeef  exit 7", 1, true))
equal("&Remove\n&Cancel", prompt[2])
local shared_prompt = vim.deepcopy(prompt)
assert(ui.remove(failed))
equal(shared_prompt, prompt)
equal(
    "cancel",
    ui.confirm_session({
        operation = "delete",
        session = session,
        terminals = { clean.terminal, failed.terminal, signalled.terminal, unknown.terminal },
    })
)
for _, status in ipairs({ "exit 0", "exit 7", "signal 9", "completed (result unavailable)" }) do
    assert(prompt[1]:find("deadbeef  " .. status, 1, true))
end
equal("&Delete\n&Cancel", prompt[2])

-- The compact preview surfaces live jobs even when discovery listed them last.
local terminals = {}
for i = 1, 11 do
    terminals[i] = { id = ("t%07d"):format(i), running = i == 11, status = 0 }
end
for _, total in ipairs({ 0, 10 }) do
    local no_truncation = vim.list_slice(terminals, 1, total)
    equal(total, #no_truncation)
    equal(
        "cancel",
        ui.confirm_session({
            operation = "delete",
            session = session,
            terminals = no_truncation,
        })
    )
    equal("&Delete\n&Cancel", prompt[2])
    assert(prompt[1]:find(("Persistent terminals: %d (0 running)"):format(total), 1, true))
end

local before = vim.deepcopy(terminals)
local step = 0
vim.fn.confirm = function(message, buttons, default)
    step = step + 1
    if step == 2 then
        equal("&Back to decision\n&Next", buttons)
        equal(1, default)
        assert(message:find("t0000011  running", 1, true))
        return 2
    elseif step == 3 then
        equal("&Back to decision\n&Previous", buttons)
        equal(1, default)
        assert(message:find("t0000010  exit 0", 1, true))
        return 0
    end
    equal("&Delete and stop\n&Cancel\n&Review all", buttons)
    equal(2, default)
    local running = assert(message:find("t0000011  running", 1, true))
    assert(running < assert(message:find("t0000001  exit 0", 1, true)))
    assert(not message:find("t0000010", 1, true))
    assert(message:find("Persistent terminals: 11 (1 running)", 1, true))
    assert(message:find("Restoring the snapshot cannot recover removed terminal history", 1, true))
    return step == 1 and 3 or default
end
equal(
    "cancel",
    ui.confirm_session({ operation = "delete", session = session, terminals = terminals })
)
equal(4, step)
equal(before, terminals)

vim.fn.confirm = function(message, buttons, default)
    equal("&Stop and unload\n&Cancel", buttons)
    equal(2, default)
    assert(message:find("retained history is kept", 1, true))
    return 1
end
equal(
    "stop",
    ui.confirm_session({ operation = "unload", session = session, terminals = { terminals[11] } })
)
