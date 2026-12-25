if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end

local project = fixture.directory("project")
local directory = fixture.directory("project/reported path")
vim.o.shell = "/bin/sh"
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    auto_save = false,
    integrations = { tmux = { server_name = "reported-directory" } },
    sidebar = { active_expand = "current", width = 120, refresh_interval = 60000 },
}))
assert(not require("sess.api.opts").terminal_follow_cwd_enabled())

local function command(...)
    return vim.system({ "tmux", "-L", "reported-directory", ... }):wait(1500)
end

local ok, failure = xpcall(function()
    local api = require("sess.api")
    local views = require("sess.terminal.views")
    local tmux = require("sess.terminal.tmux")
    local state = require("sess.state")
    local sidebar = require("sess.ui.sidebar")
    local icons = require("sess.ui.icons")
    local display = require("sess.ui.display")
    local path = require("sess.path")
    local detail = "  " .. display.truncate_middle(path.display(directory), 28)
    local tabline = require("sess.ui.tabline")
    local tab_name = require("sess.tab_name")
    require("sess.ui.command").setup()
    assert(api.session.create(project, { id = "owner" }))
    vim.cmd.tcd({ args = { project } })
    local global = vim.fn.getcwd(-1, -1)
    local anchor = state.get_workspace_anchor()
    vim.o.columns = 200
    vim.cmd("Sess term")
    local tab = vim.api.nvim_get_current_tabpage()
    tab_name.set(tab, "Build shell")
    local buf = vim.api.nvim_get_current_buf()
    local win = vim.api.nvim_get_current_win()
    local local_dir, tab_dir = vim.fn.getcwd(), vim.fn.getcwd(-1, 0)
    local record = assert(tmux.discover("owner"))[1]
    local function run_in_shell(text)
        assert(command("send-keys", "-t", record.pane, "-l", text).code == 0)
        assert(command("send-keys", "-t", record.pane, "Enter").code == 0)
    end
    assert(sidebar.open())
    local sidebar_buf = vim.api.nvim_get_current_buf()
    local function sidebar_text()
        return table.concat(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false), "\n")
    end
    local function wait_for(predicate)
        if not vim.wait(4000, predicate) then
            error(vim.inspect({ sidebar = sidebar_text(), tab = tabline.tab_name(tab) }))
        end
    end
    run_in_shell("cd " .. vim.fn.shellescape(directory))
    wait_for(function()
        return sidebar_text():find("Build shell" .. detail, 1, true)
    end)
    fixture.equal(directory, views.tab_directory(buf, "owner"))
    fixture.equal(nil, views.tab_directory(buf, "other"))
    fixture.equal(
        local_dir,
        vim.api.nvim_win_call(win, function()
            return vim.fn.getcwd(0, 0)
        end)
    )
    fixture.equal(tab_dir, vim.fn.getcwd(-1, 0))
    fixture.equal(global, vim.fn.getcwd(-1, -1))
    fixture.equal(project, state.get_current_session().metadata.cwd)
    fixture.equal(anchor, state.get_workspace_anchor())

    tab_name.set(tab, "")
    run_in_shell("sleep 60")
    wait_for(function()
        return sidebar_text():find("sleep" .. detail, 1, true)
    end)
    local kind, label = views.label_parts(buf)
    fixture.equal("live", kind)
    fixture.equal("sleep", label)
    fixture.equal(icons.terminal_label("live", "sleep", true), tabline.tab_name(tab))
    fixture.equal(directory, views.tab_directory(buf, "owner"))

    -- Keep the foreground program and recovery directory unchanged while the
    -- latest observation loses, then rediscovers, its reported directory.
    local check_completion = tmux.check_completion
    tmux.check_completion = function(expected, callback, client_exited)
        check_completion(expected, function(completed, observed, checked)
            if observed then
                observed.cwd = nil
            end
            callback(completed, observed, checked)
        end, client_exited)
    end
    wait_for(function()
        local text = sidebar_text()
        return text:find("sleep", 1, true) and not text:find(detail, 1, true)
    end)
    fixture.equal(nil, views.tab_directory(buf, "owner"))
    tmux.check_completion = check_completion
    wait_for(function()
        return sidebar_text():find("sleep" .. detail, 1, true)
    end)
    tab_name.set(tab, "Build shell")
    fixture.equal("Build shell", tabline.tab_name(tab))
    assert(sidebar.refresh())
    wait_for(function()
        return sidebar_text():find("Build shell" .. detail, 1, true)
    end)
    tab_name.set(tab, "")

    assert(command("send-keys", "-t", record.pane, "C-c").code == 0)
    wait_for(function()
        local text = sidebar_text()
        return text:find("./reported path", 1, true)
            and not text:find("sleep", 1, true)
            and not text:find(detail, 1, true)
    end)
    assert(tabline.tab_name(tab):find("reported path", 1, true))
    fixture.equal(directory, views.tab_directory(buf, "owner"))
end, debug.traceback)

command("kill-server")
assert(ok, failure)
