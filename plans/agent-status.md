# Track agent activity without changing how agents run

## Goal

Show the best available status for Pi, Codex, and Claude Code, including in hidden Sess panes on stock tmux 3.8. Prefer a current agent report; fall back to screen detection when no report reaches Sess. A quiet turn, a visible composer, or a parent waiting for a subagent does not prove completion.

`:Sess term pi update --help` must behave like the same command in `:term`. Never wrap executables, reorder `PATH`, add arguments, set provider flags, rewrite settings, or send keystrokes to obtain status. [Conversation recovery](agent-recovery.md) is a separate decision. A status is not a conversation identifier.

## What the terminal can tell us

- **Pi 1.10.0.** Its [status reporter](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/modes/interactive/program-status-reporter.ts) waits for `agent_settled`, not `agent_end`. A local reporter probe stayed `working` through `agent_end`, returned `idle` on abort, and emitted `done` after manual compaction. Treat these as program states, not a complete record of turns. Pi's [terminal code](https://github.com/earendil-works/pi/blob/v1.10.0/packages/tui/src/terminal.ts) normally waits for an OSC 7501 capability reply before sending status.
- **Codex 0.177.4.** The [TUI](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/tui/src/terminal_program_status.rs) can emit OSC 7501 root and dialog records. A dialog clearing does not end the parent turn. A [loaded thread](https://developers.openai.com/codex/app-server/) is not proof that a particular pane is displaying it.
- **Claude Code.** [The CLI documents](https://code.claude.com/docs/en/agent-view#list-sessions-as-json) `claude agents --json` for live interactive sessions. Match `kind`, PID, start time, and working directory. `busy`, `waiting`, and `idle` describe activity. The richer `state` field is for background sessions. Claude was unavailable locally; check real output before enabling this source.
- **tmux 3.8a.** In an isolated pane, a synthetic OSC 7501 query received no acknowledgement. A subsequent `working` report appeared in control-mode `%output`, but not in `capture-pane -e` or `pane_program_state` / `pane_program_name`. Even a read-only, ignore-size control client counted as attached. Do not silently attach a client, take over `pipe-pane`, or assume a hidden pane has a native feed. Probe capabilities, not the version string.

## Status contract

Keep activity separate from the last result. Report a final turn outcome only if the source distinguishes it. Keep the existing public status vocabulary for the first release.

| Evidence for the verified run | What Sess shows |
| --- | --- |
| A source reports work, even during a quiet wait | `working` until a new observation supersedes it or the source becomes invalid |
| A decision is pending | `blocked`; clearing a dialog reveals the current parent state |
| A source reports idle without an outcome | `idle`, never inferred success or cancellation |
| A source reports program completion | `done`, including in the foreground; explain which source reported it |
| A source reports an error | `unknown` with a diagnostic, never `done` |
| No usable report | Existing screen detection and focus behavior, identified as an estimate |

A successful tool, retry, child exit, composer redraw, or elapsed timeout cannot settle the parent. An independently running child cannot keep a settled parent busy. Do not promise `cancelled` or `failed` until a source distinguishes them and the public interface, UI, and tests agree. A program-level `done` is not proof that a particular user turn succeeded.

## Implementation order

1. **Keep one decision point.** Use `agent/discovery.lua` for precedence and run-scoped transitions. Keep `agent/program_status.lua` responsible for parsing and `agent/terminal_probe.lua` for sampling. Preserve explicit registrations, `api.agent.report()` / `release()`, and the documented high-confidence blocker override. Sidebar, tabline, pickers, notifications, and `api.agent.explain()` must read the same decision. Explain rejected, missing, and superseded evidence without exposing messages or raw terminal data.
2. **Harden the default path first.** On stock tmux, sample the verified live pane, not a stale Neovim buffer. Test Pi and Codex quiet waits against captured screens. Track whether the same composer was already visible while the agent was working. Its continued presence, an unrelated redraw, or the disappearance of a spinner alone must not trigger a completion notice. Compare prompt and work markers within one run; if the samples are indistinguishable, keep the result uncertain rather than invent a timeout. Do not weaken existing approval rules or change screen-derived focus dismissal.
3. **Use native state where it reaches Sess.** Keep direct `TermRequest` handling and the existing tmux fields on capable servers. Bind evidence to the pane or PTY, server generation, and foreground PID plus process start. Discard old state on replacement, clear, or exit. Require a fresh change before trusting an inherited pane value. Choose one source for a transition; do not combine a native start with a screen-derived finish. Losing a source resets the completion baseline. Silence alone is not source loss.
4. **Prototype Claude's live listing separately.** Only for an already verified local Claude run, with a trusted executable and matching profile. Share one bounded asynchronous query across panes per refresh window. Never launch a CLI from a UI render or a project-controlled path. Reject stale, ambiguous, malformed, or oversized results; back off on failure. Recheck the process generation after the query. Verify cost and side effects before enabling polling. Share the observation, not the status decision, with recovery.
5. **Keep reported completion distinct from focus.** For authoritative completion, retain `done` until the next activity, explicit dismissal, source reset, or run exit. Review `discovery.acknowledge()` and `api.agent.focus()` together. Deduplicate notices by run and observed completion revision. Never notify on initial attachment, a repeated snapshot, or fallback after losing a signal. Do not synthesize missed turns while Neovim was closed. Preserve the existing screen-only focus rules.

## Other agents

Keep executable recognition separate from status parsing. Once two providers exercise the same path, allow a declarative mapping from a local executable name to its native OSC application name. A mapping does not prove process identity. Require a matching foreground run and keep the existing Hermes and AGY detection rules when no mapping is configured. Test a new mapping without changing Sess source.

## Acceptance checks

- Compare visible and hidden panes, direct `:term`, detach/reattach, and a new Neovim process. Exercise quiet subagent waits, queued continuations, retries, compaction, approvals, cancellation, failure, and success. Record what each source actually distinguishes.
- Cover delayed and duplicate observations, two agents in one directory, PID reuse, pane replacement, stale tmux fields, an interrupted query, and a missing provider. Verify that a completion never carries over to a new run.
- Check that the CLI receives exactly the user's arguments in both typed and direct commands. Keep the existing launch-transparency regression. No new tmux clients, altered pane size, or occupied pipe after observation.
- Use fixtures for state transitions and real provider runs for compatibility claims. Keep unavailable checks open. Update README, Neovim help, and architecture docs; run the full suite and StyLua checks on changed Lua files.

### Remaining provider validation

- Claude Code was unavailable. No live-list query ships with this change. Before enabling one, capture real interactive JSON, verify what its PID, start time, CWD and profile identify, and measure cost and side effects under a trusted installation.
- State-transition fixtures cover quiet editors, reports and dialog clears, stale fields, and source loss. They do not establish end-to-end Pi/Codex turn semantics. Keep live queued, retry, compaction, cancellation, failure, and success runs open. On stock tmux, native fields are simulated at the capture boundary for tests, not treated as a supported feed.
