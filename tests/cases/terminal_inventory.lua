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

    fixture.equal({ "all", "recover" }, vim.fn.getcompletion("Sess terms ", "cmdline"))
    local picker, selected, select_action, closed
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
                    spec.attach_mappings(42)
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
    vim.cmd("Sess terms all")
    fixture.equal("All session terminals", picker.prompt_title)
    assert(picker.finder.entry_maker(inactive).ordinal:find("Built-in  Project A", 1, true))

    if live then
        local first = picker.finder.results[1]
        assert(picker.finder.entry_maker(first).display:find("Persistent  Project A", 1, true))
        choose(first)
        fixture.equal("alpha", require("sess.state").get_current_session_id())
        assert(require("sess.terminal.views").is_managed(vim.api.nvim_get_current_buf()))
        assert(api.session.load("beta"))
        local killed = vim.system({ "tmux", "-L", "default", "kill-pane", "-t", live.pane }):wait()
        assert(killed.code == 0, killed.stderr)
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
