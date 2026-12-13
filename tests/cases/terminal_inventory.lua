fixture.setup()
local api = require("sess.api")
local inventory = require("sess.terminal.inventory")
local tmux = require("sess.terminal.tmux")
require("sess.ui.command").setup()
local has_tmux = vim.fn.executable("tmux") == 1 and vim.uv.getuid ~= nil

local function terminal(command)
    vim.cmd.tabnew()
    local buf = vim.api.nvim_get_current_buf()
    local job = vim.fn.jobstart({ "/bin/sh", "-c", command }, { term = true })
    assert(job > 0)
    return buf, job
end

local function find(entries, field, value)
    return vim.iter(entries):find(function(item)
        return item[field] == value
    end)
end

local ok, err = xpcall(function()
    assert(api.session.create(fixture.directory("alpha"), { id = "alpha", name = "Project A" }))
    local alpha, alpha_job = terminal("exec sleep 60")
    vim.cmd.tabclose() -- Listed live buffers need not have a window.
    local _, exited_job = terminal("exit 7")
    fixture.equal(7, vim.fn.jobwait({ exited_job }, 1000)[1])
    local live
    if has_tmux then
        local created, create_err, record =
            require("sess.terminal.operations").create("exec sleep 60")
        assert(created, create_err)
        live = record
        local exited = assert(tmux.create("alpha", vim.fn.getcwd(), "/bin/sh", "exit 8"))
        assert(vim.wait(1000, function()
            return not assert(tmux.resolve(exited)).running
        end))
    end

    local local_entries = assert(inventory.list(false))
    fixture.equal(has_tmux and 2 or 1, #local_entries)
    fixture.equal(alpha_job, assert(find(local_entries, "buf", alpha)).job)
    if live then
        fixture.equal("persistent", local_entries[1].kind)
        fixture.equal(live.id, local_entries[1].terminal.id)
    end

    assert(api.session.create(fixture.directory("beta"), { id = "beta", name = "Project B" }))
    local beta = terminal("exec sleep 60")
    local_entries = assert(inventory.list(false))
    fixture.equal(1, #local_entries)
    fixture.equal(beta, local_entries[1].buf)
    local all = assert(inventory.list(true))
    fixture.equal(has_tmux and 3 or 2, #all)
    fixture.equal("beta", assert(find(all, "buf", beta)).session.id)
    local inactive = assert(find(all, "buf", alpha))
    fixture.equal("alpha", inactive.session.id)
    assert(not inventory.open(inactive, false))

    fixture.equal({ "all" }, vim.fn.getcompletion("Sess terms ", "cmdline"))
    local picker, selected, select_action, remove_shortcut, closed
    package.loaded["telescope"] = {}
    package.loaded["telescope.actions"] = {
        select_default = {
            replace = function(_, action)
                select_action = action
            end,
        },
        close = function(prompt)
            fixture.equal(42, prompt)
            closed = true
        end,
    }
    package.loaded["telescope.actions.state"] = {
        get_selected_entry = function()
            return selected
        end,
    }
    package.loaded["telescope.finders"] = {
        new_table = function(finder)
            return finder
        end,
    }
    local telescope_config = {
        generic_sorter = function()
            return {}
        end,
    }
    package.loaded["telescope.config"] = { values = telescope_config }
    package.loaded["telescope.pickers"] = {
        new = function(_, spec)
            return {
                find = function()
                    picker = spec
                    remove_shortcut = nil
                    spec.attach_mappings(42, function(modes, key, action)
                        fixture.equal({ "i", "n" }, modes)
                        fixture.equal("<C-d>", key)
                        assert(not remove_shortcut)
                        remove_shortcut = action
                    end)
                end,
            }
        end,
    }
    local function choose(item)
        selected = picker.finder.entry_maker(item)
        closed = false
        select_action()
        assert(closed)
    end
    vim.cmd("Sess terms")
    fixture.equal("Session terminals", picker.prompt_title)
    local entry = picker.finder.entry_maker(picker.finder.results[1])
    assert(entry.display:find("Built-in", 1, true))
    assert(not entry.display:find("Project B", 1, true))
    selected, closed = entry, false
    remove_shortcut()
    assert(not closed, "the remove shortcut must ignore built-in terminals")
    vim.cmd("Sess terms all")
    fixture.equal("All session terminals", picker.prompt_title)
    assert(not remove_shortcut)
    assert(picker.finder.entry_maker(inactive).ordinal:find("Built-in  Project A", 1, true))

    if live then
        local first = picker.finder.results[1]
        assert(picker.finder.entry_maker(first).display:find("Persistent  Project A", 1, true))
        choose(first)
        fixture.equal("alpha", require("sess.state").get_current_session_id())
        assert(require("sess.terminal.views").is_managed(vim.api.nvim_get_current_buf()))
        local select = vim.ui.select
        vim.ui.select = function()
            error("Telescope must not open a second action menu")
        end
        vim.cmd("Sess terms")
        choose(picker.finder.results[1])
        assert(require("sess.terminal.views").is_managed(vim.api.nvim_get_current_buf()))
        vim.ui.select = select

        local confirm = vim.fn.confirm
        local answer = 2
        vim.fn.confirm = function(message, _, default)
            assert(message:find("retained history", 1, true))
            fixture.equal(2, default)
            return answer
        end
        local function press_remove_on_first_entry()
            vim.cmd("Sess terms")
            selected = picker.finder.entry_maker(picker.finder.results[1])
            closed = false
            remove_shortcut()
        end

        press_remove_on_first_entry()
        assert(closed and assert(tmux.resolve(live)).running)
        answer = 1
        press_remove_on_first_entry()
        vim.fn.confirm = confirm
        assert(not tmux.resolve(live), "the shortcut must remove the stopped pane")

        assert(api.session.load("beta"))
        local opened = inventory.open(all[1], true)
        assert(not opened)
        fixture.equal("beta", require("sess.state").get_current_session_id())
        vim.cmd("Sess terms all")
        fixture.equal(2, #picker.finder.results)
        assert(vim.iter(picker.finder.results):all(function(item)
            return item.kind == "builtin"
        end))
    end

    choose(assert(find(picker.finder.results, "buf", alpha)))
    fixture.equal(alpha, vim.api.nvim_get_current_buf())
    fixture.equal("alpha", require("sess.state").get_current_session_id())
    assert(vim.fn.jobstop(alpha_job) == 1)
    assert(vim.fn.jobwait({ alpha_job }, 1000)[1] ~= -1)
    fixture.equal(0, #assert(inventory.list(false)))
    fixture.equal(1, #assert(inventory.list(true)))
end, debug.traceback)
if has_tmux then
    vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
end
assert(ok, err)
