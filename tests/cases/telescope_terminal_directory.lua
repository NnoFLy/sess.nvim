fixture.setup()
local api = require("sess.api")
local _, err, session = api.session.create(fixture.directory("project"), { id = "project" })
assert(session, err)
assert(not require("sess.api.opts").terminal_follow_cwd_enabled())

local picker, selected
package.loaded["telescope.actions"] = {}
package.loaded["telescope.actions.state"] = {
    get_current_line = function() end,
    get_selected_entry = function()
        return selected
    end,
}
package.loaded["telescope.state"] = { set_global_key = function() end }
package.loaded["telescope.config"] = {
    values = {
        generic_sorter = function()
            return {}
        end,
    },
}
package.loaded["telescope.finders"] = {
    new_table = function(spec)
        return spec
    end,
}
package.loaded["telescope.pickers"] = {
    new = function(options)
        picker = {
            options = options,
            finder = options.finder,
            prompt_bufnr = vim.api.nvim_create_buf(false, true),
            results_bufnr = vim.api.nvim_create_buf(false, true),
            prompt_prefix = options.prompt_prefix,
            find = function(self)
                vim.api.nvim_buf_set_lines(self.prompt_bufnr, 0, -1, false, {
                    self.prompt_prefix .. options.default_text,
                })
            end,
            refresh = function(self, finder, options)
                assert(options.reset_prompt == false)
                self.finder = finder
            end,
            get_selection = function()
                return selected
            end,
            get_reset_row = function()
                return 1
            end,
            set_selection = function(self, index)
                selected = self.finder.entry_maker(self.finder.results[index])
            end,
            manager = {
                num_results = function()
                    return #picker.finder.results
                end,
                get_entry = function(_, index)
                    return picker.finder.entry_maker(picker.finder.results[index])
                end,
            },
        }
        return picker
    end,
}

local builtin_buf = vim.api.nvim_create_buf(true, false)
local builtin_job = vim.api.nvim_buf_call(builtin_buf, function()
    return vim.fn.jobstart({ "sh", "-c", "exec sleep 60" }, { term = true })
end)
assert(builtin_job > 0)
local builtin = {
    kind = "builtin",
    buf = builtin_buf,
    job = builtin_job,
    name = vim.api.nvim_buf_get_name(builtin_buf),
    session = session,
}
local persistent = {
    kind = "persistent",
    terminal = {
        id = "terminal",
        owner = session.id,
        running = true,
        session = "$1",
        window = "@2",
        pane = "%3",
        server = 101,
        pid = 201,
        command = "manual label",
    },
    session = session,
}
local providers = require("telescope._extensions.sess.providers")
local listings = 0
providers.by_key.term.list = function()
    listings = listings + 1
    return true, nil, { builtin, persistent }
end
local queries = {}
require("sess.terminal.tmux").directory_async = function(expected, callback)
    assert(expected == persistent.terminal)
    local query = { finish = callback }
    queries[#queries + 1] = query
    return function()
        query.cancelled = true
    end
end
local function wait_for(predicate)
    assert(vim.wait(1000, predicate), "expected terminal directory did not render")
end
local function flush()
    local flushed = false
    vim.schedule(function()
        flushed = true
    end)
    wait_for(function()
        return flushed
    end)
end
local function row(index)
    return picker.finder.entry_maker(picker.finder.results[index])
end
local function row_text(index)
    local display = row(index).display
    return type(display) == "function" and display() or display
end
local cwd = vim.fn.getcwd()
require("telescope._extensions.sess.pickers").sess({ default_text = "term: ", previewer = false })
fixture.equal(1, listings)
fixture.equal(1, #queries)
fixture.equal(nil, row(2).value.reported_directory)
assert(row_text(2):find("manual label", 1, true))
assert(not row_text(2):find("tmux:", 1, true))
local first = "/reported path/with spaces"
queries[1].finish(first)
wait_for(function()
    return row(2).value.reported_directory == first
end)
local function has_dimmed_path(text, highlights, path)
    return vim.iter(highlights):any(function(span)
        local start_col, end_col = unpack(span[1])
        return span[2] == "Comment" and text:sub(start_col + 1, end_col) == path
    end)
end

local first_text, first_highlights = row(2).display()
assert(first_text:find(first, 1, true), first_text)
assert(first_text:find("●", 1, true) and not first_text:find("running", 1, true), first_text)
assert(
    has_dimmed_path(first_text, first_highlights, first),
    "running terminal path should be dimmed"
)
local idle_render = require("telescope._extensions.sess.result_display").columns({
    {
        name = "shell",
        reported_directory = first,
        workload = { state = "idle", highlight = "Comment" },
    },
}, { available_width = 80, highlights = { cwd = "Directory" } })
local idle_text, idle_highlights = idle_render(1)()
assert(idle_text:find("○", 1, true) and not idle_text:find("idle", 1, true), idle_text)
assert(
    has_dimmed_path(idle_text, idle_highlights, first),
    "idle terminal path should also be dimmed"
)
assert(not row_text(2):find("tmux", 1, true), row_text(2))
assert(row_text(2):find("manual label", 1, true))
local function details()
    local lines = require("telescope._extensions.sess.help").lines(
        "regular",
        {},
        {},
        row(2).value,
        40,
        "term",
        providers.by_key.term
    )
    return table.concat(lines, "\n")
end
assert(details():find("Reported directory: " .. first, 1, true))
assert(details():find("Session root: " .. session.metadata.cwd, 1, true))
assert(details():find("<C-r>", 1, true))
fixture.equal(session.metadata.cwd, row(2).search_fields.cwd)
local result = picker.options.on_input_filter_cb("manual")
fixture.equal(nil, result.updated_finder)
fixture.equal(1, listings)
fixture.equal(1, #queries)

-- Screen/output updates must not restart inventory or directory queries.
local existing_finder = picker.finder
vim.api.nvim_exec_autocmds("User", { pattern = "SessTerminalViewChanged" })
flush()
assert(picker.finder == existing_finder)
fixture.equal(1, listings)
fixture.equal(1, #queries)

-- A Neovim terminal report updates only this listing, without rediscovery.
if vim.fn.exists("##TermRequest") == 1 then
    local second = "/terminal path/with spaces"
    vim.api.nvim_exec_autocmds("TermRequest", {
        buffer = builtin_buf,
        data = { sequence = "\27]7;file:///terminal%20path/with%20spaces" },
    })
    wait_for(function()
        return row(1).value.reported_directory == second
    end)
    assert(row_text(1):find(second, 1, true), row_text(1))
    assert(not row_text(1):find("OSC 7", 1, true), row_text(1))
    vim.fn.jobstop(builtin_job)
    wait_for(function()
        return row(1).value.reported_directory == nil
    end)
    fixture.equal(1, listings)
    fixture.equal(1, #queries)
end

-- Manual refresh only re-queries the selected terminal, without rediscovery.
local normal = {}
picker.options.attach_mappings(picker.prompt_bufnr, function(mode, key, callback)
    if mode == "n" then
        normal[key] = callback
    end
end)
local function refresh_selected()
    selected = row(2)
    normal["<C-r>"](picker.prompt_bufnr)
end
refresh_selected()
fixture.equal(2, #queries)
local refreshed = "/changed tmux directory"
queries[2].finish(refreshed)
wait_for(function()
    return row(2).value.reported_directory == refreshed
end)
fixture.equal(1, listings)

-- Failure clears a previous report; an older response cannot restore it.
refresh_selected()
refresh_selected()
fixture.equal(4, #queries)
assert(queries[3].cancelled)
queries[4].finish(nil)
queries[3].finish("/old response")
wait_for(function()
    return row(2).value.reported_directory == nil
end)
assert(details():find("Reported directory unavailable", 1, true))

-- Resizing reuses the listing. An agent-only refresh must also reuse it.
vim.api.nvim_exec_autocmds("VimResized", {})
fixture.equal(4, #queries)
fixture.equal(1, listings)
refresh_selected()
fixture.equal(5, #queries)
local old_pid = persistent.terminal.pid
local identities = { vim.deepcopy(persistent.terminal) }
local agent_scans = 0
providers.by_key.agent.list = function()
    agent_scans = agent_scans + 1
    return true,
        nil,
        vim.tbl_map(function(identity)
            return {
                session = session,
                agent = { id = "agent", name = "manual label", status = "blocked" },
                identity = { persistent = identity },
            }
        end, identities)
end
local function event(name)
    vim.api.nvim_exec_autocmds("User", { pattern = name })
end
local row_id = row(2).value.id
local prompt = vim.api.nvim_buf_get_lines(picker.prompt_bufnr, 0, 1, false)[1]
event("SessAgentProgramStatusChanged")
wait_for(function()
    return row(2).search_fields.status == "blocked"
end)
fixture.equal(1, listings)
fixture.equal(1, agent_scans)
local agent_text = row_text(2)
assert(agent_text:find("󰚩", 1, true) and agent_text:find("!", 1, true), agent_text)
assert(not agent_text:find("needs input", 1, true), agent_text)
assert(details():find("Agent status: needs input", 1, true))
fixture.equal(row_id, selected.value.id)

-- A workload event coalesced behind an agent-status event must still relist.
-- The old agent must not attach to the same pane with a new PID.
local old_terminal = persistent.terminal
persistent = vim.deepcopy(persistent)
persistent.terminal.pid = old_pid + 1
event("SessAgentProgramStatusChanged")
event("SessTerminalWorkloadChanged")
wait_for(function()
    return row(2).value.data.terminal.pid == old_pid + 1
end)
fixture.equal(2, listings)
fixture.equal(2, agent_scans)
assert(queries[5].cancelled)
queries[5].finish("/old workload")
fixture.equal(nil, row(2).value.reported_directory)
fixture.equal("", row(2).search_fields.status)
assert(row_id ~= row(2).value.id, "a replacement workload kept the old selection key")
fixture.equal(row(1).value.id, selected.value.id)
fixture.equal(prompt, vim.api.nvim_buf_get_lines(picker.prompt_bufnr, 0, 1, false)[1])

-- Match the replacement exactly (not an otherwise identical PID on another
-- server), and reject ambiguous claims to the same workload.
identities = { vim.deepcopy(persistent.terminal), vim.deepcopy(persistent.terminal) }
identities[2].server = old_terminal.server + 1
event("SessAgentProgramStatusChanged")
wait_for(function()
    return row(2).search_fields.status == "blocked"
end)
identities[2] = vim.deepcopy(identities[1])
event("SessAgentProgramStatusChanged")
wait_for(function()
    return row(2).search_fields.status == ""
end)
fixture.equal(2, listings)
fixture.equal(6, #queries)

-- Closing cancels both the outstanding directory request and queued relisting.
event("SessTerminalWorkloadChanged")
local scans_before_close = agent_scans
vim.api.nvim_exec_autocmds("BufHidden", { buffer = picker.prompt_bufnr })
assert(queries[6].cancelled)
queries[6].finish("/after close")
flush()
fixture.equal(2, listings)
fixture.equal(scans_before_close, agent_scans)
fixture.equal(nil, row(2).value.reported_directory)
fixture.equal(cwd, vim.fn.getcwd())
fixture.equal(session.metadata.cwd, require("sess.state").get_current_session().metadata.cwd)
