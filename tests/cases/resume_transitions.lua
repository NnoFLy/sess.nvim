local root = fixture.root
local path = fixture.workspace_path()
local function after(code)
    return "after_startup(function()\n" .. code .. "\nend)"
end
local setup = [[
local root = vim.env.SESS_TEST_ROOT
local api = require("sess.api")
]]
fixture.startup(setup .. [[
assert(require("sess").setup({ store_path = root .. "/store", auto_resume = false, auto_save = false }))
]] .. after([[
for _, id in ipairs({ "a", "b", "c", "d" }) do
    local dir = root .. "/" .. id
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ "context " .. id }, dir .. "/file.txt")
    assert(api.session.create(dir, { id = id }))
    vim.cmd.edit(dir .. "/file.txt")
    assert(api.session.save())
end
]]))
assert(vim.fn.mkdir(vim.fs.dirname(path), "p") == 1)
local function publish()
    local bytes = vim.json.encode({
        version = 1,
        anchor = root,
        active_ids = { "a", "b", "c", "d" },
        current_id = "d",
        previous_id = "c",
    })
    bytes = bytes .. " "
    vim.fn.writefile({ bytes }, path)
    return bytes
end
local function restore(hooks, assertions, events)
    local bytes = publish()
    local output = fixture.startup(setup .. string.format(
        [[
local seen = {}
assert(require("sess").setup({ store_path = root .. "/store", auto_save = false,
    tabline = { enabled = false }, hooks = %s }))
]],
        hooks
    ) .. (events or "") .. after(assertions))
    if output.stderr:find("workspace changes will not be remembered", 1, true) then
        fixture.equal({ bytes }, vim.fn.readfile(path))
    end
    return output
end
local partial = [[
assert(api.state.current().id == "d")
assert(vim.deep_equal({ "a", "c", "d" }, vim.tbl_map(function(s) return s.id end, api.state.active())))
assert(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "context d")
]]
local before = restore(
    [[{
    before_transition = function(event)
        if event.session.id == "b" then error("before veto") end
    end,
    after_operation = function(event)
        assert(api.state.current().id == event.current.id)
        local ok, err = api.session.unload()
        assert(not ok and err:find("already in progress", 1, true))
        if event.operation == "load" then error("committed load warning") end
    end,
}]],
    partial
)
assert(before.stderr:find("before veto", 1, true))
assert(before.stderr:find("workspace changes will not be remembered", 1, true))
assert(before.stderr:find("committed load warning", 1, true))

-- A snapshot can pass preflight but fail during restore. Earlier commits stay
-- active, replay continues with C/D, and outgoing save diagnostics survive.
local failed_restore = restore(
    [[{
    after_operation = function(event)
        if event.operation == "save" then error("outgoing save warning") end
    end,
}]],
    partial,
    [[
local editor = require("sess.editor")
local restore_view = editor.restore
editor.restore = function(view, rollback)
    local diagnostics = restore_view(view, rollback)
    if not rollback and view.cwd == root .. "/b" then
        error("injected restore failure")
    end
    return diagnostics
end
]]
)
assert(failed_restore.stderr:find("injected restore failure", 1, true), failed_restore.stderr)
assert(failed_restore.stderr:find("outgoing save warning", 1, true), failed_restore.stderr)
assert(failed_restore.stderr:find("workspace changes will not be remembered", 1, true))

-- If the recorded current fails to load, choose the first successful member.
-- The fallback is a committed live-view selection with the recorded previous.
local fallback = restore(
    [[{
    before_transition = function(event)
        if event.session.id == "d" then error("selected veto") end
    end,
    after_operation = function(event)
        if event.operation == "load" then
            assert(api.state.current().id == event.current.id)
            if event.current.id == "a" then
                assert(require("sess.state").get_prev_session().id == "c")
            end
        end
    end,
}]],
    [[
assert(api.state.current().id == "a")
assert(vim.deep_equal({ "a", "b", "c" }, vim.tbl_map(function(s) return s.id end, api.state.active())))
assert(vim.api.nvim_get_current_line() == "context a")
assert(require("sess.state").get_prev_session().id == "c")
assert(api.session.last())
assert(api.state.current().id == "c")
]]
)
assert(fallback.stderr:find("selected veto", 1, true))
assert(fallback.stderr:find("workspace changes will not be remembered", 1, true))
assert(not fallback.stderr:find("after_operation failed", 1, true), fallback.stderr)

-- After hooks/subscribers run after commits, cannot recurse, and do not halt
-- restoration. Ordinary outgoing transition saves continue to be observed.
local complete = restore(
    [[{
    before_transition = function(event)
        assert(event.operation == "load")
        seen[#seen + 1] = event.session.id
    end,
    after_operation = function(event)
        assert(api.state.current().id == event.current.id)
        local ok, err = api.session.load("a")
        assert(not ok and err:find("already in progress", 1, true))
        error("after warning " .. event.operation)
    end,
}]],
    [[
assert(api.state.current().id == "d")
assert(#api.state.active() == 4)
assert(vim.deep_equal({ "a", "b", "c", "d" }, seen))
assert(vim.g.saves == 3)
]],
    [[
vim.g.saves = 0
vim.api.nvim_create_autocmd("User", { pattern = "SessSaved", callback = function(event)
    assert(api.state.current().id == event.data.current.id)
    vim.g.saves = vim.g.saves + 1
end })
vim.api.nvim_create_autocmd("User", { pattern = "SessLoaded", callback = function(event)
    assert(api.state.current().id == event.data.session.id)
    error("subscriber warning")
end })
]]
)
assert(complete.stderr:find("after warning", 1, true))
assert(complete.stderr:find("subscriber warning", 1, true))
assert(not complete.stderr:find("workspace changes will not be remembered", 1, true))
local published = vim.fn.readfile(path)[1]
fixture.equal("d", vim.json.decode(published).current_id)
assert(not published:match("%s$"), "observer warnings blocked publication")
