# Track agent turns instead of guessing from terminal output

## Goal

Make status reliable for Pi, Codex, and Claude Code, including in hidden Sess-managed panes on stock tmux 3.8. A quiet turn, a visible composer, and an agent waiting for a subagent are not signs of completion. Keep the existing detector for runs without usable lifecycle reporting. Make reporting extensible so another agent can integrate without a change to Sess source.

## Status contract

| Evidence for the current agent run | What Sess shows |
| --- | --- |
| The reporter confirms it is ready, with no pending result | `idle` |
| A turn starts and has not settled | `working`, even if nothing is drawn |
| The turn asks for a user decision | `blocked`; return to `working` when the decision is resolved |
| The turn settles successfully | `done`, including when the terminal is focused |
| The turn is cancelled or fails | `cancelled` or `failed`, never `done` |
| There is no usable report for the run | Existing native/screen detection, with its current behavior |

A parent that is awaiting a subagent is still working. A parent that has settled does not stay working just because a detached task is alive. Compaction, retries, tool completion, and subagent completion are not turn completion.

Keep activity separate from the most recent result. A reported `done` remains visible until another turn starts, the user explicitly dismisses it, or the run ends; looking at the terminal does not dismiss it. Notify at most once per observed background completion, without replaying the initial snapshot on editor startup. This is live status, not a durable history or a guarantee of notifications for turns completed between polls. The existing screen-derived completion and focus behavior stay unchanged on the fallback path.

## Design

- **One status module owns the transitions.** Its input is a verified run identity and normalized turn events. It handles ordering, duplicate reports, results, and dismissal. Sidebar, tabline, pickers, and notifications consume the same status. `api.agent.explain()` shows the winning source and why a report was absent, rejected, or replaced, without exposing raw hook payloads.
- **Bind reports to the actual run.** Scope them to the verified pane/PTY and process generation, not just the provider name or conversation ID. Use provider turn IDs and event ordering where available; do not treat arrival order alone as proof that a late event belongs to the newest turn. Reject malformed, duplicate, or superseded reports. Clearing, switching, and exiting must not leave the old run's status on the new one.
- **Use a pane-local transport for managed tmux.** Prototype a bounded pane option written by a verified local helper and read with the existing pane sample. Make updates safe against concurrent reports and pane replacement. The helper is observational: failure must not block the agent or edit its hook decisions. Store only status and identity tokens, not prompts, tool payloads, or conversation references. Status survives closing Neovim while that pane lives, but does not go into the reboot recovery catalog. Native OSC 7501 remains available where it works; don't combine partial transitions from two producers into one turn.
- **Keep the precedence explicit.** Preserve existing explicit registered statuses and integration reports. For auto-discovered agents, use the configured lifecycle reporter for the verified run, then the existing native/screen detector if none is usable. Silence alone does not expire a valid `working` report. Where an adapter cannot report an approval, a current high-confidence screen blocker may temporarily override `working`; it must not settle or reset the turn.

## Delivery

1. **Pi end to end.** Use Pi's start event and final `agent_settled` event, not `agent_end`. Use its abort outcome and supported user-prompt events. Verify the whole path on stock tmux 3.8: a hidden pane stays `working` during a quiet subagent wait, then shows `done` after settlement. Repeat with Neovim closed and reattached. Keep older or unsupported Pi builds on the fallback path.
2. **Codex and Claude Code.** Translate their documented prompt, stop, and interruption hooks; use failure events where available. Verify the minimum supported versions and the meaning of stop hooks that can request continuation. Do not publish a success result from a stop event that is not proven final. If a version cannot supply reliable turn boundaries, use the existing detector rather than enabling a partial adapter that gets stuck in `working`. Preserve user hooks, explicit settings, and provider trust checks. Keep registration and reporting separate from conversation-recovery writes.
3. **Open the same interface to other agents.** Add documented configuration to associate local executable names with a reporter, including the advertised OSC application name for native reporters. Expose a versioned local helper for providers with hooks or extensions; infer and verify the pane/run rather than accepting an arbitrary destination. Ship one example external integration and prove that it works without modifying Sess. Keep Hermes (`hermes`) and AGY (`agy`) on their existing built-in manifests unless configured. Loading custom declarative screen manifests is a follow-up for agents with neither hooks nor native status.

## Acceptance checks

- **Transitions:** quiet waits, queued continuations, repeated composer redraws, approval/resume, success, failure, and cancellation. Check that no tool or child completion becomes parent `done`.
- **Isolation:** duplicates, delayed stops, a replacement process in the same pane, malformed reports, and a reporter from a different pane. Verify that fallback remains usable when reporting is disabled or unsupported.
- **Presentation:** the same status appears in sidebar, tabline, and pickers; reported `done` stays visible in the foreground; background notices do not repeat or replay on attach; legacy focus behavior is unchanged.
- **Provider verification:** run the protocol and transition tests with local fixtures, then capture real hook traces for supported Pi, Codex, and Claude Code versions, on stock tmux for the managed path. A mocked hook is not proof of provider event ordering or trust behavior. Record any unavailable provider checks as open.
- **Repository checks:** update README, help, and architecture docs with supported versions, fallback rules, and how to diagnose status; run the full suite and formatter checks on changed Lua files.
