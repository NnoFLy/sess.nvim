fixture.setup()
local api = require("sess.api")
local state = require("sess.state")
local storage = require("sess.storage")

local one, two, three, empty =
    fixture.directory("one"),
    fixture.directory("two"),
    fixture.directory("three"),
    fixture.directory("empty")
local ok, _, a = api.session.create(one)
assert(ok)
local _, _, b = api.session.create(two)
local _, _, c = api.session.create(three)
assert(storage.write_workspace(two, {
    version = 1,
    anchor = two,
    active_ids = { b.id, a.id },
    current_id = a.id,
    previous_id = b.id,
    created_at = 10,
    last_used_at = 20,
}))
assert(storage.write_workspace(empty, { version = 1, anchor = empty, active_ids = {} }))
local corrupt = fixture.directory("corrupt")
vim.fn.writefile({ "broken" }, fixture.workspace_path(corrupt))

local listed, err, entries, warnings = api.workspace.list()
assert(listed, err)
assert(#entries == 2 and #warnings == 1)
local legacy_ok, legacy_err, anchors, legacy_warnings = api.resume.list()
assert(legacy_ok, legacy_err)
fixture.equal({ empty, two }, anchors)
assert(#legacy_warnings == 1)
local by_anchor = {}
for _, entry in ipairs(entries) do
    by_anchor[entry.record.anchor] = entry
end
package.loaded["telescope.finders"] = {
    new_table = function(spec)
        return spec
    end,
}
local providers = require("telescope._extensions.sess.providers")
local function result_for(finder, anchor)
    for _, entry in ipairs(finder.results) do
        local result = finder.entry_maker(entry)
        if result.value.id == anchor then
            return result
        end
    end
    error("missing workspace row: " .. anchor)
end

local finder = providers.finder("ws", { available_width = 100, mode = "detailed" })
fixture.equal("Listing warnings", finder._sess_listing)
local result = result_for(finder, two)
assert(result.display:match("^  · two%s+"))
assert(result.display:find(vim.fs.dirname(two), 1, true))
local empty_result = result_for(finder, empty)
local function session_count_column(result, count)
    local start = assert(result.display:find(count .. " sessions", 1, true))
    return vim.fn.strdisplaywidth(result.display:sub(1, start - 1))
end
fixture.equal(session_count_column(result, 2), session_count_column(empty_result, 0))
assert(result.display:match("2 sessions%s+last used .+ age .+$"))
assert(empty_result.display:match("0 sessions%s+last used .+ age .+$"))
fixture.equal(100, vim.fn.strdisplaywidth(result.display))
fixture.equal(100, vim.fn.strdisplaywidth(empty_result.display))

local function timing_highlight(metadata_group)
    local styled = result_for(
        providers.finder("ws", {
            available_width = 100,
            mode = "detailed",
            highlights = { cwd = "TelescopeResultsComment", metadata = metadata_group },
        }),
        two
    )
    local text, highlights = styled.display()
    local start = assert(text:find("last used", 1, true)) - 1
    for _, highlight in ipairs(highlights) do
        local range, group = unpack(highlight)
        if range[1] <= start and start < range[2] then
            return group
        end
    end
end
fixture.equal(nil, timing_highlight())
fixture.equal("TelescopeResultsNumber", timing_highlight("TelescopeResultsNumber"))

local narrow = result_for(providers.finder("ws", { available_width = 40, mode = "detailed" }), two)
assert(narrow.display:match("2 sessions$"))
assert(vim.fn.strdisplaywidth(narrow.display) <= 40)
assert(not result.display:find(b.metadata.name .. ", ", 1, true))
fixture.equal(b.metadata.name .. " " .. a.metadata.name, result.search_fields.session)
local selected = result.value.data
local provider = providers.by_key.ws
assert(provider.available(selected))
assert(
    table
        .concat(provider.preview(selected), "\n")
        :find(a.metadata.name .. " (opens focused)", 1, true)
)

-- Park the outgoing layout and preserve modified, non-file buffers.
local buf = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved work" })
local switched, switch_err = provider.enter(selected)
assert(switched, switch_err)
fixture.equal(
    { b.id, a.id },
    vim.tbl_map(function(item)
        return item.id
    end, api.state.active())
)
assert(api.state.current().id == a.id)
assert(api.state.prev().id == b.id)
local read, _, used = storage.read_workspace(two)
assert(read and used.last_used_at > 20 and used.created_at == 10)
local active = result_for(providers.finder("ws", { ascii_fallback = true }), two)
assert(
    active.display:match("^  %* two%s+"),
    "current workspace must not follow the focused session"
)
fixture.equal(result.ordinal, active.ordinal)
assert(vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].modified)
assert(state.get_view(c.id) ~= nil)

local observed
vim.api.nvim_create_autocmd("User", {
    pattern = "SessWorkspaceSwitched",
    once = true,
    callback = function(event)
        observed = {
            anchor = event.data.anchor,
            previous_anchor = event.data.previous_anchor,
            complete = event.data.complete,
            workspace = event.data.workspace,
            active = api.state.active(),
            current = api.state.current(),
        }
    end,
})
assert(api.workspace.switch_saved(empty, by_anchor[empty].identity))
fixture.equal({
    anchor = empty,
    previous_anchor = two,
    complete = true,
    workspace = { version = 1, anchor = empty, active_ids = {} },
    active = {},
}, observed)
assert(#api.state.active() == 0 and not api.state.current())
local active_empty =
    result_for(providers.finder("ws", { available_width = 100, mode = "compact" }), empty)
assert(active_empty.display:match("^  ● empty%s+.*0 sessions$"))
assert(vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].modified)
assert(not state.get_writable_workspace_anchor(), "opt-out must also cover manual switches")

assert(vim.uv.fs_unlink(fixture.workspace_path(two)))
local stale_ok, stale_err = api.workspace.switch_saved(two, selected.identity)
assert(not stale_ok and stale_err:find("changed"))
assert(not api.state.current(), "saved switch cannot fall back to another record or create")
assert(not vim.uv.fs_stat(fixture.workspace_path(two)))
assert(api.workspace.switch(two))
assert(api.state.current().id == b.id)
assert(not api.workspace.switch(corrupt), "damaged records must not be repaired")

local replace_snapshot = storage.replace_snapshot
storage.replace_snapshot = function()
    return false, "injected save failure"
end
local blank = result_for(providers.finder("ws"), empty).value.data
local stayed, save_err = api.workspace.switch_saved(empty, blank.identity)
storage.replace_snapshot = replace_snapshot
assert(not stayed and save_err:find("injected save failure"), save_err)
assert(api.state.current().id == b.id)
assert(api.workspace.available(empty, blank.identity))

-- An atomic replacement of identical data is still a different record.
assert(storage.write_workspace(empty, blank.record))
assert(not api.workspace.available(empty, blank.identity))
assert(not api.workspace.switch_saved(empty, blank.identity))
assert(api.state.current().id == b.id)

-- The directory command uses the resume API, but the publication opt-out
-- applies just as it does to the picker.
assert(api.resume.switch(three))
assert(api.state.current().id == c.id)
assert(api.resume.switch(one))
assert(api.state.current().id == a.id)
fixture.equal(nil, state.get_writable_workspace_anchor())
local exited, exit_err, published = api.resume.exit()
assert(exited, exit_err)
fixture.equal(nil, published)
assert(not vim.uv.fs_stat(fixture.workspace_path(three)))
assert(not vim.uv.fs_stat(fixture.workspace_path(one)))
