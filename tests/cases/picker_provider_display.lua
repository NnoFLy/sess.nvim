fixture.setup()
package.loaded["telescope.finders"] = {
    new_table = function(spec)
        return spec
    end,
}
local providers = require("telescope._extensions.sess.providers")
local cwd = "/code/long-parent/親/project"
local session = { id = "id", metadata = { name = "編輯器", cwd = cwd } }
local cases = {
    term = {
        data = {
            kind = "builtin",
            name = "term://" .. cwd .. "//42:zsh",
            terminal = { running = true },
            buf = 1,
            job = 2,
            session = session,
        },
        name = "zsh",
        field = "command",
        query = "//42:zsh",
    },
    agent = {
        data = {
            agent = { id = "pi", name = "Pi", status = "working", info = "my task" },
            identity = {},
            session = session,
        },
        name = "Pi",
        detail = "working",
        field = "info",
        query = "my task",
    },
    trash = {
        data = { key = "snapshot", deleted_at = 1740012345, metadata = session.metadata },
        name = session.metadata.name,
        detail = os.date("%Y-%m-%d %H:%M", 1740012345),
        field = "deleted",
        query = os.date("%Y-%m-%d %H:%M:%S", 1740012345),
    },
    mark = {
        data = { mark = "a", id = session.id, session = session },
        name = session.metadata.name,
        detail = "@a",
        field = "mark",
        query = "@a",
    },
}

for key, case in pairs(cases) do
    providers.by_key[key].list = function()
        return true, nil, { case.data }
    end
    local function result(width, highlights)
        local finder = providers.finder(key, { available_width = width, highlights = highlights })
        return finder.entry_maker(finder.results[1])
    end
    local grouped = key == "term" or key == "agent"
    local prefix = (grouped and "│ " or "")
        .. (key == "agent" and "󰚩 " or key == "term" and " " or "")
    local wide = result(90, { name = "Title", cwd = "Comment", mark = "Identifier" })
    local text, highlights = wide.display()
    assert(vim.startswith(text, prefix .. case.name), text)
    if key == "term" then
        assert(vim.endswith(text, "●"), text)
        assert(not text:find(cwd, 1, true) and not text:find("Neovim", 1, true), text)
    else
        assert(text:find(cwd, 1, true) and vim.endswith(text, case.detail), text)
    end
    fixture.equal({ { #prefix, #prefix + #case.name }, "Title" }, highlights[grouped and 3 or 1])
    assert(wide.search_fields[case.field]:find(case.query, 1, true))
    local narrow = result(14)
    local narrow_text = grouped and narrow.display() or narrow.display
    assert(vim.startswith(narrow_text, prefix .. case.name), narrow_text)
    assert(vim.fn.strdisplaywidth(narrow_text) <= 14, narrow_text)
    assert(not narrow_text:find(cwd, 1, true))
    fixture.equal(wide.ordinal, narrow.ordinal)
    fixture.equal(wide.search_fields, narrow.search_fields)
    fixture.equal(wide.value.id, narrow.value.id)
    assert(narrow.value.data == case.data)
end

local report = "/code/a very long terminal directory name/with spaces/作業"
local terminal_entry = cases.term.data
local listing =
    { entries = { terminal_entry }, ok = true, directories = { [terminal_entry] = report } }
local function terminal_row(width)
    local finder = providers.finder("term", { available_width = width }, nil, listing)
    local entry = finder.entry_maker(terminal_entry)
    local text = type(entry.display) == "function" and entry.display() or entry.display
    assert(vim.fn.strdisplaywidth(text) <= width, text)
    fixture.equal(report, entry.value.reported_directory)
    fixture.equal(cwd, entry.search_fields.cwd)
    assert(not entry.ordinal:find(report, 1, true))
    return text
end
local with_directory = terminal_row(65)
assert(with_directory:find("/code/", 1, true) and vim.endswith(with_directory, "/作業"))
assert(not with_directory:find("OSC 7:", 1, true), with_directory)
assert(not with_directory:find(report, 1, true), with_directory)
assert(not terminal_row(14):find("/", 1, true))

local function persistent(id, pid, running, result)
    return {
        kind = "persistent",
        session = session,
        terminal = {
            id = id,
            owner = session.id,
            session = "$1",
            window = "@2",
            pane = "%" .. pid,
            server = 101,
            pid = pid,
            command = "same label",
            running = running,
            status = result,
        },
    }
end
local running, retained = persistent("running", 102, true), persistent("finished", 103, false, 8)
local listings, directories = 0, 0
providers.by_key.term.list = function(options)
    listings = listings + 1
    if listings == 1 then
        fixture.equal(nil, options)
        return true, nil, { running }
    end
    fixture.equal({ completed = true, session = session.id }, options)
    return true, nil, { retained, running }, { "partial discovery" }
end
local tmux = require("sess.terminal.tmux")
local directory_async = tmux.directory_async
tmux.directory_async = function(record, callback)
    fixture.equal(running.terminal, record)
    directories = directories + 1
    callback(report)
end
local function quiet() end
local live, cancel_live = providers.terminal_listing(quiet)
fixture.equal({ running }, live.entries)
assert(not live.show_completed)
cancel_live()
local combined, cancel =
    providers.terminal_listing(quiet, { completed = true, session = session.id })
assert(combined.show_completed and combined.warnings)
combined.refresh_directory(retained)
fixture.equal(2, directories)
providers.associate_terminals(combined, {
    entries = {
        {
            session = session,
            identity = { persistent = running.terminal },
            agent = { status = "blocked" },
        },
        {
            session = session,
            identity = { persistent = retained.terminal },
            agent = { status = "blocked" },
        },
    },
})
local grouped = providers.finder("term", { available_width = 100 }, nil, combined)
local result, live_result = grouped.entry_maker(retained), grouped.entry_maker(running)
fixture.equal(2, result.terminal_group)
fixture.equal(1, live_result.terminal_group)
fixture.equal("Listing warnings", grouped._sess_listing)
fixture.equal("same label", result.search_fields.command)
fixture.equal(session.metadata.name, result.search_fields.session)
fixture.equal(cwd, result.search_fields.cwd)
fixture.equal("exit 8", result.search_fields.status)
fixture.equal("blocked", live_result.search_fields.status)
fixture.equal(nil, result.value.agent_entry)
fixture.equal(nil, result.value.reported_directory)
assert(result.display():find("Completed", 1, true) and vim.endswith(result.display(), "!"))
assert(
    live_result.display():find("Live", 1, true)
        and live_result.display():find("󰚩", 1, true)
        and live_result.display():find("!", 1, true)
)
cancel()
tmux.directory_async = directory_async

local display = require("telescope._extensions.sess.result_display")
local workspaces = {
    display.workspace("/code/personal/nvim", true, "1 session"),
    display.workspace("/code/work/nvim", false, "0 sessions"),
}
local render = display.columns(workspaces, { available_width = 50 })
assert(render(1):match("^● nvim%s+/code/personal%s+1 session$"))
assert(render(2):match("^· nvim%s+/code/work%s+0 sessions$"))

-- A long name and a multibyte marker still fit when ambiguous glyphs are double-width.
vim.o.ambiwidth = "double"
local narrow = display.columns({
    display.workspace("/some/parent/a very long 工作區", true, "10 sessions"),
}, { available_width = 12 })
assert(vim.startswith(narrow(1), "● "))
assert(vim.fn.strdisplaywidth(narrow(1)) <= 12, narrow(1))
