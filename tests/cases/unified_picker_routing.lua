fixture.setup()
require("sess.ui.command").setup()
local query = require("sess.ui.picker_query")
local search = require("sess.ui.search")

local expected = { "ss:", "term:", "ws:", "trash:", "agent:", "mark:", "wt:" }
fixture.equal(expected, query.prefixes())
for index, prefix in ipairs(expected) do
    for _, text in ipairs({ prefix .. "frontend", prefix .. " frontend" }) do
        fixture.equal({ index, "frontend" }, { query.split(text) })
    end
    fixture.equal({ index, "" }, { query.split(prefix) })
end
for _, text in ipairs({ "wat: foo", "term", "./term:files", "frontend", "foo term:bar" }) do
    local context, prompt = query.split(text)
    assert(context == nil and prompt == text)
end
local index = 1
for _ = 1, #expected do
    index = query.cycle(index, 1)
end
assert(index == 1 and query.cycle(1, -1) == #expected and query.cycle(#expected, 1) == 1)
local filters, text = search.parse("front agent=pi status=working path=personal @a x=y")
assert(#filters == 4 and filters[3].field == "cwd" and filters[4].field == "mark")
assert(text == "front x=y")
filters, text = search.parse("./foo/ agent=pi")
assert(#filters == 0 and text == "./foo/ agent=pi")
filters, text = search.parse("npm session=frontend agent=pi", nil, { session = true })
assert(#filters == 1 and filters[1].query == "frontend" and text == "npm agent=pi")

local log = require("sess.log")
local errors = {}
log.error = function(message)
    errors[#errors + 1] = message
end
local api = require("sess.api")
assert(api.session.create(fixture.directory("one")))
local requests = {}
package.loaded["telescope"] = nil
package.preload["telescope"] = function()
    error("Telescope unavailable")
end
assert(
    require("sess.ui.command").execute({ fargs = { "save" }, args = "save", line1 = 1, line2 = 1 })
)
vim.cmd("Sess sidebar")
assert(#errors == 0)
for _, command in ipairs({ "Sess", "Sess workspace", "Sess worktree" }) do
    local before = #errors
    vim.cmd(command)
    assert(#errors == before + 1 and errors[#errors]:find("requires telescope.nvim"))
end
vim.cmd("Sess restore")
assert(errors[#errors]:find(":Sess restore {target}", 1, true))
assert(not errors[#errors]:find(":Sess trash:", 1, true))

package.loaded["telescope"] = nil
package.preload["telescope"] = function()
    return {}
end
package.loaded["telescope._extensions.sess.pickers"] = {
    sess = function(options)
        requests[#requests + 1] = options.default_text
    end,
}
vim.cmd("Sess restore")
assert(errors[#errors]:find(":Sess trash:", 1, true))

fixture.directory("unmatched-directory")
for _, text in ipairs({
    "",
    "ss: save",
    "ss: status",
    "ss: agent:pi",
    "term:npm",
    "agent: pi",
    "list",
    "terms all",
    "ordinary text",
    "unmatched-directory",
}) do
    vim.cmd("Sess" .. (text == "" and "" or (" " .. text)))
    fixture.equal(text, requests[#requests])
end

for _, route in ipairs({ { "workspace", "ws:" }, { "worktree", "wt:" } }) do
    local subcommand, prefix = route[1], route[2]
    local first_request = #requests + 1
    vim.cmd("Sess " .. subcommand)
    vim.cmd("Sess " .. prefix)
    fixture.equal({ prefix, prefix }, vim.list_slice(requests, first_request))
end

local completions = vim.fn.getcompletion("Sess ", "cmdline")
for _, prefix in ipairs(expected) do
    assert(vim.list_contains(completions, prefix))
end
assert(vim.list_contains(completions, "workspace"))
assert(vim.list_contains(completions, "worktree"))
assert(not vim.list_contains(completions, "list") and not vim.list_contains(completions, "terms"))
