-- In an isolated Neovim, add Sess, Telescope and plenary to runtimepath and
-- run with :luafile. This needs the real Telescope prompt and key mappings.
local root = assert(vim.env.SESS_PROBE_ROOT)
vim.o.columns, vim.o.lines = 240, 45
local api = require("sess.api")
local storage = require("sess.storage")
local configured = root .. "/configured-project"
vim.fn.mkdir(configured, "p")
assert(require("sess").setup({
    store_path = root .. "/store",
    paths = { configured },
    auto_resume = false,
    auto_save = false,
}))
vim.cmd.runtime("plugin/sess.lua")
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
local job = vim.fn.jobstart({
    "sh",
    "-c",
    [[echo picker-probe; while read -r dir; do printf '\033]7;file:///%s\007' "$dir"; done]],
}, { term = true })
assert(job > 0)
assert(api.agent.register(session, {
    id = "pi",
    name = "Pi",
    status = "working",
    bufnr = builtin,
}))
local other_ok, _, other_session = api.session.create(other)
assert(other_ok)
assert(api.session.delete(trash_target.id))
assert(storage.write_workspace(other, { version = 1, anchor = other, active_ids = {} }))

local state = require("telescope.actions.state")
local terminal_provider = require("telescope._extensions.sess.providers").by_key.term
local list_terminals = terminal_provider.list
local terminal_listings = 0
terminal_provider.list = function()
    terminal_listings = terminal_listings + 1
    return list_terminals()
end
local labels = { "Sessions", "Terminals", "Workspaces", "Trash", "Agents", "Marks", "Worktrees" }
local prefix = { "ss", "term", "ws", "trash", "agent", "mark", "wt" }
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

local function status_contains(needle)
    wait_for(function()
        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(prompt, -1, 0, -1, { details = true })) do
            for _, chunk in ipairs(mark[4].virt_text or {}) do
                if chunk[1]:find(needle, 1, true) then
                    local position = mark[4].virt_text_pos
                    assert(
                        position == "eol_right_align" or position == "eol",
                        "status can overlap the query"
                    )
                    return true
                end
            end
        end
    end, "missing picker status: " .. needle)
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
    local long_query = string.rep("wide界", vim.o.columns)
    open("Sess " .. long_query)
    expect(1, long_query)
    assert(vim.fn.strdisplaywidth(text()) > vim.api.nvim_win_get_width(picker().prompt_win))
    status_contains("<Tab> contexts")
    require("telescope.actions").close(prompt)
    coroutine.yield()

    open("Sess configured-project")
    expect(1, "configured-project")
    wait_for(function()
        local row = picker():get_selection()
        return row and row.value.directory and row.value.path == configured
    end, "configured directory did not appear in Sessions search")
    status_contains("<CR> Create session")
    press("<CR>")
    wait_for(function()
        local current = api.state.current()
        return current and current.metadata.cwd == configured
    end, "Enter did not create and load a session for the configured directory")
    local found, err, saved = api.session.get_by_path(configured)
    assert(found, err)
    assert(saved and saved.id == api.state.current().id)
    assert(api.session.load(other_session.id))

    -- A failed transition must leave focus in the editor until the user
    -- resumes. Reopening must reselect by identity without replaying Enter.
    for _, name in ipairs({ "resume-alpha", "resume-beta" }) do
        local directory = root .. "/" .. name
        vim.fn.mkdir(directory, "p")
        assert(api.session.create(directory))
    end
    assert(api.session.load(other_session.id))
    local origin = vim.api.nvim_get_current_win()
    local load_session = api.session.load
    local closed_prompt, attempts = nil, 0
    api.session.load = function()
        assert(vim.api.nvim_get_current_win() == origin)
        assert(vim.fn.bufwinid(closed_prompt) == -1)
        attempts = attempts + 1
        return false, "injected picker transition failure"
    end
    open("Sess ss: name=resume")
    expect(1, "name=resume")
    wait_for(function()
        local manager = picker().manager
        return manager and manager:num_results() == 2
    end, "the picker should find both resume targets")
    status_contains("<CR> Load session")
    local first = picker():get_selection().value.id
    press("<C-n>")
    local target = picker():get_selection().value
    assert(target.id ~= first)
    closed_prompt = prompt
    press("<CR>")
    assert(attempts == 1 and vim.api.nvim_get_current_win() == origin)
    vim.cmd.SessPickerResume()
    prompt = vim.api.nvim_get_current_buf()
    expect(1, "name=resume")
    wait_for(function()
        local entry = picker():get_selection()
        return entry and entry.value.id == target.id
    end, "the resumed search did not reselect the same identity")
    assert(attempts == 1, "resume replayed the failed load")
    closed_prompt = prompt
    press("<CR>")
    assert(attempts == 2 and vim.api.nvim_get_current_win() == origin)
    assert(api.session.delete(target))
    vim.cmd.SessPickerResume()
    prompt = vim.api.nvim_get_current_buf()
    expect(1, "name=resume")
    wait_for(function()
        local entry = picker():get_selection()
        return entry and entry.value.id == first and picker().manager:num_results() == 1
    end, "the resumed search kept a deleted target")
    assert(attempts == 2)
    vim.cmd.SessPickerResume()
    assert(vim.api.nvim_get_current_buf() == prompt, "resume is one-shot")
    require("telescope.actions").close(prompt)
    assert(vim.api.nvim_get_current_win() == origin)
    vim.cmd.SessPickerResume()
    assert(
        vim.api.nvim_get_current_win() == origin,
        "ordinary cancellation must not offer to resume"
    )
    api.session.load = function(id)
        local success, failure, item = load_session(id)
        return success, failure, item, { "injected picker diagnostic after commit" }
    end
    open("Sess name=resume")
    expect(1, "name=resume")
    status_contains("<CR> Load session")
    press("<CR>")
    assert(api.state.current().id == first)
    local destination = vim.api.nvim_get_current_win()
    vim.cmd.SessPickerResume()
    assert(vim.api.nvim_get_current_win() == destination, "committed load must not offer to resume")
    api.session.load = load_session
    assert(api.session.load(other_session.id))
    assert(api.session.delete(first))

    open("Sess frntend")
    expect(1, "frntend")
    wait_for(function()
        local row = picker():get_selection()
        return row and row.value.id == session.id
    end, "frontend session not selected")
    press("<M-p>")
    local found, _, pinned = api.session.get(session.id)
    assert(found and pinned.metadata.pinned, "<M-p> did not pin the selected session")
    preview_contains("Pi  working")
    assert(api.agent.update(session, "pi", { status = "done" }))
    preview_contains("Pi  finished")
    expect(1, "frntend")
    assert(picker():get_selection().value.id == session.id)
    assert(api.agent.update(session, "pi", { status = "working" }))
    for i = 2, #labels do
        press("<Tab>")
        expect(i, "frntend")
        if i == 3 then
            assert(not picker().preview_win, "Workspaces must use the full result width")
        elseif i == 4 then
            assert(picker().preview_win, "leaving Workspaces must restore the preview")
        end
    end
    press("<Tab>")
    expect(1, "frntend")
    for i = #labels, 1, -1 do
        press("<S-Tab>")
        expect(i, "frntend")
    end
    press("<S-Tab>")
    expect(7, "frntend")
    press("<C-u>")
    expect(7, "")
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
    preview_contains("Agent status: working")
    local terminal_id = picker():get_selection().value.id
    local listings_before_update = terminal_listings
    assert(api.agent.update(session, "pi", { status = "blocked" }))
    preview_contains("Agent status: needs input")
    expect(2, "frontend")
    assert(picker():get_selection().value.id == terminal_id)
    assert(terminal_listings == listings_before_update, "status-only refresh relisted terminals")
    if vim.fn.exists("##TermRequest") == 1 then
        vim.fn.chansend(job, "reported%20path\n")
        preview_contains("Last reported directory: /reported path")
        press("?")
        wait_for(function()
            local lines = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
            return lines:find("Last reported directory: /reported path", 1, true)
                and lines:find("Refresh selected terminal directory", 1, true)
                and lines:find("Inspect", 1, true)
                and lines:find("Acknowledge", 1, true)
        end, "terminal help did not show the selected terminal details")
        press("q")
        expect(2, "frontend")
    end
    press("<C-u>")
    for character in ("agent: "):gmatch(".") do
        press(character)
    end
    expect(5, "")
    press("pi")
    expect(5, "pi")
    select_provider("agent")
    preview_contains("Status: needs input")
    local selection_id = picker():get_selection().value.id
    assert(api.agent.update(session, "pi", { status = "working" }))
    preview_contains("Status: working")
    expect(5, "pi")
    assert(picker():get_selection().value.id == selection_id)
    local current_id = api.state.current().id
    press("<C-o>")
    wait_for(function()
        local lines = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
        return lines:find("Agent: Pi", 1, true) and lines:find("Explicit status", 1, true)
            or lines:find("Agent: Pi", 1, true) and lines:find("Evidence:", 1, true)
    end, "Inspect did not show the selected agent's safe details")
    press("q")
    expect(5, "pi")
    assert(picker():get_selection().value.id == selection_id)
    assert(api.state.current().id == current_id)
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
    preview_contains("Pi  working")
    expect(1, path_query)
    assert(picker():get_selection().value.path == frontend)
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
    local terminal_prompt, terminal_results = prompt, picker().results_bufnr
    press("<CR>")
    wait_for(function()
        return api.state.current().id == session.id and vim.api.nvim_get_current_buf() == builtin
    end, "terminal activation did not return to the original buffer")
    wait_for(function()
        return not vim.api.nvim_buf_is_valid(terminal_prompt)
            and not vim.api.nvim_buf_is_valid(terminal_results)
    end, "cross-session terminal activation leaked Telescope scratch buffers")

    open("Sess trash: deleted")
    expect(4, "deleted")
    select_provider("trash")
    status_contains("<CR> Restore snapshot")
    preview_contains("Snapshot: ")
    press("<CR>")
    wait_for(function()
        return api.session.get(trash_target.id)
    end, "trash activation did not restore")
    expect(4, "deleted")
    assert(api.state.current().id == session.id, "trash activation loaded the restored session")
    status_contains("No snapshots match")
    press("<Esc>")
    if vim.api.nvim_get_current_buf() == prompt then
        press("<Esc>")
    end

    open("Sess ws: other")
    expect(3, "other")
    select_provider("ws")
    assert(not picker().preview_win)
    status_contains("<CR> Switch workspace")
    local function expect_detailed_workspace(marker)
        local display = picker():get_selection().display()
        assert(display:match("^  " .. marker .. " other%s+"), display)
        assert(display:find("0 sessions", 1, true), display)
        assert(display:find("last used ", 1, true) and display:find("age ", 1, true), display)
    end
    expect_detailed_workspace("·")
    press("<CR>")
    wait_for(function()
        return api.state.current() == nil
    end, "empty workspace did not clear current session")

    local workspace = root .. "/workspace with spaces"
    vim.fn.mkdir(workspace, "p")
    local absolute_query = root .. "/worksp"
    open("Sess ws: " .. absolute_query)
    expect(3, absolute_query)
    local function expect_workspace_directory()
        wait_for(function()
            local row = picker():get_selection()
            return row and row.value.directory and row.value.path == workspace
        end, "no workspace directory selected")
    end
    expect_workspace_directory()
    assert(not picker().preview_win)
    press("<C-u>")
    expect(3, "")
    select_provider("ws")
    expect_detailed_workspace("●")
    press("../worksp")
    expect(3, "../worksp")
    expect_workspace_directory()
    press("<Tab>")
    expect(3, "../workspace with spaces/")
    expect_workspace_directory()
    local confirm = vim.fn.confirm
    local confirmations = 0
    vim.fn.confirm = function()
        confirmations = confirmations + 1
        return 2
    end
    press("<M-p>")
    assert(not picker()._sess_action_pending, "pinning a directory locked the picker")
    press("<C-d>")
    assert(
        not picker()._sess_action_pending,
        "deleting a directory in Insert mode locked the picker"
    )
    press("<Esc>")
    assert(vim.fn.mode() == "n" and vim.api.nvim_get_current_buf() == prompt)
    press("dd")
    assert(
        not picker()._sess_action_pending,
        "deleting a directory in Normal mode locked the picker"
    )
    vim.fn.confirm = confirm
    assert(confirmations == 0, "mutating a directory asked for confirmation")
    local read, _, record = storage.read_workspace(workspace)
    assert(read and not record, "mutating a directory wrote a workspace record")
    expect_workspace_directory()
    press("<CR>")
    wait_for(function()
        return require("sess.state").get_workspace_anchor() == workspace
            and api.state.current()
            and api.state.current().metadata.cwd == workspace
    end, "directory activation did not switch to a new workspace")
    assert(api.workspace.switch(other))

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
    assert(help:find("Clear selected mark", 1, true))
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

    open("Sess mark: a")
    expect(6, "a")
    select_provider("mark")
    local confirm_mark = vim.fn.confirm
    vim.fn.confirm = function(question)
        assert(question:find("Clear mark @a", 1, true))
        return 1
    end
    press("<C-d>")
    vim.fn.confirm = confirm_mark
    expect(6, "a")
    wait_for(function()
        return not api.session.get_by_mark("a") and picker().manager:num_results() == 0
    end, "cleared mark remained in the picker")
    press("<Esc>")
    press("<Esc>")

    assert(api.session.load(other_session.id))
    open("Sess agent: status=working")
    expect(5, "status=working")
    select_provider("agent")
    press("<CR>")
    wait_for(function()
        return api.state.current().id == session.id and vim.api.nvim_get_current_buf() == builtin
    end, "agent activation did not focus the live terminal")

    local function git(...)
        local result =
            vim.system(vim.list_extend({ "git", "-C", frontend }, { ... }), { text = true }):wait()
        assert(result.code == 0, result.stderr)
        return vim.trim(result.stdout)
    end
    git("init", "-b", "main")
    git(
        "-c",
        "user.name=Sess Test",
        "-c",
        "user.email=test@example.invalid",
        "commit",
        "--allow-empty",
        "-m",
        "initial"
    )
    git("branch", "feat/authentication")
    git("remote", "add", "origin", frontend)
    local head = git("rev-parse", "HEAD")
    git("update-ref", "refs/remotes/origin/main", head)
    git("update-ref", "refs/remotes/origin/feat/preview", head)
    git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")

    local worktree = require("sess.worktree")
    local discover = worktree.discover
    local requests = {}
    worktree.discover = function(directory, callback)
        assert(directory == frontend, directory)
        requests[#requests + 1] = callback
    end
    local repo = assert(discover(frontend))
    local worktree_finder = require("telescope._extensions.sess.providers").worktree_finder
    local function rows_by_kind(display)
        local by_kind = {}
        for _, entry in ipairs(worktree_finder(repo, "feat/auth", nil, nil, display).results) do
            by_kind[entry.value.data.row.kind] = entry
        end
        return by_kind
    end
    local wide = rows_by_kind({ available_width = 80 })
    local narrow = rows_by_kind({ available_width = 22 })
    local ascii = rows_by_kind({ available_width = 80, ascii_fallback = true })
    assert(wide.worktree.display:match("^● main%s+current"))
    assert(wide.worktree.display:find("no remove (main)", 1, true))
    assert(wide["local"].display:match("^%+ feat/authentication%s+local branch"))
    assert(wide.remote.display:match("^%+ origin/feat/preview%s+remote branch"))
    assert(wide.new.display:match("^%+ feat/auth%s+new branch"))
    assert(ascii.worktree.display:match("^%* main"))
    assert(ascii.new.display:match("^%+ feat/auth"))
    assert(narrow["local"].display:match("^%+ feat/"))
    assert(not narrow["local"].display:find("local branch", 1, true))
    assert(vim.fn.strdisplaywidth(narrow["local"].display) <= 22)
    assert(narrow["local"].ordinal == wide["local"].ordinal)
    assert(vim.deep_equal(narrow["local"].search_fields, wide["local"].search_fields))

    open("Sess wt:feat/auth")
    expect(7, "feat/auth")
    press("<C-r>")
    assert(#requests == 2, "refresh must issue one new discovery request")
    requests[2](repo)
    select_provider("wt")
    local function selected_worktree()
        return picker():get_selection().value.data.row
    end
    assert(
        selected_worktree().kind == "local" and selected_worktree().branch == "feat/authentication"
    )
    requests[1](nil, "stale discovery failure")
    coroutine.yield()
    assert(selected_worktree().kind == "local", "stale callback changed the refreshed results")
    preview_contains("refs/heads/feat/authentication")
    assert(picker().prompt_title == "Worktrees · frontend")
    status_contains("<CR> Review worktree creation")
    press("<C-n>")
    assert(selected_worktree().kind == "new", "virtual row must follow fuzzy matches")
    preview_contains("Proposed path: " .. frontend .. ".worktrees/feat/auth")
    press("<C-p>")
    assert(selected_worktree().kind == "local")
    press("<C-u>")
    expect(7, "")
    status_contains("<CR> Open worktree")
    status_contains("No remove (main)")
    press("<C-n>")
    assert(selected_worktree().kind == "local")
    status_contains("<CR> Review worktree creation")
    press("<C-p>")
    status_contains("<CR> Open worktree")
    press("feat/auth")
    expect(7, "feat/auth")
    press("<C-n>")
    assert(selected_worktree().kind == "new")
    local prompted = 0
    local input = vim.ui.input
    vim.ui.input = function(_, callback)
        prompted = prompted + 1
        callback(nil)
    end
    press("<CR>")
    expect(7, "feat/auth")
    assert(prompted == 1 and not vim.uv.fs_stat(frontend .. ".worktrees"))
    press("<C-r>")
    assert(#requests == 3)
    press("<Tab>")
    expect(1, "feat/auth")
    requests[3](nil, "stale callback after leaving Worktrees")
    coroutine.yield()
    expect(1, "feat/auth")
    assert(picker().prompt_title:match("^Sess"))
    status_contains("<Tab> contexts")

    worktree.discover = discover
    local executable_path = vim.env.PATH
    vim.env.PATH = root .. "/no executables"
    press("<S-Tab>")
    expect(7, "feat/auth")
    wait_for(function()
        local listing = picker().finder._sess_listing
        return listing and listing:find("Cannot run Git", 1, true)
    end, "missing Git was not reported by the Worktrees picker")
    local unavailable = picker():get_selection()
    assert(not unavailable or unavailable.value.provider ~= "wt")
    press("<Tab>")
    expect(1, "feat/auth")
    press("<C-u>")
    press("other")
    expect(1, "other")
    wait_for(function()
        local row = picker():get_selection()
        return row and row.value.id == other_session.id
    end, "Sessions picker did not find the other session while Git was unavailable")
    vim.env.PATH = executable_path

    -- Closing Worktrees cancels discovery callbacks. The failed open must
    -- still leave an explicit resume request that starts a fresh discovery.
    press("<Esc>")
    open("Sess wt: branch=main")
    expect(7, "branch=main")
    status_contains("<CR> Open worktree")
    local open_worktree = worktree.open
    worktree.open = function(directory)
        assert(directory == frontend and vim.fn.bufwinid(prompt) == -1)
        return false, "injected worktree open failure"
    end
    press("<CR>")
    assert(vim.fn.bufwinid(prompt) == -1)
    worktree.open = open_worktree
    vim.cmd.SessPickerResume()
    prompt = vim.api.nvim_get_current_buf()
    expect(7, "branch=main")
    status_contains("<CR> Open worktree")
    press("<Esc>")
    open("Sess other")

    vim.ui.input = function(options, callback)
        assert(options.prompt:find("refs/heads/main", 1, true))
        callback(options.default)
    end
    press("<Tab>") -- keep cycling in the same window and retain the query
    for _ = 3, #labels do
        press("<Tab>")
    end
    expect(7, "other")
    press("<C-u>")
    press("fix=parser")
    wait_for(function()
        local entry = picker():get_selection()
        local row = entry and entry.value.provider == "wt" and entry.value.data.row
        return row and row.kind == "new" and row.branch == "fix=parser"
    end, "an unknown filter field should be treated as part of the branch name")
    press("<C-u>")
    press("branch=nonexistent")
    expect(7, "branch=nonexistent")
    wait_for(function()
        return picker().manager and picker().manager:num_results() == 0
    end, "a supported worktree filter must not offer a creation row")
    status_contains("No worktrees match")
    -- Worktree searches include paths, so a short query can match the random temp directory.
    local new_branch = "feat/novel-worktree-probe"
    press("<C-u>")
    press(new_branch)
    wait_for(function()
        local entry = picker():get_selection()
        local row = entry and entry.value.provider == "wt" and entry.value.data.row
        return row
            and row.kind == "new"
            and row.branch == new_branch
            and picker().manager:num_results() == 1
    end, "a sole creation row must be selected")
    press("<CR>")
    wait_for(function()
        return api.state.current().metadata.cwd == frontend .. ".worktrees/" .. new_branch
    end, "selected creation row did not open its new worktree")
    vim.ui.input = input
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
