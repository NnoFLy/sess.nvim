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
        local created, create_err, record = require("sess.terminal.operations").create(
            "printf 'inventory preview\\n'; exec sleep 60"
        )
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

    local listed, list_err, entries = api.terminal.list()
    assert(listed, list_err)
    fixture.equal(#all, #entries)
    if live then
        local persistent = entries[1]
        assert(persistent.kind == "persistent")
        local sync = assert(api.terminal.preview(persistent))
        assert(vim.list_contains(sync, "inventory preview"))
        local done, output, preview_err
        inventory.preview_async(persistent, function(lines, err)
            done, output, preview_err = true, lines, err
        end)
        assert(not done)
        assert(vim.wait(1000, function()
            return done
        end))
        assert(vim.list_contains(assert(output, preview_err), "inventory preview"))

        local replaced = vim.deepcopy(persistent)
        replaced.terminal.pid = replaced.terminal.pid + 1
        done = false
        inventory.preview_async(replaced, function(lines, err)
            done, output, preview_err = true, lines, err
        end)
        assert(vim.wait(1000, function()
            return done
        end))
        assert(not output and preview_err:find("changed or has completed", 1, true))

        assert(api.terminal.open(persistent))
        fixture.equal("alpha", api.state.current().id)
        assert(require("sess.terminal.views").is_managed(vim.api.nvim_get_current_buf()))
        local operations = require("sess.terminal.operations")
        local removed, remove_err = operations.act("remove", live, function()
            error("legacy standalone Remove must fail before confirmation")
        end)
        fixture.equal(false, removed)
        fixture.equal(persistent.remove_unavailable_reason, remove_err)
        assert(tmux.resolve(live).running)
        assert(operations.act("stop", live, function()
            return true
        end))
        assert(not assert(tmux.resolve(live)).running)
        assert(api.session.load("beta"))
        assert(not api.terminal.available(persistent))
        assert(not api.terminal.open(persistent))
        fixture.equal("beta", api.state.current().id)
    end
    assert(api.terminal.open(inactive))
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
