fixture.setup()
local api = require("sess.api")
local storage = require("sess.storage")
local stop = require("sess.terminal.stop")
local tmux = require("sess.terminal.tmux")
local views = require("sess.terminal.views")
local has_tmux = vim.fn.executable("tmux") == 1 and vim.uv.getuid ~= nil

local function list(options)
    local ok, err, entries, diagnostics = api.terminal.list(options)
    assert(ok, err)
    return entries, diagnostics
end

local function find(entries, record)
    return vim.iter(entries):find(function(entry)
        return entry.kind == "persistent" and entry.terminal.id == record.id
    end)
end

local function completed(record)
    local actual
    assert(
        vim.wait(2000, function()
            actual = tmux.resolve(record)
            return actual and not actual.running
        end),
        "expected retained completion"
    )
    return actual
end

local function rejected(action, message)
    local ok, err = action()
    assert(not ok and err and err:find(message, 1, true), tostring(err))
    return err
end

local function respawn(record, command)
    local result =
        vim.system({ "tmux", "-L", "default", "respawn-pane", "-k", "-t", record.pane, command })
            :wait(1000)
    assert(result.code == 0, result.stderr)
end

local function unexpected_effect()
    error("Remove must be refused before confirmation, probing, or changing the workload")
end

local ok, failure = xpcall(function()
    local alpha = fixture.directory("alpha")
    assert(api.session.create(alpha, { id = "alpha", name = "Owner" }))
    vim.cmd.tabnew()
    local builtin = vim.api.nvim_get_current_buf()
    local job = vim.fn.jobstart({ "/bin/sh", "-c", "exec sleep 60" }, { term = true })
    assert(job > 0)
    local entry = list({ completed = true, session = "Owner" })[1]
    fixture.equal(builtin, entry.buf)
    fixture.equal(true, entry.terminal.running)
    fixture.equal("attached", entry.view)
    rejected(function()
        return api.terminal.available(entry, "remove")
    end, "only persistent")
    assert(vim.fn.jobstop(job) == 1)
    assert(vim.fn.jobwait({ job }, 1000)[1] ~= -1)
    fixture.equal({}, list({ completed = true, session = "alpha" }))
    if not has_tmux then
        return
    end

    local function run(command)
        return assert(tmux.create("alpha", alpha, "/bin/sh", command))
    end
    local success = run("printf 'retained successful output\\n'; exit 0")
    local failed = run("printf 'retained failed output\\n'; exit 8")
    local killed = run("kill -KILL $$")
    completed(success)
    completed(failed)
    completed(killed)

    local operations = require("sess.terminal.operations")
    local created, create_err, attached = operations.create("exec sleep 60")
    assert(created, create_err)
    fixture.equal("attached", assert(find(list(), attached)).view)
    local live = run("printf 'live output\\n'; exec sleep 60")
    fixture.equal(nil, assert(find(list(), live)).view)
    fixture.equal(2, #list())
    assert(api.session.create(fixture.directory("beta"), { id = "beta", name = "Other" }))
    fixture.equal({}, list({ completed = true, session = "beta" }))
    rejected(function()
        return api.terminal.list({ completed = true, session = "nonexistent" })
    end, "not found")

    local capture, discover, attach = tmux.capture, tmux.discover, tmux.attach
    tmux.capture = function()
        error("listing must not capture output")
    end
    tmux.attach = function()
        error("history must never attach")
    end
    tmux.discover = function(owner)
        fixture.equal("alpha", owner)
        local records = assert(discover(owner))
        return records, nil, { "partial discovery" }
    end
    local entries, diagnostics = list({ completed = true, session = "Owner" })
    tmux.discover, tmux.capture = discover, capture
    fixture.equal({ "partial discovery" }, diagnostics)
    fixture.equal(5, #entries)
    local good, bad, signalled =
        find(entries, success), find(entries, failed), find(entries, killed)
    fixture.equal(false, good.terminal.running)
    fixture.equal(0, good.terminal.status)
    fixture.equal(8, bad.terminal.status)
    fixture.equal(9, signalled.terminal.signal)
    assert(not find(list(), success))
    assert(api.terminal.available(good, "history"))
    fixture.equal(false, good.can_remove)
    local remove_reason = good.remove_unavailable_reason
    assert(type(remove_reason) == "string" and remove_reason ~= "")
    fixture.equal(
        remove_reason,
        rejected(function()
            return api.terminal.available(good, "remove")
        end, "cannot verify")
    )
    assert(not api.terminal.available(good, "stop"))
    rejected(function()
        return api.terminal.open(good)
    end, "open_history")

    local origin = vim.api.nvim_get_current_win()
    local function keeps_focus(message)
        rejected(function()
            return api.terminal.open_history(good)
        end, message)
        fixture.equal(origin, vim.api.nvim_get_current_win())
        fixture.equal("beta", api.state.current().id)
    end
    tmux.capture = function()
        return nil, "missing output"
    end
    keeps_focus("missing output")
    tmux.capture = function()
        return "bad\0data"
    end
    keeps_focus("corrupt")
    tmux.capture = function()
        return "\27[0m\r\n"
    end
    keeps_focus("no retained terminal output")
    tmux.capture = capture
    assert(api.terminal.open_history(vim.deepcopy(good)))
    fixture.equal("beta", api.state.current().id)
    local history = vim.api.nvim_get_current_buf()
    assert(
        views.is_managed(history) and vim.bo[history].readonly and not vim.bo[history].modifiable
    )
    assert(vim.wait(1000, function()
        return table
            .concat(vim.api.nvim_buf_get_lines(history, 0, -1, false), "\n")
            :find("retained successful output", 1, true)
    end))
    fixture.equal("history", assert(find(list({ completed = true }), success)).view)
    vim.cmd.tabclose()

    local running = assert(find(entries, live))
    assert(api.terminal.available(running, "browse"))
    assert(not api.terminal.available(good, "browse"))
    assert(api.terminal.browse(running))
    fixture.equal("beta", api.state.current().id)
    local output = vim.api.nvim_get_current_buf()
    assert(views.is_managed(output) and vim.bo[output].readonly and not vim.bo[output].modifiable)
    assert(vim.wait(1000, function()
        return table
            .concat(vim.api.nvim_buf_get_lines(output, 0, -1, false), "\n")
            :find("live output", 1, true)
    end))
    fixture.equal("scrollback", assert(find(list(), live)).view)
    vim.cmd.tabclose()
    local browse_gate = fixture.root .. "/browse-finish"
    local browsing =
        run("while [ ! -f " .. vim.fn.shellescape(browse_gate) .. " ]; do sleep 0.02; done")
    local selected_browse = assert(find(list(), browsing))
    local capture_history = tmux.capture_history
    tmux.capture_history = function()
        vim.fn.writefile({}, browse_gate)
        completed(browsing)
        return "output from a job that just completed"
    end
    rejected(function()
        return api.terminal.browse(selected_browse)
    end, "reselect")
    fixture.equal(origin, vim.api.nvim_get_current_win())
    tmux.capture_history, tmux.attach = capture_history, attach
    local terminal_ui = require("sess.ui.terminal")
    assert(
        table
            .concat(terminal_ui.details(running), "\n")
            :find("Lifetime: persistent tmux workload", 1, true)
    )
    assert(api.terminal.stop(running)) -- Omitted confirmation defaults to Cancel.
    assert(api.terminal.stop(running, function(action, actual)
        fixture.equal("stop", action)
        assert(actual.running and actual.id == live.id)
        return false
    end))
    assert(tmux.resolve(live).running)
    local gate = fixture.root .. "/finish"
    local racing =
        run("while [ ! -f " .. vim.fn.shellescape(gate) .. " ]; do sleep 0.02; done; exit 0")
    local selected = assert(find(list(), racing))
    rejected(function()
        return api.terminal.stop(selected, function(_, actual)
            assert(actual.running)
            vim.fn.writefile({}, gate)
            completed(racing)
            return true
        end)
    end, "reselect")
    rejected(function()
        return api.terminal.stop(selected, function()
            error("a stale selection must fail before confirmation")
        end)
    end, "reselect")
    assert(find(list({ completed = true }), racing), "must not remove the newly completed result")

    local replacing = run("exec sleep 60")
    local selected_replacement = assert(find(list(), replacing))
    rejected(function()
        return api.terminal.stop(selected_replacement, function()
            respawn(replacing, "exec sleep 60")
            return true
        end)
    end, "reselect")
    local replacement = assert(find(list(), replacing))
    assert(replacement.terminal.pid ~= replacing.pid)
    local actual_identity = storage.session_identity
    rejected(function()
        return api.terminal.stop(replacement, function()
            storage.session_identity = function()
                return { dev = -1, ino = -1 }
            end
            return true
        end)
    end, "owner changed")
    storage.session_identity = actual_identity
    assert(tmux.resolve(replacement.terminal).running)

    local repeated = run("exit 3")
    completed(repeated)
    local same_exit = assert(find(list({ completed = true }), repeated))
    respawn(repeated, "exit 3")
    local replacement_death = completed(repeated)
    fixture.equal(same_exit.terminal.pane, replacement_death.pane)
    fixture.equal(same_exit.terminal.server, replacement_death.server)
    fixture.equal(3, same_exit.terminal.status)
    fixture.equal(same_exit.terminal.status, replacement_death.status)
    -- Wall-clock seconds can differ on a busy runner. The safety guarantee is
    -- that Remove does not even attempt identity inference, in either case.
    local run_stop, remove, resolve = stop.run, tmux.remove, tmux.resolve
    stop.run, tmux.remove, tmux.resolve = unexpected_effect, unexpected_effect, unexpected_effect
    fixture.equal(false, running.can_remove)
    fixture.equal(remove_reason, running.remove_unavailable_reason)
    same_exit.can_remove = true -- Display data cannot authorize deletion.
    same_exit.remove_unavailable_reason = "caller-supplied reason"
    for _, row in ipairs({ running, same_exit }) do
        local available, availability_err = api.terminal.available(row, "remove")
        fixture.equal(false, available)
        fixture.equal(remove_reason, availability_err)
        fixture.equal(
            remove_reason,
            rejected(function()
                return api.terminal.remove(row, unexpected_effect)
            end, "cannot verify")
        )
    end
    stop.run, tmux.remove, tmux.resolve = run_stop, remove, resolve
    fixture.equal(replacement_death, completed(repeated))
    assert(tmux.resolve(live).running)

    if vim.uv.os_uname().sysname == "Linux" then
        assert(api.terminal.stop(running, function(action, actual)
            fixture.equal("stop", action)
            assert(actual.running and actual.id == live.id)
            return true
        end))
        fixture.equal(9, completed(live).signal)
        local retained = assert(find(list({ completed = true }), live), "Stop retains history")
        local details = table.concat(terminal_ui.details(retained), "\n")
        assert(details:find("Workload: signal 9", 1, true))
        assert(details:find("Lifetime: retained tmux history; no running workload", 1, true))
        fixture.equal(
            "Stop — keeps retained history",
            terminal_ui.action_text(terminal_ui.action(running, "stop"))
        )
        fixture.equal(false, terminal_ui.action(retained, "remove").available)
        assert(not terminal_ui.execute(retained, "remove"))
        assert(find(list({ completed = true }), live), "unavailable Remove must keep history")
    end
    -- Simulate external removal to exercise the history action's stale proof.
    assert(tmux.remove(assert(tmux.resolve(success))))
    assert(not tmux.resolve(success))
    keeps_focus("reselect")

    local attach_gate = fixture.root .. "/attach-finish"
    local attach_race = assert(
        tmux.create(
            "beta",
            vim.fn.getcwd(),
            "/bin/sh",
            "while [ ! -f " .. vim.fn.shellescape(attach_gate) .. " ]; do sleep 0.02; done; exit 0"
        )
    )
    local attach_entry = assert(find(list(), attach_race))
    local confirmed, managed = false, vim.tbl_filter(views.is_managed, vim.api.nvim_list_bufs())
    local tabs = vim.api.nvim_list_tabpages()
    local attached_probe = tmux.attached
    tmux.attached = function(record, pid)
        local attached_now, err = attached_probe(record, pid)
        if attached_now and record.id == attach_race.id and not confirmed then
            confirmed = true
            vim.fn.writefile({}, attach_gate)
            completed(attach_race)
        end
        return attached_now, err
    end
    local attach_error = rejected(function()
        return api.terminal.open(attach_entry)
    end, "reselect")
    tmux.attached = attached_probe
    assert(confirmed, "did not run during the actual attach wait: " .. attach_error)
    fixture.equal(origin, vim.api.nvim_get_current_win())
    fixture.equal(tabs, vim.api.nvim_list_tabpages())
    fixture.equal(managed, vim.tbl_filter(views.is_managed, vim.api.nvim_list_bufs()))
    assert(find(list({ completed = true }), attach_race))
end, debug.traceback)
if has_tmux then
    vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
end
assert(ok, failure)
