# UX phase 3: Help users find waiting agents and understand terminal lifetime

## Goal

Users can identify the next agent that needs input, jump to it and return to their previous work. They can tell whether a terminal will survive a restart and whether an action will remove history.

Follow the existing [agent status](agent-status.md) and [recovery](agent-recovery.md) contracts. This phase changes presentation and navigation, not provider detection, launch behavior or ownership rules.

## Implementation order

- [x] In `lua/sess/ui/agent_status.lua`, try the full status and age when appropriate, then a compact marker and age, then the marker alone. In compact mode start with the marker. Use display width and the existing attention clock. Never invent a wait time for unknown state.
- [x] Summarize hidden agents on collapsed session rows in `lua/sess/ui/rows.lua`. Prioritize blockers over unseen finishes, then routine activity. Count each agent once even when it also appears on a tab. Use the same meaning in sidebar, picker and opt-in tabline status. Preserve row order.
- [x] Expose `:Sess next-blocked`, `:Sess next-done`, `:Sess attention` and `:Sess acknowledge` in relevant help. Verify navigation across sessions, wraparound and the return path. Focusing an unrelated terminal must not acknowledge a completion.
- [x] Audit `lua/sess/ui/notifications.lua` for repeated observations, focus changes and simultaneous completions. Group bursts only if every actionable item remains discoverable. Keep notification delivery separate from acknowledgement. Do not change polling intervals here.
- [x] In terminal actions and previews, distinguish ordinary local jobs, verified persistent workloads, retained history and unavailable status. Use [phase 1](completed/ux-01-trust-and-consistency.md) labels for stop, remove, unload and delete. Explain what survives each action.
- [x] For failed reconnects, identify the terminal and cause, then offer a supported retry or inspection route. Recheck ownership before reconnecting. Never treat a failed probe as evidence of exit or launch a replacement automatically.

## Acceptance checks

- [x] Use a fixed clock to test marker-only, marker-plus-age and full labels at exact width boundaries, with and without icons. Assert meaningful output without color.
- [x] Collapse a session with a blocker, an unseen completion and a running agent. Resolve each in turn. The summary updates without moving the cursor or hiding the remaining attention.
- [x] Exercise simultaneous completions, duplicate polls, stale updates and acknowledgement in `tests/cases/agent_notifications.lua`, `agent_attention.lua` and `sidebar_agent_status.lua`.
- [x] Use an isolated tmux server for reconnect, stopped history and unavailable-server cases. Verify no duplicate workload starts, no unapproved history removal and no false running or stopped label.
- [x] Update terminal and attention help, run the queued suite and check changed Lua files with StyLua.

Next: [Perceived performance](ux-04-perceived-performance.md).
