vim.cmd.runtime("plugin/sess.lua")
fixture.setup()

local api = require("sess.api.agent")
local attention = require("sess.ui.attention")
local log = require("sess.log")
local errors, warnings = {}, {}
log.error = function(message)
    errors[#errors + 1] = message
end
vim.notify = function(message, level)
    if level == vim.log.levels.WARN then
        table.insert(warnings, message)
    end
end

local function entry(owner, id, buf, status, since, key, seen)
    return {
        session = { id = owner },
        identity = { bufnr = buf },
        agent = {
            id = id,
            status = status,
            seen = seen,
            state_since = since,
            attention_key = key or id,
            attention_token = 1,
        },
    }
end

local base_buf = vim.api.nvim_get_current_buf()
local function terminal()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_open_term(buf, {})
    return buf
end
local first_buf, second_buf, done_buf = terminal(), terminal(), terminal()
local first = entry("b", "first", first_buf, "blocked", 10, "shared")
local alias = entry("z", "alias", second_buf, "blocked", 10, "shared")
local second = entry("a", "second", done_buf, "blocked", 90)
local unknown_age = entry("a", "unknown-age", 151, "blocked")
local tied_b = entry("b", "tied-b", 152, "blocked", 90)
local tied_a = entry("b", "tied-a", 153, "blocked", 90)
local done = entry("b", "done", done_buf, "done", 1, nil, false)
local seen = entry("b", "seen", done_buf, "done", 1, nil, true)
local stale_buf = terminal()
local stale = entry("a", "stale", stale_buf, "done", 1, nil, false)
stale.agent.stale = true
local unverified = entry("a", "unverified", 155, "blocked", 1)
unverified.agent.verified = false
local no_token = entry("a", "no-token", 156, "blocked", 1)
no_token.agent.attention_token = nil
local entries =
    { seen, second, alias, stale, tied_b, done, unverified, unknown_age, no_token, tied_a, first }
fixture.equal({ first, second, tied_a, tied_b, unknown_age, done }, attention.query(entries))
fixture.equal({ done }, attention.query(entries, "done"))
fixture.equal({ first, second, tied_a, tied_b, unknown_age }, attention.query(entries, "blocked"))
assert(entries[1] == seen and entries[#entries] == first, "query mutated the input")
assert(attention.query(entries)[1] == first, "query copied the selected entry")
assert(not attention.eligible(stale) and not attention.eligible(seen))
local actions = attention.actions(stale)
fixture.equal({ "Inspect", "Focus", "Acknowledge" }, {
    actions[1].label,
    actions[2].label,
    actions[3].label,
})
assert(actions[1] == actions.inspect and actions.inspect.available and actions.focus.available)
assert(not actions.acknowledge.available and actions.acknowledge.reason:find("stale"))
assert(attention.actions(seen).acknowledge.available)
assert(not attention.actions(first).acknowledge.available)
assert(not attention.actions(unverified).focus.available)

local live, focus_calls, ack_calls = {}, {}, {}
local focus_err, ack_err
api.list_live = function()
    return true, nil, live, { "list diagnostic" }
end
api.focused = function()
    error("attention commands must not use remembered focus")
end
api.focus_live = function(selected)
    focus_calls[#focus_calls + 1] = selected
    return not focus_err, focus_err, selected.agent, { "focus diagnostic" }
end
api.acknowledge_live = function(selected)
    ack_calls[#ack_calls + 1] = selected
    return not ack_err, ack_err, not ack_err, { "ack diagnostic" }
end

fixture.equal({ "attention" }, vim.fn.getcompletion("Sess attention", "cmdline"))
fixture.equal({ "next", "next-blocked", "next-done" }, vim.fn.getcompletion("Sess next", "cmdline"))
fixture.equal({ "acknowledge" }, vim.fn.getcompletion("Sess ack", "cmdline"))
assert(not package.loaded["sess.ui.commands.attention"])
vim.cmd("Sess acknowledge extra")
assert(errors[#errors]:find("Too many arguments for acknowledge", 1, true))

-- A second view of the current run is not a second stop. Outside the list,
-- start at the first; otherwise advance from the actual current buffer.
live = { second, alias, first }
vim.cmd("Sess next-blocked")
assert(focus_calls[#focus_calls].agent == first.agent)
assert(focus_calls[#focus_calls].expected_attention == true and first.expected_attention == nil)
vim.api.nvim_set_current_buf(second_buf)
vim.cmd("Sess next-blocked")
assert(focus_calls[#focus_calls].agent == second.agent)
vim.api.nvim_set_current_buf(done_buf)
vim.cmd("Sess next-blocked")
assert(focus_calls[#focus_calls].agent == first.agent)
for _, message in ipairs({ "switch cancelled", "transition changed" }) do
    focus_err = message
    local before = #focus_calls
    vim.cmd("Sess next-blocked")
    assert(#focus_calls == before + 1 and errors[#errors] == message)
    assert(warnings[#warnings] == "[sess.nvim] focus diagnostic")
end
focus_err = nil

live = { done, stale }
vim.api.nvim_set_current_buf(base_buf)
vim.cmd("Sess next-done")
assert(focus_calls[#focus_calls].agent == done.agent)
live = { seen, stale }
local before = #focus_calls
vim.cmd("Sess next-done")
assert(#focus_calls == before and errors[#errors] == "No unseen agent completions")

vim.cmd("Sess acknowledge")
assert(#ack_calls == 0 and errors[#errors]:find("not a verified live agent terminal", 1, true))
vim.api.nvim_set_current_buf(stale_buf)
vim.cmd("Sess acknowledge")
assert(#ack_calls == 0 and errors[#errors]:find("stale", 1, true))
vim.api.nvim_set_current_buf(done_buf)
vim.cmd("Sess acknowledge")
assert(ack_calls[1] == seen)
assert(warnings[#warnings] == "[sess.nvim] ack diagnostic")
ack_err = "selected completion changed"
vim.cmd("Sess acknowledge")
assert(#ack_calls == 2 and errors[#errors] == ack_err)
local focus_ok = attention.focus(done)
assert(focus_ok and focus_calls[#focus_calls].expected_attention == false)

assert(not package.loaded["sess.ui.telescope"], "direct attention commands loaded Telescope")
package.loaded.telescope = {}
local opts
package.loaded["telescope._extensions.sess.pickers"] = {
    sess = function(options)
        opts = options
    end,
}
vim.cmd("Sess attention")
fixture.equal({ attention = true, default_text = "agent:" }, opts)
vim.cmd("Sess agent: status=done")
fixture.equal({ default_text = "agent: status=done" }, opts)
