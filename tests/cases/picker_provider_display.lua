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
        detail = "Neovim",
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
    assert(text:find(cwd, 1, true) and vim.endswith(text, case.detail), text)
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
