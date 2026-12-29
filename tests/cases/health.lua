local messages = {}

for _, level in ipairs({ "start", "ok", "warn", "error", "info" }) do
    vim.health[level] = function(message)
        table.insert(messages, level .. ": " .. message)
    end
end

require("sess.health").check()
assert(table.concat(messages, "\n"):match("not initialized"))
fixture.setup()

local api = require("sess.api")
local storage = require("sess.storage")

local _, _, item = api.session.create(fixture.directory("healthy"))
local path = assert(storage.get_session_path(item.id))
local healthy_bytes = vim.fn.readfile(path, "b")
assert(storage.create("broken"))
messages = {}
require("sess.health").check()
local output = table.concat(messages, "\n")
assert(output:match("broken"))
assert(not output:match("Snapshot .* for healthy:"), output)
fixture.equal(healthy_bytes, vim.fn.readfile(path, "b"))

local invalid = { "let g:health_sourced_snapshot = 1" }
assert(vim.fn.writefile(invalid, path) == 0)
messages = {}
require("sess.health").check()
output = table.concat(messages, "\n")
assert(
    output:find("error: Snapshot invalid for healthy: invalid session snapshot", 1, true),
    output
)
fixture.equal(nil, vim.g.health_sourced_snapshot)
fixture.equal(invalid, vim.fn.readfile(path))

assert(vim.uv.fs_unlink(path))
messages = {}
require("sess.health").check()
output = table.concat(messages, "\n")
assert(
    output:find("error: Snapshot unavailable for healthy: missing session snapshot", 1, true),
    output
)
assert(not vim.uv.fs_lstat(path))
assert(storage.exists("broken"))
