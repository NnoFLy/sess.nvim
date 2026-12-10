fixture.setup()

local api = require("sess.api")
local _, _, session = api.session.create(fixture.directory("project"))

vim.o.lines = 80
local terminal = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(0, terminal)
local channel = vim.api.nvim_open_term(terminal, {})
vim.b[terminal].terminal_job_id = 99

local original_job_info = vim.fn.job_info
local name = "codex"
vim.fn.job_info = function()
    return { status = "run", cmd = { name } }
end

local function current_status()
    local ok, err, agents = api.agent.list(session.id)
    assert(ok, err)
    assert(#agents == 1, vim.inspect(agents))
    assert(agents[1].name == name, vim.inspect(agents))
    return agents[1].status
end

local function render(text, expected)
    -- Exercise the terminal emulator, including ANSI clears and blank screen
    -- padding, rather than replacing buffer text by hand.
    local tick = vim.api.nvim_buf_get_changedtick(terminal)
    vim.api.nvim_chan_send(channel, "\27[2J\27[H" .. text)
    assert(
        vim.wait(1000, function()
            return vim.api.nvim_buf_get_changedtick(terminal) ~= tick
                and current_status() == expected
        end, 10),
        "expected " .. expected .. ", got " .. tostring(current_status())
    )
end

render("• Working (2s) · esc to interrupt", "working")
local agent_id = "terminal:" .. terminal
assert(api.agent.focus(session.id, agent_id))
assert(next(require("sess.state").get_agents(session.id)) == nil)
-- Approval text without a current prompt marker is historical scrollback,
-- not enough evidence to report blocked.
render("Action Required\r\nAllow command? [y/n]", "unknown")
render("❯ Action Required\r\nAllow command? [y/n]", "blocked")
render("› ", "idle")
local footer = "\r\n\r\n  GPT-6.2-Sol high · ~/project\r\n  ⚠ sandbox · no network"
render("› Explain this code" .. footer, "idle")
render("› " .. footer, "idle")
render("› \r\n  GPT-6.2-Sol high · ~/project", "idle")
render("› Would you like to explain why it says working..." .. footer, "idle")
render("› Would you like to run an experiment?" .. footer, "idle")
render("• Working (2s) · esc to interrupt\r\n\r\n› Explain this code" .. footer, "working")
render("› Would you like to run this command?" .. footer, "blocked")
render("› Explain this code", "idle")
render("› Explain this code\r\n\r\n  ordinary output · details", "unknown")
render("  GPT-6.2-Sol high · ~/project", "unknown")
render("› Earlier prompt" .. footer .. "\r\n› Explain this code\r\nSome output", "unknown")
render("› Earlier prompt" .. footer .. "\r\nSome output", "unknown")
render("Unrecognised screen", "unknown")

-- Registration and focus must not turn inferred status into an override.
assert(api.agent.register(nil, { id = "registered", name = name, bufnr = terminal }))
render("Working...", "working")
assert(api.agent.focus(nil, "registered"))
render("› ", "idle")
assert(api.agent.update(nil, "registered", { status = "done" }))
render("Working...", "done")
assert(api.agent.unregister(nil, "registered"))

name = "claude"
render("❯ Explain this code", "idle")
render("❯ Explain working...", "idle")
local claude_prompt =
    "──────\r\n❯ Explain this code\r\n──────\r\n  ? for shortcuts"
render(claude_prompt, "idle")
render(claude_prompt:gsub("Explain this code", "Would you like to explain this code?"), "idle")
render(claude_prompt .. "\r\nSome output", "unknown")
render("✳ Thinking...\r\n" .. claude_prompt, "working")
render("❯ Earlier prompt\r\nSome output", "unknown")

name = "opencode"
local opencode_prompt =
    "  ┃  Explain how esc interrupt works\r\n  ┃  Build · Example model\r\n  ╹▀▀▀▀▀▀"
render(opencode_prompt .. "\r\n  ctrl+p commands", "idle")
render(
    opencode_prompt:gsub("Explain how esc interrupt works", "Explain working...")
        .. "\r\n  ctrl+p commands",
    "idle"
)
render(opencode_prompt .. "\r\nSome output", "unknown")
render(opencode_prompt .. "\r\n  [⋯] esc interrupt  ctrl+p commands", "working")
render("  ┃  Build · Example model\r\n  ctrl+p commands", "unknown")

name = "gemini"
render(
    "▄▄▄▄▄▄\r\n > Explain this code\r\n▀▀▀▀▀▀\r\n  Auto (Gemini)",
    "idle"
)
render("│ > Explain this code │\r\n  Auto (Gemini)", "idle")
render("│ > Earlier prompt │\r\n  Auto (Gemini)\r\nSome output", "unknown")
render("──────\r\n > Explain this code\r\n  Auto (Gemini)", "idle")
render("> Type your message or @path/to/file", "idle")
render("> A quoted line from output", "unknown")

name = "copilot"
render("❯ Explain this code", "idle")
render("❯ Explain working...", "idle")
render("❯ Do you want to proceed? [y/n]", "blocked")
render("❯ Earlier prompt\r\nSome output", "unknown")

name = "pi"
render("── ⠋ Working ─────────────", "working")
render("Ready for your next prompt", "idle")
render("❯ Explain working...", "idle")
vim.fn.job_info = original_job_info
