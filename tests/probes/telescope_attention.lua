-- Run with Sess, Telescope and plenary on runtimepath, in an isolated Neovim.
local root = assert(vim.env.SESS_PROBE_ROOT)
vim.o.columns, vim.o.lines = 200, 45
assert(
    require("sess").setup({ store_path = root .. "/store", auto_resume = false, auto_save = false })
)
require("sess.ui.command").setup()

local clock = require("sess.ui.attention_clock")
local now, subscriber = 180000, nil
clock.now = function()
    return now
end
clock.subscribe = function(callback)
    assert(not subscriber, "multiple Telescope clock subscriptions")
    subscriber = callback
    return function()
        assert(subscriber == callback)
        subscriber = nil
    end
end

local function agent(session, id, status, since, seen)
    return {
        session = {
            id = session,
            metadata = { name = session, cwd = "/" .. session, created_at = 1 },
        },
        identity = { bufnr = 11, workload_id = id },
        agent = {
            id = id,
            name = id,
            status = status,
            state_since = since,
            seen = seen,
            attention_key = id,
            attention_token = "old",
        },
    }
end
local seen = agent("alpha", "seen", "done", 50000, true)
local finish = agent("alpha", "finish", "done", 10000, false)
local quick = agent("beta", "quick", "blocked", 120000)
local old = agent("alpha", "old", "blocked", 60000)
local tied = agent("beta", "tied", "blocked", 60000)
local unknown = agent("alpha", "unknown", "blocked")
local entries = { seen, finish, unknown, quick, tied, old }
local listings, acknowledgements, focuses, errors = 0, {}, {}, {}
local provider = require("telescope._extensions.sess.providers").by_key.agent
provider.list = function()
    listings = listings + 1
    return true, nil, entries
end
local function current(entry)
    for _, row in ipairs(entries) do
        if row.agent.attention_key == entry.agent.attention_key then
            return row.agent.attention_token == entry.agent.attention_token
        end
    end
    return false
end
local probes = 0
local inventory = require("sess.terminal.inventory")
local builtin_directory = inventory.builtin_directory
inventory.builtin_directory = function(...)
    probes = probes + 1
    return builtin_directory(...)
end
local agent_api = require("sess.api.agent")
agent_api.explain = function()
    probes = probes + 1
    error("unexpected explicit inspection")
end
agent_api.acknowledge_live = function(entry)
    acknowledgements[#acknowledgements + 1] = entry
    if not current(entry) then
        return false, "completion changed"
    end
    entry.agent.seen = true
    return true
end
agent_api.focus_live = function(entry)
    focuses[#focuses + 1] = entry
    assert(entry.expected_attention == true)
    return false, current(entry) and "switch cancelled" or "target vanished"
end
require("sess.log").error = function(message)
    errors[#errors + 1] = message
end

local function wait_for(check, why)
    for _ = 1, 100 do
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
local action_state = require("telescope.actions.state")
local function start(command)
    vim.cmd(command)
    local prompt = vim.api.nvim_get_current_buf()
    return action_state.get_current_picker(prompt), prompt
end
local function selected(picker)
    local entry = picker:get_selection()
    return entry and entry.value.agent_entry
end
local function shown(picker)
    local list = {}
    for index = 1, picker.manager:num_results() do
        list[index] = picker.manager:get_entry(index).value.agent_entry.agent.id
    end
    return table.concat(list, ",")
end
local function results(picker)
    return table.concat(vim.api.nvim_buf_get_lines(picker.results_bufnr, 0, -1, false), "\n")
end

local steps = coroutine.create(function()
    local picker, prompt = start("Sess attention")
    wait_for(function()
        return picker.manager and shown(picker) == "old,tied,quick,unknown,finish" and subscriber
    end, "attention order, command routing, or clock subscription incorrect")
    assert(vim.api.nvim_buf_get_lines(prompt, 0, 1, false)[1] == "Attention ❯ ")
    assert(picker.sorting_strategy == "ascending")
    press("<C-n>")
    assert(selected(picker) == tied)
    assert(results(picker):match("2m"), results(picker))
    local before_finder, before_manager, before_listings = picker.finder, picker.manager, listings
    local before_probes, before_preview_request = probes, picker._sess_preview_request
    local result_display = require("telescope._extensions.sess.result_display")
    local columns = result_display.columns
    result_display.columns = function()
        error("clock refit the result columns")
    end
    now = now + 60000
    subscriber(now)
    result_display.columns = columns
    assert(picker.finder == before_finder and picker.manager == before_manager)
    assert(selected(picker) == tied and results(picker):match("3m"), results(picker))
    assert(listings == before_listings, "clock relisted live agents")
    assert(
        probes == before_probes and picker._sess_preview_request == before_preview_request,
        "clock reran the preview or probed a terminal"
    )
    assert(vim.api.nvim_buf_get_lines(prompt, 0, 1, false)[1] == "Attention ❯ ")
    local before_preview = picker.previewer and picker.previewer.state.bufnr
    if before_preview then
        local details = table.concat(vim.api.nvim_buf_get_lines(before_preview, 0, -1, false), "\n")
        assert(details:match("Time waiting: 3m"), details)
    end

    -- Keep Telescope open across the tab change instead of letting its usual
    -- prompt BufLeave handler close it, so hidden and visible are distinct.
    vim.api.nvim_clear_autocmds({ group = "PickerInsert", event = "BufLeave", buffer = prompt })
    local picker_tab = vim.api.nvim_get_current_tabpage()
    local before_hide, pending_tick = results(picker), subscriber
    vim.cmd.tabnew()
    assert(vim.api.nvim_win_is_valid(picker.results_win), "fixture unexpectedly closed the picker")
    assert(not subscriber, "clock stayed subscribed after leaving the picker tab")
    now = now + 60000
    pending_tick(now)
    picker._sess_update_attention_display()
    assert(
        not subscriber and results(picker) == before_hide,
        "hidden picker redrew or resubscribed"
    )
    vim.api.nvim_set_current_tabpage(picker_tab)
    assert(subscriber and selected(picker) == tied and results(picker):match("4m"), results(picker))
    assert(listings == before_listings and probes == before_probes)

    press("tool=unknown")
    wait_for(function()
        return shown(picker) == "unknown" and not subscriber
    end, "clock not stopped when the only matching age is unknown")
    press("<C-u>")
    press("tool=finish")
    wait_for(function()
        return shown(picker) == "finish" and selected(picker) == finish
    end, "completion not selected")
    local help = require("telescope._extensions.sess.help")
    local lines = table.concat(
        help.lines("regular", {}, {}, picker:get_selection().value, 90, "agent", provider),
        "\n"
    )
    assert(lines:find("Acknowledge", 1, true) and lines:find("<C-a>", 1, true), lines)
    local replacement = vim.deepcopy(finish)
    replacement.agent.attention_token = "new"
    entries[2] = replacement
    press("<C-a>")
    wait_for(function()
        return selected(picker) == replacement
    end, "stale acknowledgement did not refresh the selection")
    assert(#acknowledgements == 1 and acknowledgements[1] == finish and not replacement.agent.seen)
    assert(errors[#errors] == "completion changed")
    press("<C-a>")
    wait_for(function()
        return shown(picker) == "" and not subscriber
    end, "acknowledgement did not remove the completion")
    assert(#acknowledgements == 2 and replacement.agent.seen)

    press("<C-u>")
    wait_for(function()
        return selected(picker) == old
    end, "blocked agent not restored after clearing the query")
    entries = { seen }
    press("<CR>")
    assert(#focuses == 1 and focuses[1].agent == old.agent and errors[#errors] == "target vanished")
    assert(not vim.api.nvim_buf_is_valid(prompt) or vim.api.nvim_get_current_buf() ~= prompt)
    assert(not subscriber, "clock subscription leaked on picker close")

    picker = start("Sess attention")
    local ns = vim.api.nvim_get_namespaces().sess_telescope_attention_empty
    wait_for(function()
        return picker.manager
            and picker.manager:num_results() == 0
            and #vim.api.nvim_buf_get_extmarks(picker.results_bufnr, ns, 0, -1, {}) == 1
    end, "explicit empty state missing")
    press("<CR>")
    assert(#focuses == 1 and not selected(picker), "empty state acted as a live row")
    require("telescope.actions").close(picker.prompt_bufnr)

    entries = { seen, quick, old }
    picker = start("Sess agent:")
    wait_for(function()
        return picker.manager and picker.manager:num_results() == 3
    end, "normal agent view filtered out seen agents")
    assert(vim.deep_equal(picker.finder.results[1].value.agent_entry, seen))
    assert(vim.deep_equal(picker.finder.results[2].value.agent_entry, quick))
    assert(vim.deep_equal(picker.finder.results[3].value.agent_entry, old))
    require("telescope.actions").close(picker.prompt_bufnr)

    picker, prompt = start("Sess attention")
    wait_for(function()
        return selected(picker) == old
    end, "blocked selection not ready for cancellation check")
    local blocked_help = table.concat(
        help.lines("regular", {}, {}, picker:get_selection().value, 90, "agent", provider),
        "\n"
    )
    local action = require("sess.ui.attention").actions(old).acknowledge
    assert(
        blocked_help:find(action.label, 1, true) and blocked_help:find(action.reason, 1, true),
        blocked_help
    )
    assert(not blocked_help:find("<C-a>", 1, true), blocked_help)
    press("<CR>")
    assert(
        #focuses == 2 and focuses[2].agent == old.agent and errors[#errors] == "switch cancelled"
    )
    assert(not subscriber and not old.agent.seen, "cancelled switch changed attention")
end)

local function tick()
    local ok, err = coroutine.resume(steps)
    if not ok then
        io.stderr:write(debug.traceback(steps, tostring(err)) .. "\n")
        vim.cmd("cquit 1")
    elseif coroutine.status(steps) == "dead" then
        print("PASS real Telescope attention picker")
        vim.cmd("qa!")
    else
        vim.defer_fn(tick, 15)
    end
end
vim.schedule(tick)
