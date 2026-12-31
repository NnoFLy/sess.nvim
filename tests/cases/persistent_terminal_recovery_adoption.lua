if vim.uv.os_uname().sysname ~= "Linux" or not vim.uv.fs_access("/etc/machine-id", "r") then
    return
end

local storage = require("sess.storage")
local recovery = require("sess.terminal.agent_resume")
local tmux = require("sess.terminal.tmux")
assert(require("sess").setup({
    store_path = fixture.root .. "/store",
    auto_resume = false,
    integrations = { tmux = { server_name = "adopt", restore_on_reboot = true } },
}))
assert(require("sess.api").session.create(fixture.directory("project"), { id = "agents" }))

local identity = assert(storage.session_identity("agents"))
local host = assert(recovery.host())
local socket = assert(tmux.server_socket())
local id = ("a"):rep(32)
local data = { version = 1, entries = {} }
local entry = {
    owner = "agents",
    physical = id,
    identity = { dev = identity.dev + 1, ino = identity.ino },
    host = vim.tbl_extend("force", host, { boot = "00000000-0000-0000-0000-000000000000" }),
    socket = socket,
    state = "starting",
    terminal = "open",
    program = "opencode",
    cwd = fixture.root,
}
data.entries[id] = entry
local function add_ineligible(char, fields)
    local other = char:rep(32)
    data.entries[other] = vim.tbl_extend("force", vim.deepcopy(entry), fields, { physical = other })
end
add_ineligible("b", { host = host })
add_ineligible("c", { missing_at_exit = true })
add_ineligible("d", { socket = fixture.root .. "/other-socket" })
add_ineligible("e", { identity = { dev = identity.dev + 1, ino = identity.ino + 1 } })
local function save(ledger)
    assert(storage.with_create_lock(function()
        return recovery.write(ledger)
    end))
end
save(data)

local result, err = recovery.identity(entry)
assert(result == nil and err == "the Sess session device changed")
local function check_list(list)
    fixture.equal({ { id = id, program = entry.program, cwd = entry.cwd } }, list)
end
local ok, _, count = recovery.adopt("agents", function(list)
    check_list(list)
    return false
end)
assert(ok and count == 0)
fixture.equal(data, assert(recovery.read()))
assert(storage.session_recovery_token("agents") == nil)

local changed = vim.deepcopy(data)
changed.entries[id].program = "gemini"
ok, err = recovery.adopt("agents", function(list)
    check_list(list)
    save(changed)
    return true
end)
assert(not ok and err:find("records changed", 1, true))
fixture.equal(changed, assert(recovery.read()))
assert(storage.session_recovery_token("agents") == nil)

save(data)
ok, err, count = recovery.adopt("agents", function(list)
    check_list(list)
    return true
end)
assert(ok and count == 1, err)
local upgraded = vim.deepcopy(data)
upgraded.entries[id].session_token = assert(storage.session_recovery_token("agents"))
fixture.equal(upgraded, assert(recovery.read()))
assert(recovery.identity(upgraded.entries[id]))
assert(not recovery.identity(vim.tbl_extend("force", upgraded.entries[id], {
    session_token = ("0"):rep(32),
})))
ok, err, count = recovery.adopt("agents", function()
    error("already adopted records must not prompt again")
end)
assert(ok and count == 0, err)
