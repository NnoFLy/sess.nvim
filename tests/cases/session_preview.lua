fixture.setup()

local preview = require("telescope._extensions.sess.preview")
local api = require("sess.api")
local session = {
    id = "session",
    metadata = {
        name = "frontend",
        cwd = "/tmp/frontend",
        pinned = true,
        last_used_at = 1737383520,
    },
    current = true,
    mark = "@a",
}

local preview_context = {
    agents = {
        { id = "pi", name = "pi", status = "blocked", info = "reviewing UI" },
        { id = "claude", name = "claude", status = "done", seen = false },
    },
    snapshot_available = true,
}
local lines = preview.format(session, preview_context)
local rendered = table.concat(lines, "\n")
assert(rendered:find("Session:%s+frontend"))
assert(rendered:find("State:%s+current · pinned"))
assert(rendered:find("Mark:%s+@a"))
assert(rendered:find("pi%s+needs input"))
assert(rendered:find("claude%s+finished"))
assert(rendered:find("1 needs input · 1 finished (unseen)", 1, true))
assert(not rendered:find("reviewing UI", 1, true))

preview_context.agents[2].seen = true
local seen_preview = table.concat(preview.format(session, preview_context), "\n")
assert(seen_preview:find("1 needs input · 0 finished (unseen)", 1, true))
assert(seen_preview:find("claude%s+finished"), "seen agent disappeared from preview details")

-- Integration acceptance is on a monotonic clock, not a calendar timestamp.
local original_explain = api.agent.explain
local selected_identity = { bufnr = 19, job_id = 20 }
api.agent.explain = function(target, id, identity)
    assert(target == session.id and id == "pi" and identity == selected_identity)
    return true,
        nil,
        {
            id = "pi",
            name = "Pi",
            status = "blocked",
            source = "integration",
            integration = { fresh = true, accepted_at = 3600000 },
        }
end
local inspected_agent = table.concat(
    preview.inspect({
        agent_entry = { session = session, agent = { id = "pi" }, identity = selected_identity },
    }),
    "\n"
)
assert(inspected_agent:find("Status: needs input", 1, true))
assert(inspected_agent:find("Evidence: verified integration report", 1, true))
assert(not inspected_agent:find("Last observation", 1, true))
api.agent.explain = original_explain

assert(rendered:find("Snapshot:%s+available"))
assert(not rendered:find("Warning:", 1, true))
assert(rendered:find("Pin:%s+pinned"))
assert(rendered:find("Editor"))
assert(rendered:find("Action"))

local independent = preview.format(session, {
    show_editor_summary = false,
    show_action_hint = false,
    show_snapshot_summary = false,
    show_agents = false,
})
local independent_text = table.concat(independent, "\n")
assert(not independent_text:find("Editor", 1, true))
assert(not independent_text:find("Action", 1, true))
assert(not independent_text:find("Stored state", 1, true))
assert(not independent_text:find("Agents", 1, true))

local bounded = preview.format(session, {
    agents = {
        { name = "one", status = "idle" },
        { name = "two", status = "working" },
        { name = "three", status = "blocked" },
    },
    max_agents = 2,
})
local bounded_text = table.concat(bounded, "\n")
assert(bounded_text:find("one%s+idle"))
assert(bounded_text:find("two%s+working"))
assert(bounded_text:find("and 1 more agents", 1, true))
assert(not bounded_text:find("three%s+needs input"))

local malformed_agents = preview.format(session, {
    agents = {
        { name = "valid", status = "idle" },
        "not an agent",
        { status = "working" },
    },
})
local malformed_agents_text = table.concat(malformed_agents, "\n")
assert(malformed_agents_text:find("valid%s+idle"))
assert(malformed_agents_text:find("unknown%s+working"))
assert(malformed_agents_text:find("Warning: ignored malformed agent data", 1, true))

local new_lines = preview.format({
    metadata = { name = "new", cwd = "/tmp/new" },
}, { show_agents = false })
local new_rendered = table.concat(new_lines, "\n")
assert(new_rendered:find("State:%s+new"))
assert(new_rendered:find("no saved session yet", 1, true))
assert(not new_rendered:find("Agents"))

local deleted = preview.format({
    id = "deleted",
    key = "deleted-123-1",
    deleted_at = 1737383520,
    metadata = { name = "old", cwd = "/tmp/old" },
})
local deleted_rendered = table.concat(deleted, "\n")
assert(deleted_rendered:find("State:%s+deleted"))
assert(deleted_rendered:find("Restore key:%s+deleted%-123%-1"))
assert(not deleted_rendered:find("Enter restores this deleted session", 1, true))
assert(not deleted_rendered:find("Stored state"))

local unavailable = preview.format(session, {
    snapshot_error = "session file is not readable",
})
local unavailable_text = table.concat(unavailable, "\n")
assert(unavailable_text:find("Snapshot:%s+unavailable"))
assert(unavailable_text:find("session file is not readable", 1, true))

-- Readable snapshot files can still be invalid, unsupported, or ambiguous.
-- Preview reports each status without executing or altering either file.
local storage = require("sess.storage")
local _, _, malformed_item = api.session.create(fixture.directory("malformed-preview"), {
    name = "malformed-preview",
})
local valid_preview, valid_preview_err, valid_preview_result =
    api.session.preview(malformed_item.id)
assert(valid_preview and not valid_preview_err)
assert(
    valid_preview_result.snapshot_status == "available" and valid_preview_result.snapshot_available
)
local snapshot_path = assert(storage.get_session_path(malformed_item.id))
local legacy_path = vim.fs.joinpath(vim.fs.dirname(snapshot_path), "session.vim")
local json = vim.fn.readfile(snapshot_path, "b")
local script = { "let g:malformed_preview = 1" }
local function assert_preview_status(status, diagnostic)
    local inspected, inspect_err, result = api.session.preview(malformed_item.id)
    assert(inspected and not inspect_err, tostring(inspect_err))
    assert(result.snapshot_status == status and result.snapshot_available == false)
    assert(result.snapshot_error:find(diagnostic, 1, true), result.snapshot_error)
    local text = table.concat(preview.format(malformed_item, result), "\n")
    assert(text:find("Snapshot:%s+" .. status))
    assert(text:find(diagnostic, 1, true))
    assert(vim.g.malformed_preview == nil)
end
assert(vim.fn.writefile(script, snapshot_path) == 0)
assert_preview_status("invalid", "invalid session snapshot")
fixture.equal(script, vim.fn.readfile(snapshot_path))
assert(vim.uv.fs_unlink(snapshot_path))
assert(vim.fn.writefile(script, legacy_path) == 0)
assert_preview_status("unsupported", "unsupported legacy session snapshot")
assert(vim.fn.writefile(json, snapshot_path, "b") == 0)
assert_preview_status("ambiguous", "both session.json and session.vim exist")
fixture.equal(json, vim.fn.readfile(snapshot_path, "b"))
fixture.equal(script, vim.fn.readfile(legacy_path))
assert(vim.uv.fs_unlink(legacy_path))

-- Missing and unreadable snapshots remain visible as diagnostics instead of
-- becoming indistinguishable from a session with no stored state.
local _, _, missing_item = api.session.create(fixture.directory("missing-preview"), {
    name = "missing-preview",
})
local missing_path = assert(storage.get_session_path(missing_item.id))
assert(vim.fn.delete(missing_path) == 0)
local missing_ok, missing_err, missing_result = api.session.preview(missing_item.id)
assert(missing_ok and not missing_err)
assert(missing_result.snapshot_status == "unavailable")
assert(missing_result.snapshot_available == false)
assert(missing_result.snapshot_error:find("missing session snapshot", 1, true))
local missing_rendered = table.concat(preview.format(missing_item, missing_result), "\n")
assert(missing_rendered:find("Snapshot:%s+unavailable"))
assert(missing_rendered:find("missing session snapshot", 1, true))

local original_inspect_snapshot = storage.inspect_snapshot
storage.inspect_snapshot = function()
    return "unavailable", "failed to read session file: permission denied"
end
local unreadable_ok, unreadable_err, unreadable_result = api.session.preview(malformed_item.id)
storage.inspect_snapshot = original_inspect_snapshot
assert(unreadable_ok and not unreadable_err)
assert(unreadable_result.snapshot_status == "unavailable")
assert(unreadable_result.snapshot_available == false)
assert(unreadable_result.snapshot_error:find("permission denied", 1, true))
local unreadable_rendered = table.concat(preview.format(malformed_item, unreadable_result), "\n")
assert(unreadable_rendered:find("Snapshot:%s+unavailable"))
assert(unreadable_rendered:find("permission denied", 1, true))

package.loaded["telescope.actions"] = {
    close = function() end,
}
package.loaded["telescope.actions.state"] = {}
package.loaded["telescope.finders"] = {
    new_table = function(value)
        return value
    end,
}
package.loaded["telescope.config"] = {
    values = { generic_sorter = function() end },
}
local config = require("telescope._extensions.sess.config")
assert(config.values.preview.enabled)
assert(config.values.preview.width == 0.35)
assert(not pcall(config.setup, { preview = { width = 0 } }))
assert(not pcall(config.setup, { preview = { min_width = math.huge } }))
assert(not pcall(config.setup, { preview = { min_width = -math.huge } }))
assert(not pcall(config.setup, { preview = { min_width = 0 / 0 } }))
assert(not pcall(config.setup, { preview = { show_agents = "yes" } }))
assert(not pcall(config.setup, { preview = { show_editor_summary = "yes" } }))
assert(not pcall(config.setup, { preview = { show_action_hint = "yes" } }))
assert(not pcall(config.setup, { preview = { max_agents = 0 } }))
config.setup({ preview = { enabled = false } })
assert(not config.values.preview.enabled)
config.setup({ preview = { enabled = true } })

local preview_definition
package.loaded["telescope.previewers"] = {
    new_buffer_previewer = function(options)
        preview_definition = options
        return options
    end,
}
local previewer = assert(preview.new({ show_agents = true }))
assert(previewer == preview_definition)
local preview_buffer = vim.api.nvim_create_buf(false, true)
local preview_self = { state = { bufnr = preview_buffer } }
local providers = require("telescope._extensions.sess.providers")
local session_entry = { value = session }
local original_current, original_active, original_list =
    api.state.current, api.state.active, api.agent.list
api.state.current = function()
    return session
end
api.state.active = function()
    return { session }
end
local agent_probes = 0
api.agent.list = function()
    agent_probes = agent_probes + 1
    error("preview must use the row's agent snapshot")
end
session.agent_context = { loaded = false }
local original_preview = api.session.preview
local original_active_inspect = storage.inspect_snapshot
local active_preview_calls = 0
storage.inspect_snapshot = function()
    active_preview_calls = active_preview_calls + 1
    return "available"
end
local request_picker = { previewer = preview_self }
local function render(data)
    preview_definition.define_preview(
        preview_self,
        { value = { provider = "test", data = data } },
        { picker = request_picker }
    )
end
local function preview_text()
    return table.concat(vim.api.nvim_buf_get_lines(preview_buffer, 0, -1, false), "\n")
end
providers.by_key.test = {
    preview = function(data)
        if data == "A" then
            render("B")
        elseif data == "clear" then
            preview.clear(request_picker)
        elseif data == "invalidate" then
            preview.invalidate(request_picker)
        end
        return { data }
    end,
}
render("A")
assert(preview_text() == "B")
render("invalidate")
assert(preview_text() == "B")
render("clear")
assert(preview_text() == "")
providers.by_key.test = nil

local original_marks = api.session.list_marks
local mark_calls = 0
api.session.list_marks = function()
    mark_calls = mark_calls + 1
    return true,
        nil,
        { { id = session.id, mark = "a" }, { id = "other", mark = "b" } },
        { "mark diagnostic" }
end
local cached_picker = {}
preview_definition.define_preview(preview_self, session_entry, { picker = cached_picker })
assert(preview_text():find("Agents\n  loading", 1, true))
session.agent_context = {
    loaded = true,
    agents = { { id = "pi", name = "pi", status = "working", info = "reviewing UI" } },
}
preview_definition.define_preview(preview_self, session_entry, { picker = cached_picker })
assert(active_preview_calls == 1)
local active_text = table.concat(vim.api.nvim_buf_get_lines(preview_buffer, 0, -1, false), "\n")
assert(active_text:find("Session:%s+frontend"))
assert(active_text:find("pi%s+working"))
assert(not active_text:find("reviewing UI", 1, true))
assert(not active_text:find("No session selected", 1, true))

preview_definition.define_preview(
    preview_self,
    { value = { id = "other" } },
    { picker = cached_picker }
)
assert(preview_text():find("Mark:%s+@b"))
assert(preview_text():find("mark diagnostic"))
session.agent_context.stale = true
session.agent_context.agents[1].status = "idle"
preview_definition.define_preview(preview_self, session_entry, { picker = cached_picker })
assert(preview_text():find("stale (last available snapshot)", 1, true))
assert(preview_text():find("pi%s+idle"))
assert(not preview_text():find("reviewing UI", 1, true))
assert(agent_probes == 0)
session.agent_context = nil
assert(preview_text():find("Mark:%s+@a"))
assert(mark_calls == 1 and active_preview_calls == 1)

-- Explicit invalidation makes the next preview probe observe fresh data.
preview.invalidate(cached_picker)
preview_definition.define_preview(preview_self, session_entry, { picker = cached_picker })
assert(active_preview_calls == 2)
assert(mark_calls == 2)
api.session.list_marks = original_marks
storage.inspect_snapshot = original_active_inspect

-- A failed editor-view probe stays in the preview as a diagnostic.
local state = require("sess.state")
local original_get_view = state.get_view
state.get_view = function()
    error("editor view unavailable")
end
preview.invalidate(cached_picker)
preview_definition.define_preview(preview_self, session_entry, { picker = cached_picker })
state.get_view = original_get_view
local editor_failure_text =
    table.concat(vim.api.nvim_buf_get_lines(preview_buffer, 0, -1, false), "\n")
assert(editor_failure_text:find("Editor"))
assert(editor_failure_text:find("unavailable", 1, true))
assert(editor_failure_text:find("editor view unavailable", 1, true))

-- Deleted finder entries are already complete records. Previewing them must
-- not ask the live-session query to resolve their id.
local _, _, deleted_item = api.session.create(fixture.directory("deleted-preview"), {
    name = "deleted-preview",
})
assert(api.session.delete(deleted_item))
local deleted_finder = providers.finder("trash")
local deleted_raw = deleted_finder.results[1]
local deleted_entry = deleted_finder.entry_maker(deleted_raw)
local preview_calls = 0
api.session.preview = function()
    preview_calls = preview_calls + 1
    return false, "session not found"
end
preview_definition.define_preview(preview_self, deleted_entry, { picker = {} })
local deleted_text = table.concat(vim.api.nvim_buf_get_lines(preview_buffer, 0, -1, false), "\n")
assert(deleted_text:find("Snapshot: " .. deleted_raw.key, 1, true))
assert(deleted_text:find("Deleted:", 1, true))
assert(not deleted_text:find("Enter restores this deleted session", 1, true))
assert(not deleted_text:find("session not found", 1, true))
assert(preview_calls == 0)
api.session.preview = original_preview

-- Telescope closes preview windows without retaining their scratch buffers.
local cleanup_buffer = vim.api.nvim_create_buf(false, true)
local cleanup_window = vim.api.nvim_open_win(cleanup_buffer, false, {
    relative = "editor",
    row = 0,
    col = 0,
    width = 20,
    height = 3,
    style = "minimal",
})
preview_definition.define_preview(
    { state = { bufnr = cleanup_buffer } },
    session_entry,
    { picker = cached_picker }
)
assert(vim.bo[cleanup_buffer].bufhidden == "wipe")
vim.api.nvim_win_close(cleanup_window, true)
assert(not vim.api.nvim_buf_is_valid(cleanup_buffer))
vim.api.nvim_buf_delete(preview_buffer, { force = true })
api.state.current, api.state.active, api.agent.list =
    original_current, original_active, original_list

-- Formatting is pure: rendering a preview does not enter or mutate a session.
local lifecycle_calls = 0
local original_load = require("sess.api").session.load
require("sess.api").session.load = function(...)
    lifecycle_calls = lifecycle_calls + 1
    return original_load(...)
end
preview.format(session)
assert(lifecycle_calls == 0)
require("sess.api").session.load = original_load
