# Show which agents need attention

Build on the [shared status display](terminal-status-ui.md). Users should be able to find a pending decision or an unread result without inspecting every session. Keep ordinary session order stable.

## 1. Separate seen state from reported activity

Track attention in the agent layer, not in a sidebar row, picker selection or notification callback. Use the existing verified run identity and completion transition. Two views of one workload share a single observation. A replacement pane, restarted job or new run must not inherit the previous run's attention or timers.

| Event | Attention behavior |
| --- | --- |
| Agent becomes blocked | Show needs input until the blocker clears. Visiting it does not resolve it. |
| Confirmed completion away from the live terminal | Mark the completion unseen once. Count it in both session summaries. |
| Completion while focused, or successful focus of that live terminal | Mark the completion seen. Remove its count from both summaries. |
| Preview, inspect, failed focus or cancelled switch | Leave attention unchanged. |
| New activity, run end or source reset | Retire obsolete attention. Reject callbacks for earlier runs. |

Keep existing source semantics: focus can dismiss screen-derived completion; a native report may remain `done` and display a muted finished label. Do not implicitly call `api.agent.acknowledge()` on focus. For explicit acknowledgement, use the existing API where applicable, preserve its documented behavior and report failures. Never acknowledge a newer completion through an old selection.

An idle or ambiguous screen, a title hint or a stale snapshot cannot create a completion. Don't replay notices when opening a view, refreshing a list or reconnecting. Keep attention in memory; don't infer unread history from a first snapshot.

## 2. Show time in state

Record a monotonic timestamp on a meaningful observed transition, not on each poll. Omit duration when the start is unknown. Show elapsed whole minutes on wide rows and explain the time in details: time waiting, time working or time since completion. Acknowledgement doesn't restart the clock. A long duration alone does not mean stuck.

Use one coarse refresh for visible time labels. Stop it when no relevant surface is visible. Reuse the same clock for sidebar and picker tests. A clock tick must not initiate terminal discovery, re-sort results or trigger a notification.

## 3. Navigate and acknowledge

Propose these commands without new global mappings:

- `:Sess attention` opens a filtered agent picker: needs input first, then unseen finishes. Within each group show oldest known transitions first, unknown ages last, with stable session and agent tie-breakers. Show an explicit empty state.
- `:Sess next-blocked` and `:Sess next-done` cycle through the same eligible targets, wrapping once. The latter skips seen results.
- `:Sess acknowledge` handles the focused completion. Offer the same action for the selected agent in both surfaces. Keep Inspect and Focus available alongside it.

Use one query and action path for the commands, sidebar and Telescope. Keep existing mappings where possible. Show identical action names, availability and reasons in both help views. Distinguish selecting a row from entering the live terminal. Revalidate session, workload and transition before acting. Reuse existing safe focus and session switching; if a target vanished or switching was cancelled, report it without marking anything seen or jumping elsewhere.

## 4. Notify only on a new event

Reuse the existing notification pipeline and respect its enablement and delivery settings. Keep new blocker notices opt-in. Prefer blockers over finishes, suppress notices for the focused live workload and deduplicate by verified event across all views. Repeated polls of the same blocker are not new events. Combine bursts within a bounded window, rechecking eligibility before delivery. Acknowledging a pending result removes it from the batch.

Use the same labels as the rows, for example `codex · backend · needs input`. Include a safe tab label when useful. Never include a prompt, output, report payload or command arguments. Delivery failure must not change attention state.

## Acceptance checks

- With a fake clock and two views, exercise blocked → working → done → seen → working → done. Check both surfaces, collapsed counts, navigation order and exactly one eligible notice per event. Repeat with the sidebar closed.
- Cover native vs inferred completion, focused completion, idle without completion, stale identities, hidden panes, cancelled switches, acknowledgement failure and a new result arriving during selection.
- Test disabled notifications, opted-in blockers, burst grouping, focus during the delay and delivery failure. Assert no replay on refresh and no background timer after the last visible time label closes.
- Follow the documentation and validation checklist in the [shared plan](terminal-status-ui.md#acceptance-checks).
