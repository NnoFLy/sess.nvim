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
    local prefix = grouped and "│ " or ""
    local wide = result(90, { name = "Title", cwd = "Comment", mark = "Identifier" })
    local text, highlights = wide.display()
    assert(vim.startswith(text, prefix .. case.name), text)
    if key == "term" then
        assert(vim.endswith(text, session.metadata.name), text)
        assert(not text:find(cwd, 1, true) and not text:find("Neovim", 1, true), text)
    else
        assert(text:find(cwd, 1, true) and vim.endswith(text, case.detail), text)
    end
    fixture.equal({ { #prefix, #prefix + #case.name }, "Title" }, highlights[grouped and 2 or 1])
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
