vim.o.columns = 120
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    sidebar = { width = 64, refresh_interval = 60, cursor_follow = "none" },
    tabline = { enabled = false },
}))
local sidebar = require("sess.ui.sidebar")
local api = require("sess.api")
local ok, err, first = api.session.create(fixture.directory("first"), { name = "first owner" })
assert(ok, err)
local created, second_err, second =
    api.session.create(fixture.directory("second"), { name = "second owner" })
assert(created, second_err)

local remove_reason = "exact workload identity unavailable; history was kept"
local function persistent(session, id, fields, view)
    local terminal = vim.tbl_extend("force", {
        id = id,
        owner = session.id,
        name = "tmux-" .. id,
        session = "$1",
        window = "@2",
        pane = "%3",
        pid = 123,
        server = 456,
    }, fields)
    return {
        session = session,
        kind = "persistent",
        terminal = terminal,
        view = view,
        can_remove = false,
        remove_unavailable_reason = remove_reason,
        proof = {
            owner = session.id,
            identity = { dev = 1, ino = 2 },
            terminal = vim.deepcopy(terminal),
        },
    }
end
local running = persistent(first, "running1", { running = true }, "detached")
local success = persistent(first, "retained", { running = false, status = 0 }, "history")
local failure = persistent(first, "failed01", { running = false, status = 7 })
local signal = persistent(first, "stopped1", { running = false, signal = 9 })
local unknown = persistent(first, "unknown1", { running = false })
local other = persistent(second, "retained", { running = false, status = 19 })
local calls, actions = {}, {}
local entries = { running, success, failure, signal, unknown, other }
local fail_scope, omit_live
api.terminal.list = function(options)
    local scope = options and options.session and options.session.id
    calls[#calls + 1] = { completed = options and options.completed, session = scope }
    if fail_scope and scope == first.id then
        return false, "scoped history unavailable"
    end
    local items = vim.tbl_filter(function(entry)
        return (entry.terminal.running and not omit_live)
            or (not entry.terminal.running and options and options.completed)
    end, entries)
    -- Return a foreign result too, to exercise sidebar ownership filtering.
    return true,
        nil,
        items,
        options and options.completed and { "incomplete history fixture" } or nil
end
api.terminal.preview = function()
    error("listing and inspection must not capture terminal output")
end
local function action(name, entry)
    actions[#actions + 1] = { name, entry.session.id, entry.terminal.id, entry.terminal.status }
    return true
end
api.terminal.available = function(entry)
    return action("inspect", entry)
end
api.terminal.open = function(entry)
    return action("open", entry)
end
api.terminal.open_history = function(entry)
    return action("history", entry)
end
api.terminal.browse = function(entry)
    return action("browse", entry)
end
api.terminal.stop = function(entry, confirm)
    -- The shared prompt must describe what Stop preserves, with Cancel as default.
    assert(not confirm("stop", entry.terminal))
    return action("stop cancelled", entry)
end
local remove_attempts = 0
api.terminal.remove = function()
    remove_attempts = remove_attempts + 1
    error("Sidebar should not attempt to remove a terminal")
end

assert(sidebar.open())
local buf = vim.api.nvim_get_current_buf()
local function row(text)
    for index, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find(text, 1, true) then
            return index, line
        end
    end
end
local function wait_row(text)
    assert(
        vim.wait(1000, function()
            return row(text) ~= nil
        end),
        text
    )
    return row(text)
end
local function act(key, text)
    local win = vim.fn.bufwinid(buf)
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(win, { wait_row(text), 0 })
    local callback = assert(vim.fn.maparg(key, "n", false, true).callback, key)
    return callback()
end
local function attempt(key, text)
    assert(
        vim.wait(1000, function()
            return act(key, text)
        end),
        key .. " on " .. text
    )
end
local function popup_text()
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(win).relative ~= "" then
            local popup = vim.api.nvim_win_get_buf(win)
            return table.concat(vim.api.nvim_buf_get_lines(popup, 0, -1, false), "\n")
        end
    end
    error("expected a sidebar popup")
end
local function contains(value, needle)
    assert(value:find(needle, 1, true), needle .. " missing from:\n" .. value)
end
local function close_popup()
    assert(vim.fn.maparg("q", "n", false, true).callback())
end
local _, live = wait_row("running1")
assert(not live:find("●", 1, true) and not live:find("○", 1, true))
assert(not live:find("detached", 1, true))
assert(not row("Completed") and not row("retained"))
assert(#actions == 0 and #calls == 1 and not calls[1].completed)

-- Polling, resize, and expansion redraw cached rows without terminal discovery.
assert(act("<Tab>", "first owner"))
assert(not row("running1"))
assert(act("<Tab>", "first owner"))
wait_row("running1")
vim.api.nvim_win_set_width(vim.fn.bufwinid(buf), 56)
vim.api.nvim_exec_autocmds("WinResized", {})
vim.api.nvim_exec_autocmds("User", { pattern = "SessTerminalViewChanged" })
vim.wait(180, function()
    return false
end)
fixture.equal(1, #calls)

attempt("<C-g>", "first owner")
fixture.equal({ session = first.id, completed = true }, calls[2])
assert(wait_row("first owner") < wait_row("Completed: discovery incomplete"))
assert(wait_row("Completed: discovery incomplete") < wait_row("retained"))
assert(wait_row("retained") < wait_row("second owner"))
local _, retained = row("retained")
assert(not retained:find("◇", 1, true))
assert(not retained:find("history", 1, true))
assert(row("failed01") and row("stopped1") and row("unknown1"))
assert(not row("failed01  !") and not row("stopped1  !") and not row("unknown1  ?"))
assert(not row("exit 0") and not row("exit 19"))
assert(#actions == 0)

act("?", "retained")
fixture.equal(buf, vim.api.nvim_get_current_buf())
local help = popup_text()
contains(help, "Open retained history")
contains(help, "Unload session — keeps retained terminal history")
contains(help, "Delete session — permanently removes terminal history")
contains(help, "Hide completed")
contains(help, "only running persistent terminals can be stopped")
local unavailable = assert(help:find("UNAVAILABLE", 1, true))
contains(help:sub(unavailable), remove_reason)
assert(help:sub(unavailable):match("— +Remove"), help)
contains(help:sub(unavailable), "permanently removes retained history")
assert(not help:find("gD", 1, true), help)
close_popup()
fixture.equal("", vim.fn.maparg("gD", "n"))

-- Mutating the supplied inventory entry after display cannot alter the selection.
success.terminal.status, success.proof.terminal.status = 99, 99
attempt("i", "retained")
local details = popup_text()
contains(details, "SESS TERMINAL DETAILS")
contains(details, "Workload: exit 0")
contains(details, "View: history")
contains(details, "Lifetime: retained tmux history; no running workload")
fixture.equal({ "inspect", first.id, "retained", 0 }, actions[#actions])
close_popup()
fixture.equal(2, #calls)
assert(act("gb", "retained"))
assert(act("gS", "retained"))
fixture.equal(1, #actions)

local previous_confirm = vim.fn.confirm
vim.fn.confirm = function(message, _, default)
    fixture.equal(2, default)
    contains(message, "retained history is kept")
    contains(message, "running")
    return 2
end
attempt("gS", "running1")
fixture.equal({ "stop cancelled", first.id, "running1" }, actions[#actions])
vim.fn.confirm = previous_confirm

-- Enter on a completed result uses only read-only history, never live open.
local before_history = #calls
attempt("<CR>", "retained")
fixture.equal({ "history", first.id, "retained", 99 }, actions[#actions])
assert(vim.wait(1000, function()
    return #calls > before_history
end))
local before_toggle = #calls
attempt("<C-g>", "retained")
assert(not row("Completed") and not row("retained"))
fixture.equal(before_toggle, #calls)
local first_row = row("first owner")
fixture.equal(first_row, vim.api.nvim_win_get_cursor(vim.fn.bufwinid(buf))[1])

attempt("<C-g>", "second owner")
fixture.equal({ session = second.id, completed = true }, calls[#calls])
assert(wait_row("second owner") < wait_row("retained"))
attempt("<CR>", "running1")
fixture.equal({ "open", first.id, "running1" }, actions[#actions])

-- If the retained record changed after selection, Enter reports the shared
-- failure and refreshes instead of falling back to a live open or retrying.
api.terminal.open_history = function(entry)
    action("stale", entry)
    other = persistent(second, "newevent", { running = false, status = 13 })
    entries[#entries] = other
    return false, "the terminal workload changed; refresh and reselect the terminal"
end
attempt("<CR>", "retained")
wait_row("newevent")
assert(not row("retained"))
fixture.equal({ "stale", second.id, "retained", 19 }, actions[#actions])
fixture.equal(row("second owner"), vim.api.nvim_win_get_cursor(vim.fn.bufwinid(buf))[1])

-- A one-off failed scoped toggle preserves verified live rows and an already
-- enabled foreign section. A subsequent refresh batches both enabled owners.
local before_failed_toggle = #calls
fail_scope = true
attempt("<C-g>", "first owner")
fixture.equal(before_failed_toggle + 1, #calls)
fixture.equal({ session = first.id, completed = true }, calls[#calls])
assert(row("running1") and row("Completed: discovery incomplete"))
assert(row("newevent") and not row("failed01"))

omit_live = true
local before_batch = #calls
attempt("r", "first owner")
wait_row("failed01")
fixture.equal(before_batch + 1, #calls)
fixture.equal({ completed = true }, calls[#calls])
assert(row("running1"), "an incomplete batch must not erase the cached live row")
assert(row("failed01") < row("second owner") and row("second owner") < row("newevent"))

-- A managed pane can finish without closing its local terminal buffer.
-- The workload event, not ordinary output, must update its retained result.
entries[1] = persistent(first, "running1", { running = false, status = 42 })
local before_exit = #calls
vim.api.nvim_exec_autocmds("User", { pattern = "SessTerminalWorkloadChanged" })
assert(vim.wait(1000, function()
    local completed, result = row("Completed: discovery incomplete"), row("running1")
    return completed and result and completed < result
end))
fixture.equal(before_exit + 1, #calls)
fixture.equal(0, remove_attempts)
assert(sidebar.close())
