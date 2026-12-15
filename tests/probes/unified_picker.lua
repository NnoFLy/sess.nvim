-- In an isolated Neovim, add Sess, Telescope and plenary to runtimepath and
-- run with :luafile. This needs the real Telescope prompt and key mappings.
local root = assert(vim.env.SESS_PROBE_ROOT)
vim.o.columns, vim.o.lines = 240, 45
local api = require("sess.api")
assert(
    require("sess").setup({ store_path = root .. "/store", auto_resume = false, auto_save = false })
)
require("sess.ui.command").setup()
local frontend, other, deleted = root .. "/frontend", root .. "/other", root .. "/deleted"
vim.fn.mkdir(frontend, "p")
vim.fn.mkdir(other, "p")
vim.fn.mkdir(deleted, "p")
local created, _, trash_target = api.session.create(deleted)
assert(created)
local ok, _, session = api.session.create(frontend)
assert(ok)
assert(api.session.set_mark(session, "a"))
local builtin = vim.api.nvim_get_current_buf()
local job = vim.fn.jobstart({ "sh", "-c", "echo picker-probe; sleep 20" }, { term = true })
assert(job > 0)
assert(api.agent.register(session, {
    id = "pi",
    name = "Pi",
    status = "working",
    bufnr = builtin,
    winid = vim.api.nvim_get_current_win(),
}))
local other_ok, _, other_session = api.session.create(other)
assert(other_ok)
assert(api.session.delete(trash_target.id))
assert(
    require("sess.storage").write_workspace(other, { version = 1, anchor = other, active_ids = {} })
)

local state = require("telescope.actions.state")
local labels = { "Sessions", "Terminals", "Workspaces", "Trash", "Agents", "Marks" }
local prefix = { "ss", "term", "ws", "trash", "agent", "mark" }
local prompt
local function picker()
    return state.get_current_picker(prompt)
end
local function wait_for(check, why)
    for _ = 1, 80 do
        if check() then
            return
        end
        coroutine.yield()
    end
    error(type(why) == "function" and why() or why)
end
local function text()
    return vim.api.nvim_buf_get_lines(prompt, 0, 1, false)[1]
end
local function expect(index, query)
    local expected = labels[index] .. " ❯ " .. query
    wait_for(function()
        return vim.api.nvim_get_current_buf() == prompt
            and text() == expected
            and picker()._sess_context == prefix[index]
    end, "expected " .. expected .. ", got " .. text())
end
local function press(keys)
    vim.api.nvim_input(keys)
    coroutine.yield()
end

local function preview_contains(needle)
    local last = "(no preview buffer)"
    wait_for(function()
        local previewer = picker().previewer
        local buf = previewer and previewer.state.bufnr
        if not buf or not vim.api.nvim_buf_is_valid(buf) then
            return false
        end
        last = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        return last:find(needle, 1, true) ~= nil
    end, function()
        return "missing preview content: " .. needle .. "; got " .. last:sub(1, 200)
    end)
end

local function open(command)
    vim.cmd(command)
    prompt = vim.api.nvim_get_current_buf()
end

local function select_provider(provider)
    wait_for(function()
        local row = picker():get_selection()
        return row and row.value.provider == provider
    end, "no selected row from " .. provider)
end

local steps = coroutine.create(function()
    open("Sess frntend")
    expect(1, "frntend")
    wait_for(function()
        local row = picker():get_selection()
        return row and row.value.id == session.id
    end, "frontend session not selected")
    press("<M-p>")
    local found, _, pinned = api.session.get(session.id)
    assert(found and pinned.metadata.pinned, "<M-p> did not pin the selected session")
    for i = 2, #labels do
        press("<Tab>")
        expect(i, "frntend")
    end
    press("<Tab>")
    expect(1, "frntend")
    for i = #labels, 1, -1 do
        press("<S-Tab>")
        expect(i, "frntend")
    end
    press("<S-Tab>")
    expect(6, "frntend")
    press("<C-u>")
    expect(6, "")
    press("<BS>")
    expect(1, "")

    -- Paste a prefix into the prompt, then type a second prefix a key at a time.
    vim.api.nvim_paste("term: frontend", false, -1)
    coroutine.yield()
    expect(2, "frontend")
    wait_for(function()
        local row = picker():get_selection()
        return row and row.value.provider == "term"
    end, "expected a terminal on frontend")
    preview_contains("picker-probe")
    press("<C-u>")
    for character in ("agent: "):gmatch(".") do
        press(character)
    end
    expect(5, "")
    press("pi")
    expect(5, "pi")
    select_provider("agent")
    preview_contains("Status: working")
    press("<BS>")
    expect(5, "p")
    press("<C-u>")
    local path_query = root .. "/front"
    press("ss: " .. path_query)
    expect(1, path_query)
    wait_for(function()
        local row = picker():get_selection()
        return row and row.value.directory and row.value.path == frontend
    end, "no matching directory selected")
    press("<Tab>")
    expect(1, frontend .. "/")
    press("<C-u>")
    local directory_query = root .. "/"
    press(directory_query)
    expect(1, directory_query)
    wait_for(function()
        local manager = picker().manager
        return manager and manager:num_results() >= 2
    end, "expected multiple directory rows")
    local function expect_previous_row(mode)
        local current_picker = picker()
        current_picker:set_selection(current_picker:get_row(2))
        press("<C-p>")
        current_picker = picker()
        assert(
            current_picker:get_selection_row() == current_picker:get_row(1),
            "<C-p> did not select the previous row in " .. mode .. " mode"
        )
        expect(1, directory_query)
    end
    expect_previous_row("insert")
    press("<Esc>")
    assert(vim.fn.mode() == "n" and vim.api.nvim_get_current_buf() == prompt)
    expect_previous_row("normal")
    press("i")
    press("<C-u>")
    press("term: frontend")
    expect(2, "frontend")
    wait_for(function()
        local row = picker():get_selection()
        return row and row.value.provider == "term"
    end, "terminal disappeared after context cycle")
    press("<C-d>")
    assert(vim.fn.jobwait({ job }, 0)[1] == -1, "inactive session mapping stopped a built-in job")
    assert(api.state.current().id == other_session.id, "browsing changed current session")
    press("<CR>")
    wait_for(function()
        return api.state.current().id == session.id and vim.api.nvim_get_current_buf() == builtin
    end, "terminal activation did not return to the original buffer")

    open("Sess trash: deleted")
    expect(4, "deleted")
    select_provider("trash")
    preview_contains("Snapshot: ")
    press("<CR>")
    wait_for(function()
        return api.session.get(trash_target.id)
    end, "trash activation did not restore")
    expect(4, "deleted")
    assert(api.state.current().id == session.id, "trash activation loaded the restored session")
    press("<Esc>")
    if vim.api.nvim_get_current_buf() == prompt then
        press("<Esc>")
    end

    open("Sess ws: other")
    expect(3, "other")
    select_provider("ws")
    preview_contains("Empty workspace")
    press("<CR>")
    wait_for(function()
        return api.state.current() == nil
    end, "empty workspace did not clear current session")

    open("Sess mark: a")
    expect(6, "a")
    select_provider("mark")
    preview_contains("Mark: @a")
    assert(vim.fn.mode() == "i", "expected the picker to start in Insert mode")
    press("?")
    wait_for(function()
        return vim.api.nvim_get_current_buf() ~= prompt
    end, "context help did not open")
    local help = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    assert(help:find("ss:  term:  ws:  trash:  agent:  mark:", 1, true))
    assert(help:find("Edit marks", 1, true))
    assert(vim.fn.mode() == "n", "help opened in Insert mode")
    press("q")
    expect(6, "a")
    assert(vim.fn.mode() == "i", "closing help did not restore Insert mode")
    press("z")
    expect(6, "az")
    press("<BS>")
    expect(6, "a")
    press("<Left>")
    press("?")
    assert(vim.api.nvim_get_current_buf() ~= prompt and vim.fn.mode() == "n")
    press("<Esc>")
    expect(6, "a")
    assert(vim.fn.mode() == "i")
    press("z")
    expect(6, "za")
    press("<BS>")
    expect(6, "a")
    press("<Esc>")
    assert(vim.fn.mode() == "n")
    press("?")
    assert(vim.api.nvim_get_current_buf() ~= prompt and vim.fn.mode() == "n")
    press("<Esc>")
    expect(6, "a")
    assert(vim.fn.mode() == "n", "closing help did not preserve Normal mode")
    press("A")

    assert(api.session.set_mark(other_session, "a", { replace = true }))
    press("<CR>")
    expect(6, "a")
    assert(api.state.current() == nil, "stale mark activated a replacement target")
    wait_for(function()
        local row = picker():get_selection()
        return row and row.value.data.id == other_session.id
    end, "stale mark did not refresh")
    press("<CR>")
    wait_for(function()
        return api.state.current() and api.state.current().id == other_session.id
    end, "mark activation did not load the refreshed target")

    assert(api.session.load(other_session.id))
    open("Sess agent: status=working")
    expect(5, "status=working")
    select_provider("agent")
    press("<CR>")
    wait_for(function()
        return api.state.current().id == session.id and vim.api.nvim_get_current_buf() == builtin
    end, "agent activation did not focus the live terminal")
end)

local function tick()
    local ok, err = coroutine.resume(steps)
    if not ok then
        io.stderr:write(debug.traceback(steps, tostring(err)) .. "\n")
        vim.cmd("cquit 1")
    elseif coroutine.status(steps) == "dead" then
        print("PASS real Telescope unified picker")
        vim.cmd("qa!")
    else
        vim.defer_fn(tick, 40)
    end
end
vim.schedule(tick)
