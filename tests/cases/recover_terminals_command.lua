vim.cmd.runtime("plugin/sess.lua")
local api = require("sess.api")
local initialized, setup_err = api.terminal.recover()
assert(not initialized and setup_err:find("call setup() first", 1, true))
fixture.setup()

local log = require("sess.log")
local errors, messages, warnings = {}, {}, {}
log.error = function(message)
    errors[#errors + 1] = message
end
log.info = function(message)
    messages[#messages + 1] = message
end
log.diagnostics = function(diagnostics)
    vim.list_extend(warnings, diagnostics or {})
end

fixture.equal({ "recover-terminals" }, vim.fn.getcompletion("Sess recover-t", "cmdline"))
fixture.equal({}, vim.fn.getcompletion("Sess recover-terminals ", "cmdline"))
assert(not package.loaded["sess.ui.commands.recover_terminals"])
vim.cmd("Sess recover-terminals unexpected")
assert(not package.loaded["sess.ui.commands.recover_terminals"])
vim.cmd("Sess recover-terminals")
fixture.equal({
    "Too many arguments for recover-terminals: expected at most 0 arguments",
    "persistent terminals require a current Sess session",
}, errors)

local ok, err, session = api.session.create(fixture.directory("project"))
assert(ok, err)
assert(api.session.load(session.id))
local recovery = require("sess.terminal.agent_resume")
local views = require("sess.terminal.views")
local scope = require("sess.lifecycle.operation_scope")
local state = require("sess.state")
local calls = {}
local candidates = {
    { id = "legacy-1", program = "Claude", cwd = "/project/app" },
    { id = "legacy-2", cwd = "/project/docs" },
}
recovery.adopt = function(owner, confirm)
    assert(owner == session.id and scope.is_busy())
    calls[#calls + 1] = "adopt"
    if #candidates == 0 or confirm(candidates) ~= true then
        return true, nil, 0
    end
    return true, nil, #candidates, { "adoption diagnostic" }
end
recovery.resume_after_reboot = function(owner)
    assert(owner == session.id and scope.is_busy())
    calls[#calls + 1] = "restore"
    error("restore diagnostic")
end
views.reconcile = function(owner, diagnostics)
    assert(owner == session.id and scope.is_busy())
    calls[#calls + 1] = "reconcile"
    diagnostics[#diagnostics + 1] = "reconcile diagnostic"
end

local choice = 2
vim.fn.confirm = function(message, buttons, default)
    calls[#calls + 1] = "confirm"
    assert(message:find("Terminal recovery records: 2", 1, true))
    assert(message:find("Claude (legacy-1) — /project/app", 1, true))
    assert(message:find("Terminal (legacy-2) — /project/docs", 1, true))
    fixture.equal("&Recover\n&Cancel", buttons)
    assert(default == 2)
    local nested_ok, nested_err = api.terminal.recover()
    assert(not nested_ok and nested_err == "session transition already in progress")
    return choice
end
vim.cmd("Sess recover-terminals")
fixture.equal({ "adopt", "confirm" }, calls)
fixture.equal({}, messages)
fixture.equal({}, warnings)

calls, choice = {}, 1
vim.cmd("Sess recover-terminals")
fixture.equal({ "adopt", "confirm", "restore", "reconcile" }, calls)
fixture.equal({ "Adopted 2 terminal recovery record(s)" }, messages)
assert(#warnings == 3 and warnings[2]:find("agent recovery: ", 1, true))
assert(warnings[1] == "adoption diagnostic" and warnings[3] == "reconcile diagnostic")
assert(#errors == 2)

calls = {}
local changed, changed_err = api.terminal.recover(function()
    state.set_current_session(nil)
    return true
end)
assert(not changed and changed_err == "persistent terminals require a current Sess session")
fixture.equal({ "adopt" }, calls)
state.set_current_session(session)

calls, candidates = {}, {}
local empty, empty_err, count = api.terminal.recover(function()
    error("no candidates should not prompt")
end)
assert(empty and not empty_err and count == 0)
fixture.equal({ "adopt" }, calls)
assert(not package.loaded["sess.ui.telescope"])
