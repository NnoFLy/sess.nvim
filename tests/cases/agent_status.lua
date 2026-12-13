fixture.setup()

local api = require("sess.api")
local _, _, session = api.session.create(fixture.directory("project"))

vim.o.lines = 80
local terminal = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(0, terminal)
local terminal_win = vim.api.nvim_get_current_win()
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

local model = "\r\n\r\n  GPT-6.2-Sol high · ~/project"
local footer = model .. "\r\n  ⚠ sandbox · no network"
render(
    "› Ask Codex to do anything"
        .. model
        .. "\r\n  ← for agents · ? for shortcuts  ⚠ 1 warning · f2 to view",
    "idle"
)
render("› Ask Codex to do anything" .. model .. "\r\n  ? for shortcuts", "idle")
render("› Explain this code" .. model, "idle")
render("• Working (2s) · esc to interrupt", "working")
local agent_id = "terminal:" .. terminal
assert(api.agent.focus(session.id, agent_id))
assert(next(require("sess.state").get_agents(session.id)) == nil)
-- Approval text without a current prompt marker is historical scrollback,
-- not enough evidence to report blocked.
render("Action Required\r\nAllow command? [y/n]", "unknown")
render("❯ Action Required\r\nAllow command? [y/n]", "blocked")
render("› ", "idle")
render("› Explain this code" .. footer, "idle")
render("› " .. footer, "idle")
render("› \r\n  GPT-6.2-Sol high · ~/project", "idle")
render("› Would you like to explain why it says working..." .. footer, "idle")
render("› Would you like to run an experiment?" .. footer, "idle")
render("• Working (2s) · esc to interrupt\r\n\r\n› Explain this code" .. footer, "working")
render(
    "• Working (2s • esc to interrupt)\r\n\r\n› Explain this code\r\n  ? for shortcuts",
    "working"
)
render("◦ Working (2s • esc to interrupt)\r\n\r\n› Explain this code" .. footer, "working")
local composer = "\r\n\r\n────────────────────────\r\n› Ask Codex to do anything"
    .. "\r\n────────────────────────"
    .. model
    .. "\r\n  ← for agents · ? for shortcuts"
render(
    "• Working (46s • esc to interrupt)\r\n  └ Tip: Use the desktop app."
        .. "\r\n    Second line of the tip.\r\n\r\n⚠ Approaching a usage limit"
        .. composer,
    "working"
)
render("Working (4s) · 1 background terminal running" .. composer, "working")
render(
    "• Working (2s • esc to interrupt)\r\n  └ Earlier detail\r\n• Here is the result"
        .. "\r\n  └ A detail in the response"
        .. composer,
    "unknown"
)
render("  └ A transcript detail\r\n    And another line." .. composer, "unknown")
vim.cmd("new")
local background_win = vim.api.nvim_get_current_win()
render(
    "• Working (2s • esc to interrupt)\r\n\r\n⚠ Approaching a usage limit"
        .. "\r\n\r\n› Explain this code"
        .. model
        .. "\r\n  ← for agents · ? for shortcuts",
    "working"
)
render(
    "• Working (2s)\r\n• Queued follow-up inputs\r\n  a follow-up\r\n› " .. footer,
    "working"
)
render(
    "• Working (2s • esc to interrupt)\r\n• Here is the result\r\n⚠ Approaching a usage limit\r\n› "
        .. footer,
    "unknown"
)
-- Neither the same composer nor draft edits prove the queued work settled.
render("› " .. footer, "unknown")
render("› An unrelated draft change" .. footer, "unknown")
local _, _, quiet = api.agent.explain(session.id, agent_id)
assert(
    vim.tbl_contains(quiet.diagnostics, "screen cannot distinguish a quiet wait from completion")
)
render("› Allow command? [y/n]\r\n• The command finished", "unknown")
render("› Explain how to press esc to cancel", "unknown")
render("Answer these questions\r\n  enter to submit all", "blocked")
render("› Explain how to press esc to cancel", "unknown")
-- The rest of the Codex screen cases start with a fresh terminal job.
vim.b[terminal].terminal_job_id = 100
render("› Explain how to press esc to cancel", "idle")
render(
    "Would you like to grant these permissions?\r\n  Press y to confirm or n to cancel or t to open thread",
    "blocked"
)
render("• Reconnect failed — check the endpoint, then relaunch (2s)", "unknown")
render("Working...", "working")
render(
    "↑/↓ to scroll · pgup/pgdn to page · home/end to jump · q to quit · esc to edit prev",
    "working"
)
render("› " .. footer, "done")
render("Checking files (1m 02s • F12 to interrupt) · 1 background terminal running", "working")
render("› Explain this code" .. footer, "done")
render("› What does Working (2s • esc to interrupt) mean?" .. footer, "done")
local _, _, explanation = api.agent.explain(session.id, agent_id)
fixture.equal("done", explanation.status)
fixture.equal("done", current_status())
-- Layout changes during a session operation do not count as a visit.
local visit_during_transition = require("sess.lifecycle.operation_scope").wrap(function()
    vim.api.nvim_set_current_win(terminal_win)
    vim.api.nvim_set_current_win(background_win)
    return true
end, true)
assert(visit_during_transition())
fixture.equal("done", current_status())
-- A visit acknowledges the completion even if no reader runs while focused.
vim.api.nvim_set_current_win(terminal_win)
vim.api.nvim_set_current_win(background_win)
local _, _, cached_agents = api.agent.snapshot_active(session.id)
fixture.equal("idle", cached_agents[1].status)
render("› Draft after seeing the result" .. footer, "idle")
vim.api.nvim_set_current_win(terminal_win)
render("Working...", "working")
render("› ", "idle")
vim.api.nvim_exec_autocmds("FocusLost", {})
render("Working...", "working")
render("› ", "done")
vim.api.nvim_exec_autocmds("FocusGained", {})
fixture.equal("idle", current_status())
render("Working...", "working")
render("Checking files (1m 02s)\r\nUse esc to interrupt a running task in Codex.", "unknown")
render("• Working (2s • esc to interrupt)\r\n\r\n› Allow command? [y/n]", "blocked")
render("› Would you like to run this command?" .. footer, "blocked")
render("› Explain this code", "idle")
render("› Explain this code\r\n\r\n  ordinary output · details", "unknown")
render("  GPT-6.2-Sol high · ~/project", "unknown")
render("› Earlier prompt" .. footer .. "\r\n› Explain this code\r\nSome output", "unknown")
render("› Earlier prompt" .. footer .. "\r\nSome output", "unknown")
render("Unrecognised screen", "unknown")

-- OSC sequences are consumed by the terminal emulator. They must still
-- invalidate a cached observation when there is no corresponding text redraw.
local function title_status(title, expected)
    vim.api.nvim_chan_send(channel, "\27]2;" .. title .. "\7")
    assert(
        vim.wait(1000, function()
            local _, _, report = api.agent.explain(session.id, agent_id)
            return report and report.status == expected
        end, 10),
        "expected status " .. expected .. " after changing the OSC title"
    )
end
title_status("⠋ project", "working")
render("› A draft\r\n  Plan mode", "idle")
render("an inconclusive screen", "working")
title_status("Action Required", "blocked")
title_status("project", "unknown")

-- Registration and focus must not turn inferred status into an override.
assert(api.agent.register(nil, { id = "registered", name = name, bufnr = terminal }))
vim.api.nvim_set_current_win(background_win)
render("Working...", "working")
render("› ", "done")
local focused, focus_err, focused_agent = api.agent.focus(nil, "registered")
assert(focused, focus_err)
fixture.equal("idle", focused_agent.status)
fixture.equal("idle", current_status())
vim.b[terminal].terminal_job_id = 100
render("› Explain this code" .. model, "idle")
assert(api.agent.update(nil, "registered", { status = "done" }))
render("Working...", "done")
local dismissed, dismiss_err, changed = api.agent.acknowledge(nil, "registered")
assert(dismissed, dismiss_err)
fixture.equal(false, changed)
assert(api.agent.unregister(nil, "registered"))
vim.api.nvim_set_current_win(background_win)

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
local pi_editor =
    "\r\n────────────────────────\r\n\r\n────────────────────────\r\n  model"
render("── ⠋ Working ─────────────" .. pi_editor, "working")
render(pi_editor, "idle")
render(pi_editor:gsub("model", "different model"), "idle")
render("── ⠙ Working ─────────────" .. pi_editor, "working")
render("❯ Allow command? [y/n]", "blocked")
render("❯ Explain working...", "idle")

-- Pi 1.10 embeds the working indicator in the top border; there is only
-- one uninterrupted border. Neither approval nor a quiet redraw settles Pi.
vim.b[terminal].terminal_job_id = 101
local embedded_work =
    "── ⠋ Working ───────────\r\n\r\n────────────────────────\r\n  model"
local draft = "❯ An unrelated draft"
render(pi_editor, "idle")
render(embedded_work, "working")
render(draft, "idle") -- Next poll skipped all intermediate frames.
render(embedded_work, "working")
render(pi_editor, "idle") -- Quiet wait or a gap before a queued continuation.
render(embedded_work, "working")
render("❯ Allow command? [y/n]", "blocked")
render(
    "───⠙────────────────────\r\n\r\n────────────────────────\r\n  model",
    "idle"
)
render(draft, "idle")
local _, _, pi_quiet = api.agent.explain(session.id, agent_id)
fixture.equal("screen", pi_quiet.source)
assert(
    vim.tbl_contains(pi_quiet.diagnostics, "screen cannot distinguish a quiet wait from completion")
)
for _ = 1, 2 do
    local _, _, agents = api.agent.snapshot_active(session.id)
    fixture.equal("idle", agents[1].status)
end

-- A new job must not inherit the previous Pi editor or work evidence.
vim.b[terminal].terminal_job_id = 102
render(draft, "idle")
render("Working...", "working")
render("❯ A genuinely new composer", "done")
vim.fn.job_info = original_job_info
