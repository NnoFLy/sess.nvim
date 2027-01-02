fixture.setup()

local api = require("sess.api")
local state = require("sess.state")
local preview = require("telescope._extensions.sess.preview")
local _, err, session = api.session.create(fixture.directory("preview"), { id = "preview" })
assert(session, err)

package.loaded["telescope.finders"] = {}
package.loaded["telescope.previewers"] = {
    new_buffer_previewer = function(options)
        return options
    end,
}

local previewer = assert(preview.new())
local bufnr = vim.api.nvim_create_buf(false, true)
previewer.state = { bufnr = bufnr }
local picker = { previewer = previewer, _sess_context = "term", _sess_context_generation = 1 }

local storage = require("sess.storage")
local root = assert(vim.uv.fs_realpath(storage.root()))
local identity = assert(storage.session_identity(session.id))
local token = string.rep("a", 32)
local record = {
    name = "sess-v2-" .. vim.fn.sha256(root):sub(1, 32) .. "-" .. token .. "-" .. session.id,
    id = token,
    owner = session.id,
    legacy = false,
    session = "$1",
    window = "@2",
    pane = "%3",
    server = 400,
    pid = 500,
    running = true,
}
local function entry(command, fields)
    local terminal = vim.tbl_extend("force", record, { command = command }, fields or {})
    return {
        value = {
            provider = "term",
            data = {
                kind = "persistent",
                session = session,
                terminal = terminal,
                proof = {
                    owner = session.id,
                    identity = identity,
                    terminal = vim.deepcopy(terminal),
                },
            },
        },
    }
end

local calls = {}
local start_error
local executable, system = vim.fn.executable, vim.system
local tmux_available = true
vim.fn.executable = function(name)
    if name == "tmux" then
        return tmux_available and 1 or 0
    end
    return executable(name)
end
vim.system = function(args, options, done)
    assert(type(done) == "function", "terminal preview must not use a synchronous tmux call")
    if start_error then
        error(start_error)
    end
    local call = { args = args, options = options, done = done }
    calls[#calls + 1] = call
    -- No wait method: a pending subprocess must not block selection.
    return {
        kill = function(_, signal)
            fixture.equal(15, signal)
            call.killed = true
        end,
    }
end

local function text()
    return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

local function select(value)
    previewer.define_preview(previewer, value, { picker = picker })
end

local function start(command)
    local count = #calls
    select(entry(command))
    fixture.equal(count + 1, #calls)
    fixture.equal("Loading preview...", text())
    return calls[#calls]
end

local function finish(call, result)
    call.done(result)
    local flushed = false
    vim.schedule(function()
        flushed = true
    end)
    assert(vim.wait(1000, function()
        return flushed
    end))
end

local function captured(output)
    return { code = 0, stdout = "capture\n" .. output }
end

local ok, failure = xpcall(function()
    local first = start("first")
    fixture.equal(3000, first.options.timeout)
    fixture.equal({ "-N", "if-shell", "-F", "-t", "%3" }, vim.list_slice(first.args, 5, 9))
    for _, field in ipairs({
        "session_name",
        "session_id",
        "window_id",
        "#{pid},400",
        "window_linked",
        "window_panes",
        "session_windows",
        "pane_id",
        "#{pane_pid},500",
        "#{pane_dead},0",
        "window_name",
    }) do
        assert(first.args[10]:find(field, 1, true), "missing guard for " .. field)
    end
    assert(first.args[11]:find("capture-pane -p -e ", 1, true))
    local second_entry = entry("second")
    second_entry.value.reported_directory = "/path with spaces/long directory name"
    select(second_entry)
    local second = calls[#calls]
    assert(first.killed)
    finish(second, captured("\27[31mnew output\27[0m\n"))
    local selected = text()
    assert(selected:match("^second\n") and selected:find("\nnew output\n", 1, true))
    assert(selected:find("Reported directory: /path with spaces/long directory name", 1, true))
    assert(selected:find("Lifetime: persistent tmux workload", 1, true))
    finish(first, captured("late selection"))
    fixture.equal(selected, text())

    local burst = {}
    for index = 1, 20 do
        burst[index] = start("selection " .. index)
    end
    assert(not burst[20].killed)
    finish(burst[20], captured("latest burst output"))
    local latest = text()
    assert(latest:match("^selection 20\n") and latest:find("latest burst output", 1, true))
    for index = 19, 1, -1 do
        assert(burst[index].killed)
        finish(burst[index], captured("obsolete burst output"))
    end
    fixture.equal(latest, text())

    local reset = start("reset")
    preview.invalidate(picker)
    assert(reset.killed)
    finish(reset, captured("late reset"))
    fixture.equal("Loading preview...", text())

    local cleared = start("clear")
    preview.clear(picker)
    assert(cleared.killed)
    finish(cleared, captured("late clear"))
    fixture.equal("", text())

    local changed = start("context")
    picker._sess_context_generation = 2
    finish(changed, captured("late context"))
    fixture.equal("Loading preview...", text())

    local replaced = start("session")
    state.set_current_session(session) -- Even replacement with the same ID invalidates a request.
    finish(replaced, captured("late session"))
    assert(text():find("Preview unavailable", 1, true))
    assert(not text():find("late session", 1, true))

    local closed = start("close")
    picker._sess_picker_closed = true
    preview.invalidate(picker)
    assert(closed.killed)
    finish(closed, captured("late close"))
    fixture.equal("Loading preview...", text())
    picker._sess_picker_closed = false

    local timed_out = start("timed out")
    finish(timed_out, { code = 124 })
    assert(text():find("Output unavailable: tmux: exit 124", 1, true))

    local failed = start("failed")
    finish(failed, { code = 1, stderr = " no server running \n", stdout = "capture\nuntrusted" })
    assert(text():find("Output unavailable: tmux: no server running", 1, true))
    local failed_text = text()
    assert(failed_text:find("Workload: workload unavailable", 1, true))
    assert(failed_text:find("Lifetime: unavailable", 1, true))
    assert(failed_text:find("Refresh and reselect the terminal to retry.", 1, true))
    assert(not failed_text:find("Workload: running", 1, true))
    assert(not failed_text:find("Workload: completed", 1, true))
    assert(not text():find("untrusted", 1, true))

    local unconfirmed = start("unconfirmed")
    finish(unconfirmed, { code = 0, stdout = "untrusted\n" })
    assert(text():find("Output unavailable: tmux did not confirm the capture target", 1, true))

    local stale = start("stale")
    finish(stale, { code = 0, stdout = "SESS_TARGET_CHANGED_" .. token .. "\n" })
    assert(
        text():find("Output unavailable: persistent terminal changed or has completed:", 1, true)
    )

    local count = #calls
    select(entry("invalid", { pid = "invalid" }))
    assert(text():find("Output unavailable: invalid running persistent terminal identity", 1, true))
    fixture.equal(count, #calls)

    tmux_available = false
    select(entry("missing"))
    assert(text():find("Output unavailable: tmux is required for persistent terminals", 1, true))
    fixture.equal(count, #calls)

    tmux_available = true
    start_error = "spawn failed"
    select(entry("spawn"))
    assert(text():find("Output unavailable: cannot run tmux:", 1, true))
    assert(text():find(start_error, 1, true))
    local inventory = require("sess.terminal.inventory")
    local preview_async = inventory.preview_async
    inventory.preview_async = function(_, callback)
        callback({ "builtin output" })
    end
    select({
        value = {
            provider = "term",
            data = {
                kind = "builtin",
                name = "terminal",
                session = session,
                terminal = { running = true },
                buf = 1,
                job = 2,
                proof = { owner = session.id, identity = identity, buf = 1, job = 2 },
            },
            reported_directory = "/full built-in path",
        },
    })
    assert(text():find("Last reported directory: /full built-in path", 1, true))
    assert(text():find("Lifetime: local Neovim job; does not survive editor exit", 1, true))

    local live = require("telescope._extensions.sess.providers").by_key.term.details({
        kind = "builtin",
        terminal = { running = true },
        name = "term:///private//321:sh secret-argument",
        session = session,
    })
    assert(not table.concat(live, "\n"):find("secret-argument", 1, true))

    start_error = nil
    inventory.preview_async = preview_async
    local capture = start("before history")
    inventory.preview_async = function()
        error("selecting completed entries must not read output")
    end
    for _, example in ipairs({
        { { status = 0 }, "exit 0" },
        { { status = 8 }, "exit 8" },
        { { signal = 9 }, "signal 9" },
        { {}, "completed (result unavailable)" },
    }) do
        local fields = vim.tbl_extend(
            "force",
            { running = false, start_cwd = "/full retained path" },
            example[1]
        )
        local retained = entry("secret command", fields)
        retained.value.data.view = "history"
        select(retained)
        local rendered = text()
        assert(rendered:find("Workload: " .. example[2], 1, true), rendered)
        assert(rendered:find("View: history", 1, true), rendered)
        assert(
            rendered:find("Lifetime: retained tmux history; no running workload", 1, true),
            rendered
        )
        assert(
            rendered:find("Status source: terminal listing; Inspect to recheck", 1, true),
            rendered
        )
        assert(rendered:find("Start directory: /full retained path", 1, true), rendered)
        assert(not rendered:find("secret command", 1, true), rendered)
    end
    assert(capture.killed)
    local history = text()
    finish(capture, captured("late live preview"))
    fixture.equal(history, text())
    inventory.preview_async = preview_async
end, debug.traceback)
vim.fn.executable, vim.system = executable, system
assert(ok, failure)
