if
    vim.uv.os_uname().sysname ~= "Linux"
    or vim.fn.executable("tmux") ~= 1
    or vim.fn.executable("bash") ~= 1
    or not vim.uv.fs_access("/etc/machine-id", "r")
then
    return
end

local root = fixture.root
local store = root .. "/store"
local project = fixture.directory("project with spaces;")
local bin = fixture.directory("bin")
local native = fixture.directory("native")
local bash = vim.fn.exepath("bash")
local owner = "recovery"
vim.env.PATH = bin .. ":" .. vim.env.PATH
vim.o.shell = bash .. " --noprofile --norc -i"

assert(require("sess").setup({
    store_path = store,
    smart_auto_load = "none",
    auto_save = false,
    integrations = {
        tmux = { server = "recovery", agent_resume = true, restore_on_reboot = false },
    },
}))

local api = require("sess.api")
local operations = require("sess.terminal.operations")
local tmux = require("sess.terminal.tmux")
local function run_tmux(server, ...)
    return vim.system({ "tmux", "-L", server, ... }, { text = true }):wait(1500)
end

local function tmux_command(server, ...)
    local result = run_tmux(server, ...)
    assert(result.code == 0, result.stderr)
    return result.stdout
end

local function send(pane, keys, server)
    server = server or "recovery"
    tmux_command(server, "send-keys", "-t", pane, "-l", keys)
    tmux_command(server, "send-keys", "-t", pane, "Enter")
end

local function shell(command)
    local ok, err, record = operations.create(command or "")
    assert(ok, err)
    return record
end

local function write(path, lines)
    assert(vim.fn.writefile(lines, path) == 0)
end

local function payload(key, provider, id, path)
    local event
    if provider == "pi" then
        event = "session_start"
    else
        event = "SessionStart"
    end
    write(root .. "/" .. key .. ".json", {
        vim.json.encode({
            hook_event_name = event,
            cwd = project,
            session_id = id,
            session_file = path,
            source = "startup",
            reason = "startup",
        }),
    })
end

local function fake_provider(name)
    local interpreter = native .. "/" .. name
    assert(vim.uv.fs_copyfile(bash, interpreter))
    assert(vim.uv.fs_chmod(interpreter, 493))
    local code = [=[
root=ROOT
report=$SESS_AGENT_REPORT
provider=PROVIDER
case "$provider:$1" in
    claude:--settings|pi:--extension)
        shift 2 ;;
esac
case "$1" in
    --resume)
        printf '%s\n' "$PWD" "$@" >> "$root/claude-launch"
        key="$2"
        ;;
    --session)
        printf '%s\n' "$PWD" "$@" >> "$root/pi-launch"
        key="pi-fork"
        ;;
    *) key="$1" ;;
esac
publish() {
    "$report" "$provider" < "$root/$1.json" > "$root/$1.output" 2>&1
    printf '%s\n' "$?" > "$root/$1.done"
}
publish "$key"
while IFS= read -r action; do
    case "$action" in
        quit) exit ;;
        nested) claude nested ;;
        *) publish "$action" ;;
    esac
done
]=]
    local function quote(value)
        return function()
            return vim.fn.shellescape(value)
        end
    end
    code = code:gsub("ROOT", quote(root)):gsub("PROVIDER", quote(name))
    local path = bin .. "/" .. name
    write(path, vim.split("#!" .. interpreter .. "\n" .. code, "\n", { plain = true }))
    assert(vim.uv.fs_chmod(path, 493))
end

local function report_finished(key, accepted)
    local path = root .. "/" .. key .. ".done"
    assert(
        vim.wait(4000, function()
            local stat = vim.uv.fs_stat(path)
            return stat and stat.size > 0
        end, 30),
        "provider report never finished: " .. key
    )
    local code = tonumber(vim.fn.readfile(path)[1])
    local message = table.concat(vim.fn.readfile(root .. "/" .. key .. ".output"), "\n")
    assert((code == 0) == accepted, ("%s returned %d\n%s"):format(key, code, message))
end

local function find(id)
    local records, err = operations.list()
    assert(records, err)
    for _, record in ipairs(records) do
        if record.id == id then
            return record
        end
    end
end

local function recovery(id)
    local record
    assert(
        vim.wait(4000, function()
            record = find(id)
            return record and record.recovery == "resume"
        end, 40),
        "terminal did not become resumable: " .. vim.inspect(record)
    )
    return record
end

local function wait_for_ref(pane, id)
    local live
    assert(
        vim.wait(4000, function()
            live = find(pane.id)
            return live and live.agent and live.agent.reference and live.agent.reference.id == id
        end, 40),
        "provider conversation was not recorded: " .. vim.inspect(live)
    )
end

local function editor_code(code, server, auto_resume)
    return ([[
    assert(require("sess").setup({
        store_path = vim.env.SESS_TEST_ROOT .. "/store",
        smart_auto_load = "none",
        auto_save = false,
        integrations = {
            tmux = {
                server = %q,
                agent_resume = true,
                agent_resume_on_reboot = %s,
                restore_on_reboot = false,
            },
        },
    }))
    local api = require("sess.api")
    local loaded, err, _, diagnostics = api.session.load("recovery")
    assert(loaded, err)
]]):format(server or "recovery", tostring(auto_resume == true)) .. code
end

local function isolated_editor(code, server, auto_resume)
    return fixture.startup(
        "check(function()\n" .. editor_code(code, server, auto_resume) .. "\nend)"
    )
end

local function race_resume(id)
    local script = root .. "/resume-race.lua"
    local code = [=[
vim.opt.runtimepath:prepend(vim.env.SESS_TEST_REPO)
local ok, err = xpcall(function()
]=] .. editor_code([=[
    local operations = require("sess.terminal.operations")
    local choice = vim.iter(assert(operations.list())):find(function(record)
        return record.id == vim.env.SESS_RECOVERY_SELECTED
    end)
    assert(choice and choice.recovery == "resume")
    local root = vim.env.SESS_TEST_ROOT
    assert(vim.fn.writefile({}, root .. "/ready-" .. vim.env.SESS_RECOVERY_SLOT) == 0)
    assert(vim.wait(5000, function()
        return vim.uv.fs_stat(root .. "/resume-go") ~= nil
    end, 20), "never reached the concurrent Resume barrier")
    local resumed = operations.act("resume", choice, function()
        error("selecting Resume already confirmed the launch")
    end)
    if resumed then
        io.stdout:write("opened\n")
    end
]=]) .. [=[
end, debug.traceback)
if not ok then
    io.stderr:write(err .. "\n")
    vim.cmd("cquit 1")
else
    vim.cmd("qa!")
end
]=]
    write(script, vim.split(code, "\n", { plain = true }))

    local argv = { vim.v.progpath, "--headless", "-u", script, "-i", "NONE", "--noplugin", "-n" }
    local editors = {}
    for slot = 1, 2 do
        editors[slot] = vim.system(argv, {
            text = true,
            env = { SESS_RECOVERY_SELECTED = id, SESS_RECOVERY_SLOT = tostring(slot) },
        })
    end
    local ready = vim.wait(4500, function()
        return vim.uv.fs_stat(root .. "/ready-1") and vim.uv.fs_stat(root .. "/ready-2")
    end, 20)
    write(root .. "/resume-go", {})
    local first, second = editors[1]:wait(6000), editors[2]:wait(6000)
    assert(first.code == 0, first.stderr)
    assert(second.code == 0, second.stderr)
    assert(ready, "both editors must select the same record before attempting Resume")
    assert(
        (first.stdout .. second.stdout):find("opened", 1, true),
        "neither editor opened the terminal"
    )
end

local ok, err = xpcall(function()
    fake_provider("claude")
    fake_provider("codex")
    fake_provider("pi")
    for _, id in ipairs({ "first", "switched", "second", "finished", "background", "no-monitor" }) do
        payload(id, "claude", id)
    end
    payload("duplicate", "claude", "switched")
    payload("nested", "claude", "nested")
    payload("daemon", "codex", "daemon")
    local pi_sessions = fixture.directory("custom pi sessions")
    local pi_session = pi_sessions .. "/session ; fork.jsonl"
    payload("pi-before-fork", "pi", "original-id", pi_sessions .. "/original.jsonl")
    payload("pi-ephemeral", "pi", "ephemeral-id")
    payload("pi-fork", "pi", "fork-id", pi_session)

    assert(api.session.create(project, { id = owner }))
    assert(api.session.load(owner))
    local first = shell("claude first")
    report_finished("first", true)
    local second = shell()
    local finished = shell()
    local pi = shell()
    local ordinary = shell()
    send(first.pane, "switched")
    report_finished("switched", true)
    wait_for_ref(first, "switched")
    send(first.pane, "nested")
    report_finished("nested", false)
    send(first.pane, "quit")
    wait_for_ref(first, "switched")

    send(second.pane, "claude second")
    report_finished("second", true)
    wait_for_ref(second, "second")
    send(finished.pane, "claude finished")
    report_finished("finished", true)
    wait_for_ref(finished, "finished")

    send(ordinary.pane, "claude background </dev/null &")
    report_finished("background", false)
    send(ordinary.pane, "set +m; claude no-monitor </dev/null &")
    report_finished("no-monitor", false)
    send(ordinary.pane, "set -m; " .. vim.fn.shellescape(bin .. "/codex") .. " daemon")
    report_finished("daemon", false)

    send(pi.pane, "pi pi-before-fork")
    report_finished("pi-before-fork", true)
    wait_for_ref(pi, "original-id")
    send(pi.pane, "pi-ephemeral")
    report_finished("pi-ephemeral", true)
    local ephemeral = assert(find(pi.id))
    assert(not ephemeral.agent or not ephemeral.agent.reference)
    send(pi.pane, "pi-fork")
    report_finished("pi-fork", true)
    wait_for_ref(pi, "fork-id")
    isolated_editor([[
    assert(#assert(require("sess.terminal.tmux").discover("recovery")) == 5)
    assert(#vim.api.nvim_list_tabpages() == 6)
]])
    send(finished.pane, "quit")
    local ledger = store .. "/agent-recovery.json"
    assert(
        vim.wait(4000, function()
            local records = vim.json.decode(table.concat(vim.fn.readfile(ledger), "\n"))
            local entry = records.entries[finished.id]
            return entry and entry.state == "ended"
        end, 40),
        "the watcher did not persist provider exit"
    )

    -- A missing pane on the original server is distinct from losing the server.
    tmux_command("recovery", "kill-pane", "-t", second.pane)
    local blocked = assert(find(second.id))
    assert(blocked.recovery ~= "resume")

    isolated_editor(
        [[
    vim.o.shell = vim.fn.exepath("bash") .. " --noprofile --norc -i"
    local ok, err, pane = require("sess.terminal.operations").create("")
    assert(ok, err)
    assert(vim.fn.writefile({ pane.pane }, vim.env.SESS_TEST_ROOT .. "/claim-pane") == 0)
]],
        "recovery-claim"
    )
    send(vim.fn.readfile(root .. "/claim-pane")[1], "claude duplicate", "recovery-claim")
    report_finished("duplicate", true)

    tmux_command("recovery", "kill-server")
    assert(api.session.load(owner))
    isolated_editor(
        [[
    assert(#assert(require("sess.terminal.tmux").discover("recovery")) == 0)
    assert(#vim.api.nvim_list_tabpages() == 1)
]],
        nil,
        true
    )
    assert(
        vim.wait(4000, function()
            local conflict = find(first.id)
            return conflict
                and conflict.recovery == "blocked"
                and conflict.recovery_message:find("already claimed", 1, true)
        end, 40),
        "the conversation's live claim must block a second launch"
    )
    tmux_command("recovery-claim", "kill-server")
    local candidate = recovery(first.id)
    fixture.equal("switched", candidate.agent.reference.id)
    fixture.equal(project, candidate.agent.cwd)
    assert(not find(ordinary.id))
    assert(not find(finished.id) or find(finished.id).recovery ~= "resume")
    assert(assert(find(pi.id)).recovery ~= "resume")

    write(pi_session, { vim.json.encode({ type = "session", id = "unrelated" }) })
    assert(assert(find(pi.id)).recovery ~= "resume")
    write(pi_session, { vim.json.encode({ type = "session", id = "fork-id", version = 3 }) })
    recovery(pi.id)

    local saved = vim.fn.readfile(ledger)
    local prior = vim.json.decode(table.concat(saved, "\n"))
    local entry = prior.entries[first.id]
    local current = assert(require("sess.terminal.linux").process(vim.uv.getpid()))
    entry.workload.server = { pid = current.pid, start = current.start }
    write(ledger, { vim.json.encode(prior) })
    assert(assert(find(first.id)).recovery ~= "resume")
    local boot = entry.host.boot
    entry.host.boot = (boot:sub(1, 1) == "0" and "1" or "0") .. boot:sub(2)
    write(ledger, { vim.json.encode(prior) })
    assert(find(first.id).recovery == "resume")

    write(ledger, { "invalid JSON" })
    local listed, list_err, warnings = operations.list()
    assert(
        (not listed and list_err) or (warnings and #warnings > 0),
        "corrupt recovery data must be reported"
    )
    assert(not operations.act("resume", candidate))
    fixture.equal({ "invalid JSON" }, vim.fn.readfile(ledger))
    write(ledger, saved)

    local storage = require("sess.storage")
    local write_recovery = storage.write_agent_recovery
    storage.write_agent_recovery = function()
        return false, "injected recovery reservation failure"
    end
    local reserved, reservation_err = operations.act("resume", candidate)
    storage.write_agent_recovery = write_recovery
    assert(not reserved and reservation_err:find("injected recovery reservation failure", 1, true))
    fixture.equal({}, assert(tmux.discover(owner, true)))

    local ambiguous = recovery(second.id)
    local resume_tmux = tmux.resume
    tmux.resume = function()
        return nil, "injected ambiguous launch"
    end
    local launched, launch_err = operations.act("resume", ambiguous)
    tmux.resume = resume_tmux
    assert(not launched and launch_err:find("injected ambiguous launch", 1, true))
    fixture.equal("blocked", assert(find(second.id)).recovery)
    assert(not operations.act("resume", ambiguous))
    fixture.equal({}, assert(tmux.discover(owner, true)))

    assert(vim.uv.fs_unlink(root .. "/switched.done"))
    race_resume(first.id)
    operations.act("resume", candidate)
    report_finished("switched", true)
    fixture.equal({ project, "--resume", "switched" }, vim.fn.readfile(root .. "/claude-launch"))
    fixture.equal(1, #assert(tmux.discover(owner, true)))

    local recovery_data = vim.json.decode(table.concat(vim.fn.readfile(ledger), "\n"))
    recovery_data.entries[pi.id].host.boot = entry.host.boot
    write(ledger, { vim.json.encode(recovery_data) })
    assert(vim.uv.fs_unlink(root .. "/pi-fork.done"))
    local assert_no_replacement = [[
        assert(#assert(require("sess.terminal.tmux").discover("recovery", true)) == 1)
    ]]
    isolated_editor(assert_no_replacement)
    write(pi_session, { vim.json.encode({ type = "session", id = "unrelated" }) })
    isolated_editor(assert_no_replacement .. [[
        assert(table.concat(diagnostics, "; "):find("Pi session file header does not match", 1, true))
    ]], nil, true)
    write(pi_session, { vim.json.encode({ type = "session", id = "fork-id", version = 3 }) })
    isolated_editor(
        [[
        assert(#diagnostics == 0, table.concat(diagnostics, "; "))
        local tmux = require("sess.terminal.tmux")
        assert(#assert(tmux.discover("recovery", true)) == 2)
        assert(#vim.api.nvim_list_tabpages() == 3)
        assert(vim.bo.buftype ~= "terminal", "reopening agents must not steal focus")
        assert(api.session.load("recovery"))
        assert(#assert(tmux.discover("recovery", true)) == 2)
    ]],
        nil,
        true
    )
    report_finished("pi-fork", true)
    fixture.equal({ project, "--session", pi_session }, vim.fn.readfile(root .. "/pi-launch"))
    fixture.equal(2, #assert(tmux.discover(owner, true)))

    local resumed = assert(vim.iter(assert(operations.list())):find(function(record)
        return record.running and record.agent and record.agent.reference.id == "switched"
    end))
    assert(operations.act("stop", resumed, function()
        return true
    end))
    assert(operations.act("remove", assert(tmux.resolve(resumed)), function()
        return true
    end))
    assert(api.session.delete(owner, {
        confirm = function()
            return "stop"
        end,
    }))
    assert(#assert(tmux.discover(owner, true)) == 0)
end, debug.traceback)

if not ok then
    for _, pane in ipairs(tmux.discover(owner) or {}) do
        local screen = run_tmux("recovery", "capture-pane", "-p", "-t", pane.pane)
        err = err .. "\n" .. pane.pane .. "\n" .. vim.trim(screen.stdout)
    end
end
run_tmux("recovery", "kill-server")
run_tmux("recovery-claim", "kill-server")
assert(ok, err)
