-- Run with Sess, Telescope and plenary on runtimepath, in an isolated Neovim.
local root = assert(vim.env.SESS_PROBE_ROOT)
vim.env.TMUX_TMPDIR = root
vim.o.columns, vim.o.lines = 200, 45
assert(
    require("sess").setup({ store_path = root .. "/store", auto_resume = false, auto_save = false })
)
require("sess.ui.command").setup()

local api = require("sess.api")
local tmux = require("sess.terminal.tmux")
local actions = require("telescope.actions")
local action_state = require("telescope.actions.state")
local views = require("sess.terminal.views")
local alpha, beta = root .. "/alpha", root .. "/beta"
vim.fn.mkdir(alpha, "p")
vim.fn.mkdir(beta, "p")
assert(api.session.create(alpha, { id = "alpha", name = "Owner" }))
assert(api.session.create(beta, { id = "beta", name = "Other" }))
local storage = require("sess.storage")
assert(storage.write_workspace(alpha, { version = 1, anchor = alpha, active_ids = { "alpha" } }))
assert(storage.write_workspace(beta, { version = 1, anchor = beta, active_ids = { "beta" } }))
local function run(owner, cwd, command)
    return assert(tmux.create(owner, cwd, "/bin/sh", command))
end
local gate = root .. "/finish"
local live = run("alpha", alpha, "exec sleep 60")
local stale = run(
    "alpha",
    alpha,
    "while [ ! -f " .. vim.fn.shellescape(gate) .. " ]; do sleep 0.02; done; printf 'after race\\n'"
)
local retained = run("alpha", alpha, "printf 'retained private output\\n'; exit 8")
local unrelated = run("beta", beta, "printf 'unrelated output\\n'; exit 0")
local background_gate = root .. "/background-finish"
local background = run(
    "beta",
    beta,
    "while [ ! -f " .. vim.fn.shellescape(background_gate) .. " ]; do sleep 0.02; done"
)
local function finished(record)
    local actual = tmux.resolve(record)
    return actual and not actual.running
end
assert(vim.wait(2000, function()
    return finished(retained) and finished(unrelated)
end))

local opens, captures = 0, 0
local attach, capture_history = tmux.attach, tmux.capture
tmux.attach = function(...)
    opens = opens + 1
    return attach(...)
end
tmux.capture = function(...)
    captures = captures + 1
    return capture_history(...)
end
local errors = {}
require("sess.log").error = function(message)
    errors[#errors + 1] = message
end
local function wait_for(check, why)
    for _ = 1, 150 do
        if check() then
            return
        end
        coroutine.yield()
    end
    error(why)
end
local function press(keys)
    vim.api.nvim_input(keys)
    coroutine.yield()
end
local function text(buf)
    return table.concat(vim.api.nvim_buf_get_lines(buf or 0, 0, -1, false), "\n")
end
local function count(picker)
    return picker.manager and picker.manager:num_results()
end
local function terminal(picker)
    local selection = picker:get_selection()
    return selection and selection.value.data.terminal
end
local function select(picker, id, running)
    wait_for(function()
        for i = 1, count(picker) or 0 do
            local row = picker.manager:get_entry(i)
            local record = row.value.data.terminal
            if record.id == id and record.running == running then
                picker:set_selection(picker:get_row(i))
                return true
            end
        end
    end, "missing selection " .. id)
end

local steps = coroutine.create(function()
    local origin = vim.api.nvim_get_current_win()
    vim.cmd("Sess term:")
    local grouped_prompt = vim.api.nvim_get_current_buf()
    local grouped_picker = action_state.get_current_picker(grouped_prompt)
    wait_for(function()
        return count(grouped_picker) == 3
    end, "unscoped live terminals did not render")
    press("<C-e>")
    wait_for(function()
        return count(grouped_picker) == 5
    end, "unscoped completed terminals did not render")
    local ordering = {}
    for i = 1, count(grouped_picker) do
        local row = grouped_picker.manager:get_entry(i)
        ordering[i] = row.terminal_group .. ":" .. row.value.data.session.id
    end
    assert(
        table.concat(ordering, ",") == "1:alpha,1:alpha,1:beta,2:alpha,2:beta",
        vim.inspect(ordering)
    )
    vim.fn.writefile({}, background_gate)
    assert(vim.wait(2000, function()
        return finished(background)
    end))
    -- Select the old live row immediately before publishing the new inventory.
    select(grouped_picker, background.id, true)
    vim.api.nvim_exec_autocmds("User", { pattern = "SessTerminalWorkloadChanged" })
    wait_for(function()
        local selected = terminal(grouped_picker)
        return selected
            and selected.id ~= background.id
            and not grouped_picker._sess_pending_selection_restore
    end, "background completion did not replace the stale row")
    press("<CR>")
    assert(
        vim.api.nvim_get_current_buf() == grouped_prompt and opens == 0 and captures == 0,
        "background selection ran an action: " .. vim.inspect({ opens, captures, errors })
    )
    assert((grouped_picker._sess_action_status or ""):find("reselect", 1, true))
    actions.close(grouped_prompt)

    vim.cmd("Sess term: session=Owner path=" .. alpha)
    local prompt = vim.api.nvim_get_current_buf()
    local picker = action_state.get_current_picker(prompt)
    wait_for(function()
        return count(picker) == 2
    end, "default did not show only matching live terminals")
    local selection = require("telescope._extensions.sess.selection")
    -- Model a pending redraw: both navigation directions must update the
    -- restore target rather than snapping back when its results complete.
    for _, step in ipairs({ { "<C-n>", 1, 2 }, { "<C-p>", 2, 1 } }) do
        local key, from, to = unpack(step)
        picker:set_selection(picker:get_row(from))
        selection.queue(picker, picker.finder, selection.current_key(picker))
        press(key)
        selection.restore_pending(picker)
        assert(picker:get_selection_row() == picker:get_row(to), "navigation snapped back")
    end
    select(picker, live.id, true)
    local query = text(prompt)
    press("<C-e>")
    wait_for(function()
        return count(picker) == 3 and terminal(picker).id == live.id
    end, "completed opt-in did not preserve live selection")
    assert(text(prompt) == query)
    local results = text(picker.results_bufnr)
    local live_group, complete_group =
        results:find("Live", 1, true), results:find("Completed", 1, true)
    assert(
        live_group
            and complete_group
            and live_group < complete_group
            and results:find("!", 1, true)
            and not results:find("exit 8", 1, true),
        results
    )
    assert(captures == 0 and opens == 0, "listing changed the terminal view or read history")
    press("<C-e>")
    wait_for(function()
        return count(picker) == 2 and terminal(picker).id == live.id
    end, "hiding completed rows did not preserve the live selection")
    assert(text(prompt) == query)
    press("<C-e>")
    wait_for(function()
        return count(picker) == 3 and not picker._sess_pending_selection_restore
    end, "completed rows did not return")
    select(picker, retained.id, false)
    press("<C-]>")
    local menu = text()
    assert(menu:find("Inspect", 1, true) and menu:find("Open retained history", 1, true), menu)
    assert(
        not menu:find("Stop", 1, true)
            and not menu:find("Browse output", 1, true)
            and not menu:find("Remove", 1, true),
        menu
    )
    press("<CR>")
    assert(text():find("Workload: exit 8", 1, true), text())
    press("<Esc>")
    select(picker, retained.id, false)
    press("<C-o>")
    local inspection = text()
    assert(inspection:find("Workload: exit 8", 1, true), inspection)
    assert(not inspection:find("retained private output", 1, true), inspection)
    assert(captures == 0 and opens == 0, "Inspect opened or read the terminal")
    press("<Esc>")

    local confirm = vim.fn.confirm
    local confirmations = 0
    vim.fn.confirm = function()
        confirmations = confirmations + 1
        return 2
    end
    select(picker, retained.id, false)
    press("<C-d>")
    vim.fn.confirm = confirm
    assert(confirmations == 0 and finished(retained))
    assert(errors[#errors] and errors[#errors]:find("identity", 1, true), vim.inspect(errors))
    assert(count(picker) == 3 and vim.api.nvim_buf_is_valid(prompt))

    select(picker, live.id, true)
    local before_cancel = picker.finder
    vim.fn.confirm = function()
        confirmations = confirmations + 1
        return 2
    end
    press("<C-]>")
    local stop = vim.fn.search("^Stop$", "nw")
    assert(stop > 0, text())
    vim.api.nvim_win_set_cursor(0, { stop, 0 })
    press("<CR>")
    vim.fn.confirm = confirm
    assert(confirmations == 1 and not finished(live), "Stop was not cancelled")
    assert(picker.finder == before_cancel and terminal(picker).id == live.id)

    select(picker, stale.id, true)
    vim.fn.writefile({}, gate)
    assert(vim.wait(2000, function()
        return finished(stale)
    end))
    select(picker, stale.id, true)
    local live_identity = picker:get_selection().value.id
    press("<CR>")
    assert(errors[#errors] and errors[#errors]:find("reselect", 1, true), vim.inspect(errors))
    wait_for(function()
        for i = 1, count(picker) or 0 do
            local value = picker.manager:get_entry(i).value
            if value.data.terminal.id == stale.id and not value.data.terminal.running then
                assert(
                    value.id ~= live_identity,
                    "live and completed workloads shared a selection key"
                )
                return not picker._sess_pending_selection_restore
            end
        end
    end, "stale failure did not refresh the completed inventory")
    press("<CR>")
    assert(
        vim.api.nvim_get_current_buf() == prompt and captures == 0 and opens == 0,
        "automatic reselection ran a different operation"
    )
    assert(
        picker._sess_action_status:find("edit the query", 1, true),
        "second Enter was not guarded"
    )
    local function step()
        local row = picker:get_selection_row()
        press(row == picker:get_row(count(picker)) and "<C-p>" or "<C-n>")
        assert(picker:get_selection_row() ~= row, "explicit selection did not move")
    end
    if terminal(picker).id == retained.id then
        step()
    end
    for i = 1, count(picker) do
        local row = picker.manager:get_entry(i)
        if row.value.data.terminal.id == retained.id then
            local target = picker:get_row(i)
            for _ = 1, count(picker) do
                local current = picker:get_selection_row()
                if current == target then
                    break
                end
                press(current < target and "<C-n>" or "<C-p>")
            end
            break
        end
    end
    assert(terminal(picker).id == retained.id)
    press("<CR>")
    wait_for(function()
        return vim.bo.readonly
            and not vim.bo.modifiable
            and text():find("retained private output", 1, true)
    end, "completed Enter failed to focus read-only history")
    assert(
        views.is_managed(vim.api.nvim_get_current_buf()) and not vim.api.nvim_buf_is_valid(prompt)
    )
    assert(captures == 1 and opens == 0 and api.state.current().id == "beta")
    vim.cmd.tabclose()
    assert(vim.api.nvim_get_current_win() == origin)

    vim.cmd("Sess term: session=Owner")
    prompt = vim.api.nvim_get_current_buf()
    picker = action_state.get_current_picker(prompt)
    wait_for(function()
        return count(picker) == 1
    end, "a new picker remembered the previous history opt-in")
    select(picker, live.id, true)
    press("<CR>")
    wait_for(function()
        return opens == 1
            and api.state.current().id == "alpha"
            and views.is_managed(vim.api.nvim_get_current_buf())
    end, "live Enter did not attach and focus the selected workload")
    assert(
        not vim.api.nvim_buf_is_valid(prompt),
        "live Enter left its Telescope prompt buffer behind"
    )
    assert(captures == 1, "live Enter captured extra history: " .. captures)
end)

local function cleanup()
    vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
end
local function tick()
    local ok, err = coroutine.resume(steps)
    if not ok then
        cleanup()
        io.stderr:write(debug.traceback(steps, tostring(err)) .. "\n")
        vim.cmd("cquit 1")
    elseif coroutine.status(steps) == "dead" then
        cleanup()
        print("PASS real Telescope live/completed terminals")
        vim.cmd("qa!")
    else
        vim.defer_fn(tick, 15)
    end
end
vim.schedule(tick)
