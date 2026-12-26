fixture.setup()

local _, _, session = require("sess.api").session.create(fixture.directory("hydration"))

local selected
local navigation = {}
package.loaded["telescope.actions"] = {
    close = function() end,
    move_selection_next = function()
        navigation[#navigation + 1] = "next"
    end,
    move_selection_previous = function()
        navigation[#navigation + 1] = "previous"
    end,
}
package.loaded["telescope.state"] = { set_global_key = function() end }
package.loaded["telescope.actions.state"] = {
    get_selected_entry = function()
        return selected
    end,
    get_current_picker = function()
        return _G.hydration_picker
    end,
}
package.loaded["telescope.config"] = {
    values = {
        generic_sorter = function()
            return {}
        end,
        selection_caret = "> ",
    },
}
package.loaded["telescope.finders"] = {
    new_table = function(value)
        return value
    end,
}
package.loaded["telescope.previewers"] = {
    new_buffer_previewer = function()
        return {}
    end,
}

local picker_instances = {}
package.loaded["telescope.pickers"] = {
    new = function(options)
        local prompt_bufnr = vim.api.nvim_create_buf(false, true)
        local results_bufnr = vim.api.nvim_create_buf(false, true)
        local prompt_win = vim.api.nvim_open_win(prompt_bufnr, false, {
            relative = "editor",
            row = 1,
            col = 1,
            width = 20,
            height = 2,
        })
        local results_win = vim.api.nvim_open_win(results_bufnr, false, {
            relative = "editor",
            row = 3,
            col = 1,
            width = 20,
            height = 2,
        })
        local picker = {
            options = options,
            finder = options.finder,
            prompt_bufnr = prompt_bufnr,
            prompt_win = prompt_win,
            results_bufnr = results_bufnr,
            results_win = results_win,
            selection_caret = "> ",
            refresh_count = 0,
            prompt_prefix = options.prompt_prefix,
        }
        function picker:change_prompt_prefix(prefix)
            self.prompt_prefix = prefix
        end
        function picker:reset_prompt(text)
            vim.api.nvim_buf_set_lines(
                self.prompt_bufnr,
                0,
                -1,
                false,
                { self.prompt_prefix .. text }
            )
        end
        picker.set_prompt = picker.reset_prompt
        function picker:find()
            self:reset_prompt(options.default_text)
        end
        function picker:refresh(finder)
            self.finder = finder
            self.refresh_count = self.refresh_count + 1
        end
        picker_instances[#picker_instances + 1] = picker
        return picker
    end,
}

local finders = require("telescope._extensions.sess.finders")
local hydration_callback
local original_generate_new_finder = finders.generate_new_finder
finders.generate_new_finder = function(_, callback)
    if callback then
        hydration_callback = callback
    end
    return { results = { { id = "base" } } }, callback and function() end or nil
end

local pickers = require("telescope._extensions.sess.pickers")
local actions = require("telescope._extensions.sess.actions")
local original_on_picker_close = actions.on_picker_close
local close_action_calls = 0
actions.on_picker_close = function(...)
    close_action_calls = close_action_calls + 1
    return original_on_picker_close(...)
end
-- Save the window callback too: an already queued close signal can outlive
-- deletion of its autocmd after the prompt's BufHidden signal.
local original_create_autocmd = vim.api.nvim_create_autocmd
local queued_window_close
vim.api.nvim_create_autocmd = function(event, options)
    if
        event == "WinClosed"
        and picker_instances[1]
        and options.pattern == tostring(picker_instances[1].prompt_win)
    then
        queued_window_close = queued_window_close or options.callback
    end
    return original_create_autocmd(event, options)
end
pickers.sess()
vim.api.nvim_create_autocmd = original_create_autocmd
local closed_picker = picker_instances[1]
local refreshes = closed_picker.refresh_count
assert(type(hydration_callback) == "function")
vim.api.nvim_exec_autocmds("BufHidden", { buffer = closed_picker.prompt_bufnr })
vim.api.nvim_exec_autocmds("WinClosed", { pattern = tostring(closed_picker.prompt_win) })
assert(type(queued_window_close) == "function")
queued_window_close()
assert(close_action_calls == 1, "duplicate close signals must run action cleanup only once")
assert(closed_picker._sess_picker_closed)
assert(not closed_picker._sess_action_pending)
actions.on_picker_close = original_on_picker_close
hydration_callback({ results = { { id = "late" } } }, nil, {})
assert(closed_picker.refresh_count == refreshes, "closed picker was refreshed")

pickers.sess()
local picker = picker_instances[2]
_G.hydration_picker = picker
local stale_callback = hydration_callback

-- Path input must stay synchronous and cheap. Directory completion already
-- filters filesystem rows, so it must not start an agent probe per keypress;
-- its session metadata index is reused while the prompt remains in path mode.
local api = require("sess.api")
local original_snapshot_async = api.active.snapshot_async
local original_directory_context = finders.directory_context
local context_calls = 0
finders.directory_context = function()
    context_calls = context_calls + 1
    return original_directory_context()
end
api.active.snapshot_async = function()
    error("path input must not probe agents")
end
local path_filter = picker.options.on_input_filter_cb
assert(type(path_filter) == "function")
assert(path_filter("./"))
assert(path_filter("./h"))
assert(context_calls == 1, "path metadata should be cached while typing")
api.active.snapshot_async = function(callback)
    callback({ agents_by_id = {}, diagnostics = {} })
    return function() end
end
assert(path_filter("sessions"))
api.active.snapshot_async = original_snapshot_async
finders.directory_context = original_directory_context

refreshes = picker.refresh_count
selected = { value = session }
require("telescope._extensions.sess.actions").toggle_pin_session(picker.prompt_bufnr)
assert(picker.refresh_count == refreshes + 1)
stale_callback({ results = { { id = "stale" } } }, nil, {})
assert(picker.refresh_count == refreshes + 1, "mutation hydration overwrote refreshed rows")

-- A partial renderer mutation must retain the committed finder, manager,
-- prompt, title, path mode, selection, and rendered rows.
local stable_finder = picker.finder
local stable_row = { value = { id = "stable" } }
picker.prompt = "stable prompt"
picker.prompt_title = "stable title"
picker._sess_path_mode = false
picker.manager = { entries = { stable_row } }
local stable_manager = picker.manager
local stable_pending = { finder = stable_finder, key = { id = "pending" } }
picker._sess_pending_selection_restore = stable_pending
picker._selection_entry = stable_row
picker._selection_row = 0
picker.layout = {
    prompt = {
        border = {
            title = "stable border title",
            change_title = function(self, title)
                self.title = title
            end,
        },
    },
}
picker.get_prompt = function(self)
    return self.prompt
end
picker.set_prompt = function(self, value)
    self.prompt = value
end
picker.get_selection = function()
    return { value = stable_row.value }
end
vim.api.nvim_buf_set_lines(picker.results_bufnr, 0, -1, false, { "stable rendered row" })
picker.refresh = function(self, finder)
    self.finder = finder
    self.manager.entries = { { value = { id = "candidate" } } }
    self.manager = { entries = {} }
    self.prompt = "candidate prompt"
    self.prompt_title = "candidate title"
    self.layout.prompt.border:change_title("candidate border title")
    self._sess_path_mode = true
    self._sess_pending_selection_restore = nil
    self._selection_entry = { value = { id = "candidate" } }
    self._selection_row = 1
    vim.api.nvim_buf_set_lines(self.results_bufnr, 0, -1, false, { "candidate rendered row" })
    error("injected regular hydration failure")
end
hydration_callback({ results = { { id = "candidate" } } }, nil, { token = "candidate" })
assert(picker.finder == stable_finder)
local function assert_stable_rows()
    assert(picker.finder == stable_finder)
    assert(picker.manager == stable_manager)
    assert(picker.manager.entries[1] == stable_row)
    assert(picker.prompt == "stable prompt")
    assert(picker.prompt_title == "stable title")
    assert(picker.layout.prompt.border.title == "stable border title")
    assert(picker._sess_path_mode == false)
    assert(picker._sess_pending_selection_restore == stable_pending)
    assert(picker._selection_entry == stable_row)
    assert(picker._selection_row == 0)
    assert(not picker._sess_refreshing)
    assert(
        vim.api.nvim_buf_get_lines(picker.results_bufnr, 0, -1, false)[1] == "stable rendered row"
    )
end
assert_stable_rows()

-- The data-independent resize refresh goes through the same rollback path.
vim.api.nvim_exec_autocmds("VimResized", {})
assert_stable_rows()

-- Re-filter the current buffer, as Telescope does after find/reset/refresh.
local calls = {}
local function record(action)
    return function()
        calls[#calls + 1] = action
    end
end
local providers = require("telescope._extensions.sess.providers")
providers.finder = function()
    return { results = {} }
end
local terminal_api = require("sess.api").terminal
local builtin = {
    kind = "builtin",
    session = session,
    terminal = { running = true },
    buf = 1,
    job = 1,
    proof = { owner = session.id, identity = { dev = 1, ino = 1 }, buf = 1, job = 1 },
}
local open_terminal = terminal_api.open
terminal_api.open = function(entry)
    fixture.equal(builtin, entry)
    calls[#calls + 1] = "terminal"
    return true
end
local enter = setmetatable({}, { __call = record("enter") })
local function open_picker(default_text)
    pickers.sess({
        default_text = default_text,
        mappings = {
            i = { ["<CR>"] = enter, ["<C-n>"] = record("next"), ["<C-p>"] = false },
            n = { ["<CR>"] = false, ["<C-n>"] = false, ["<C-p>"] = record("previous") },
        },
    })
    local instance = picker_instances[#picker_instances]
    local keys = { i = {}, n = {} }
    instance.options.attach_mappings(instance.prompt_bufnr, function(mode, key, callback)
        keys[mode][key] = function()
            callback(instance.prompt_bufnr)
        end
    end)
    local function filter()
        local line = vim.api.nvim_buf_get_lines(instance.prompt_bufnr, 0, 1, false)[1]
        return instance.options.on_input_filter_cb(line:sub(#instance.prompt_prefix + 1)).prompt
    end
    return instance, keys, filter
end

local literal_picker, keys, filter = open_picker("ss: agent:pi")
fixture.equal("agent:pi", filter())
fixture.equal("agent:pi", filter())
fixture.equal("ss", literal_picker._sess_context)

-- A refresh failure rewrites the prompt while rolling back; it is still literal.
local refresh = literal_picker.refresh
literal_picker.refresh = function()
    literal_picker:reset_prompt("candidate")
    error("injected literal prompt refresh failure")
end
assert(not actions.transactional_refresh(literal_picker, literal_picker.finder))
literal_picker.refresh = refresh
fixture.equal("agent:pi", filter())
fixture.equal("ss", literal_picker._sess_context)

keys.i["<CR>"]()
keys.n["<CR>"]()
keys.i["<C-n>"]()
keys.n["<C-n>"]()
keys.i["<C-p>"]()
keys.n["<C-p>"]()
fixture.equal({ "enter", "next", "previous" }, calls)
fixture.equal({}, navigation)

keys.i["<Tab>"]()
fixture.equal("term", literal_picker._sess_context)
fixture.equal("agent:pi", filter())
selected = { value = { provider = "term", data = builtin } }
for i, mode in ipairs({ "i", "n" }) do
    keys[mode]["<C-n>"]()
    keys[mode]["<C-p>"]()
    keys[mode]["<CR>"]()
    assert(
        vim.wait(1000, function()
            return #calls == 3 + i
        end),
        "terminal Enter did not dispatch after deferring the view action"
    )
end
fixture.equal({ "enter", "next", "previous", "terminal", "terminal" }, calls)
fixture.equal({ "next", "previous", "next", "previous" }, navigation)
keys.i["<S-Tab>"]()
fixture.equal("agent:pi", filter())
fixture.equal("ss", literal_picker._sess_context)

literal_picker, keys, filter = open_picker("")
literal_picker:reset_prompt("ss: agent:pi")
fixture.equal("agent:pi", filter())
fixture.equal("agent:pi", filter())
fixture.equal("ss", literal_picker._sess_context)
-- Even if edits coalesce before Telescope filters, retyping the same text
-- makes it new input. A pending prefix must not run a Sessions action.
literal_picker:reset_prompt("agent:")
literal_picker:reset_prompt("agent:pi")
keys.i["<CR>"]()
keys.i["<C-n>"]()
fixture.equal({ "enter", "next", "previous", "terminal", "terminal" }, calls)
terminal_api.open = open_terminal
fixture.equal("pi", filter())
fixture.equal("agent", literal_picker._sess_context)

-- Exercise the real session finder with enrichment held until after the base
-- rows, query and selection are usable.
finders.generate_new_finder = original_generate_new_finder
local _, second_err, second = api.session.create(fixture.directory("second hydration"))
assert(second, second_err)
local finish_hydration
api.active.snapshot_async = function(callback)
    finish_hydration = callback
    return function() end
end
local session_picker, _, session_filter = open_picker("hydration")
local base_finder = session_picker.finder
local function session_entry(finder, id)
    for index, row in ipairs(finder.results) do
        local entry = finder.entry_maker(row)
        if entry and entry.value.id == id then
            return entry, index
        end
    end
end
session_picker.get_selection = function(self)
    return self._selection_entry
end
session_picker.set_selection = function(self, index)
    self._selection_entry = self.finder.entry_maker(self.finder.results[index])
end
session_picker._selection_entry = assert(session_entry(base_finder, session.id))
fixture.equal("", session_picker:get_selection().search_fields.agent)
local refresh_session = session_picker.refresh
session_picker.refresh = function(self, finder, options)
    fixture.equal(false, options.reset_prompt)
    self._selection_entry = nil -- emulate Telescope resetting selection on refresh
    refresh_session(self, finder)
end
session_picker:reset_prompt("latest query")
fixture.equal("latest query", session_filter())
finish_hydration({
    agents_by_id = { [session.id] = { { name = "held-agent", status = "working" } } },
    diagnostics = {},
})
assert(session_picker.finder ~= base_finder, "enriched rows were not published")
fixture.equal(session.id, session_picker:get_selection().value.id)
fixture.equal("held-agent", session_picker:get_selection().search_fields.agent)
fixture.equal(
    session_picker.prompt_prefix .. "latest query",
    vim.api.nvim_buf_get_lines(session_picker.prompt_bufnr, 0, 1, false)[1]
)
api.active.snapshot_async = original_snapshot_async

-- Hold subprocess completions at vim.system, while using real Git for the
-- results. Release even a killed process with valid output to model the race
-- where completion has already been queued.
local worktree = require("sess.worktree")
local git_root = fixture.directory("picker worktree repository")
local system = vim.system
local initialized = system({ "git", "init", "-b", "main" }, { cwd = git_root }):wait()
assert(initialized.code == 0, initialized.stderr)
local original_origin = worktree.origin
worktree.origin = function()
    return git_root
end
local jobs = {}
vim.system = function(argv, opts, done)
    if argv[1] ~= "git" or argv[2] ~= "--no-optional-locks" or not done then
        return system(argv, opts, done)
    end
    local job = { argv = argv, opts = opts, done = done, kills = 0 }
    jobs[#jobs + 1] = job
    return {
        kill = function(_, signal)
            fixture.equal(15, signal)
            job.kills = job.kills + 1
        end,
    }
end
local function flush_scheduled()
    local flushed = false
    vim.schedule(function()
        flushed = true
    end)
    assert(vim.wait(1000, function()
        return flushed
    end))
end
local function release(job, result)
    job.done(result or system(job.argv, job.opts):wait())
    flush_scheduled()
    flush_scheduled() -- the picker schedules publication after discovery completes
end
local wt_picker, wt_keys, wt_filter = open_picker("wt:")
fixture.equal("Discovering Git worktrees…", wt_picker.finder._sess_listing)
fixture.equal({}, wt_picker.finder.results)
flush_scheduled()
fixture.equal(1, #jobs)
wt_picker:reset_prompt("ss: keep this query")
fixture.equal("keep this query", wt_filter())
flush_scheduled()
local switched_refreshes = wt_picker.refresh_count
local released = 0
while released < #jobs do
    released = released + 1
    release(jobs[released])
end
fixture.equal(switched_refreshes, wt_picker.refresh_count)
fixture.equal(0, #jobs - 1) -- discarded follow-on commands after leaving Worktrees
fixture.equal(1, jobs[1].kills)

wt_picker, wt_keys = open_picker("wt:")
flush_scheduled()
local restarted = jobs[#jobs]
wt_keys.i["<C-r>"]()
flush_scheduled()
local current = jobs[#jobs]
assert(current ~= restarted)
fixture.equal(1, restarted.kills)
release(restarted)
assert(jobs[#jobs] == current, "replaced discovery advanced")
release(current)
fixture.equal("worktree", jobs[#jobs].argv[3])
release(jobs[#jobs])
fixture.equal("for-each-ref", jobs[#jobs].argv[3])
release(jobs[#jobs])
fixture.equal("remote", jobs[#jobs].argv[3])
release(jobs[#jobs])
fixture.equal(1, #wt_picker.finder.results)
fixture.equal("No unambiguous default branch is known locally", wt_picker.finder._sess_listing)

wt_keys.i["<C-r>"]()
flush_scheduled()
release(jobs[#jobs], { code = 1, stderr = "held Git failure" })
fixture.equal("Git rev-parse failed: held Git failure", wt_picker.finder._sess_listing)
fixture.equal({}, wt_picker.finder.results)

wt_keys.i["<C-r>"]()
flush_scheduled()
local closed_job = jobs[#jobs]
vim.api.nvim_exec_autocmds("BufHidden", { buffer = wt_picker.prompt_bufnr })
local closed_refreshes = wt_picker.refresh_count
release(closed_job)
fixture.equal(1, closed_job.kills)
assert(jobs[#jobs] == closed_job, "closed discovery advanced")
fixture.equal(closed_refreshes, wt_picker.refresh_count)
vim.system = system
worktree.origin = original_origin

-- Telescope's global entry can outlive the local selection after a query change.
local marks_picker, marks_keys = open_picker("mark: no match")
_G.hydration_picker = marks_picker
marks_picker.get_selection = function()
    return nil
end
selected =
    { value = { provider = "mark", data = { mark = "a", id = session.id, session = session } } }
local api = require("sess.api")
assert(api.session.set_mark(session, "a"))
local prompted = false
vim.fn.confirm = function()
    prompted = true
    return 1
end
marks_keys.i["<C-d>"]()
assert(not prompted)
assert(api.session.get_by_mark("a"))

for _, item in ipairs(picker_instances) do
    if vim.api.nvim_win_is_valid(item.prompt_win) then
        vim.api.nvim_win_close(item.prompt_win, true)
    end
    if vim.api.nvim_win_is_valid(item.results_win) then
        vim.api.nvim_win_close(item.results_win, true)
    end
    if vim.api.nvim_buf_is_valid(item.prompt_bufnr) then
        vim.api.nvim_buf_delete(item.prompt_bufnr, { force = true })
    end
    if vim.api.nvim_buf_is_valid(item.results_bufnr) then
        vim.api.nvim_buf_delete(item.results_bufnr, { force = true })
    end
end
_G.hydration_picker = nil
