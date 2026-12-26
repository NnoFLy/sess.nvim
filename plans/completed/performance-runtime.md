# Sess performance: everyday editing

## Goal

Keep Neovim responsive while users edit, switch projects, and monitor agents. Measure the delay between an action and a usable result, including the next keystroke. A fast first redraw is not enough if background work then blocks input.

The [foundations plan](completed/performance-foundations.md) covers startup, shared probes, catalog validation, and other implementation details. Use its benchmark harness and fixtures. When a workflow below exposes a shared bottleneck, implement the fix once and rerun every affected workflow.

See the [runtime measurements](../benchmarks/RUNTIME.md) for paired results, work counts, and remaining gaps. Unchecked items are partial or deferred.

## 1. Measure everyday workflows first

- [x] Compare ordinary editing with Sess disabled, with default settings, and with the sidebar, tabline, and notifications active. Replay the same typing, scrolling, buffer changes, and tab switches in each configuration.
- [x] Start with five active projects, each with two tabs, two windows per tab, and ten file buffers. Alternate between two projects, cycle through all five, and open an inactive session. Run with auto-save enabled and disabled separately.
- [ ] Add a busy fixture with ten active sessions across six repositories, 15 terminal jobs, and eight agents. Include linked worktrees. Exercise idle agents, status changes, and slow or unavailable external tools.
- [ ] Record time to first usable result, time to completion, and the longest main-thread stall. Report median and p95 separately for cold and warm runs. Count redraws, buffer writes, probes, subprocesses, and saves per action. Use a UI-attached Neovim for interactive measurements.

### Proposed budgets

These are initial median targets for the five-project fixture, not measured results. Record tail latency alongside each target. Compare the busy fixture separately to show how costs grow.

| Action | Target |
| --- | ---: |
| Render the tabline | < 0.5 ms |
| Move the sidebar cursor | < 1 ms |
| Expand or collapse a session | < 5 ms |
| Select a tab in the current session | < 10 ms |
| Open a warm sidebar or picker | < 20 ms |
| Filter picker results or move selection | < 5 ms |
| Show a cached preview | < 10 ms |
| Switch to another active session or return to the previous one | < 30 ms |
| Save a session | < 30 ms |
| Restore an inactive session | < 100 ms |
| Refresh unchanged UI | < 1 ms of main-thread work and no UI writes |

## 2. Switch between projects

- [x] Trace `next_session()`, `prev_session()`, previous-session navigation, and picker selection through `lua/sess/lifecycle/load.lua`. Distinguish moving a focused sidebar cursor from actually switching sessions.
- [x] Measure current-session selection, same-session tab navigation, an active destination with a live view, and an inactive destination separately. Preserve the existing current-session shortcut and report stale tab selections.
- [ ] Check whether active switches repeat target lookup, layout capture, buffer loading, or terminal discovery. Reuse valid runtime views and buffers where possible. Fall back to the normal restore path when live state is insufficient.
- [x] Compare editor state after repeated round trips: buffers, cursor positions, splits, directory scopes, terminal jobs, current and previous sessions. Verify that failed saves and before-hooks still stop the transition and that post-operation observers see committed state.

## 3. Keep typing and scrolling responsive

- [x] Profile `lua/sess/ui/tabline.lua` during redraws with file tabs, terminal tabs, and repeated views of one terminal. Count editing-window lookups and job and workload checks before deciding what to cache.
- [x] Move expensive status collection out of rendering. Reuse labels while their inputs are unchanged. Invalidate them on tab, window, buffer, session, and terminal identity changes.
- [x] Verify correct labels after a rename, job exit, or terminal replacement. Check that repeated redraws do not launch processes or trigger discovery, including when agent labels are disabled.

## 4. Monitor agents without slowing down editing

- [ ] Compare probe counts with each consumer alone and all consumers together. Separate terminal identity from volatile status. Reclassify when a shell launches a different program, even if the terminal buffer and shell job remain the same.
- [ ] Test adaptive polling against the current fixed interval. Trial 250–500 ms for focused running agents, 1 second for other visible agents, 2 seconds in the background, and 3–5 seconds when idle. Stop polling exited jobs. Treat these as experiments, not new defaults.
- [ ] Measure CPU use and notification delay together. Reject a policy that misses short transitions, duplicates completion alerts, or violates configured refresh behavior. Never use cached display status to decide whether a terminal is safe to discard.

## 5. Navigate the sidebar and picker

- [x] Separate cursor movement, expansion, and selection from data refresh. Measure rows touched per action. Add row indexes only if repeated scans are significant. Preserve focus, scroll position, expansion, and highlights after updates.
- [x] Show available picker rows before optional Git or agent details arrive. Build on the existing asynchronous refresh path in `lua/telescope/_extensions/sess/pickers.lua`. Preserve the query, selection, and last good rows when enrichment fails.
- [ ] Type a query and move through 20 entries in one second. Reuse searchable text where valid, avoid store scans per keystroke, and cancel obsolete previews. Verify that a delayed result cannot replace the selected preview or reopen a closed picker. Headless Telescope now verifies the filter and 20 preview updates without additional scans; attached client key latency is unmeasured.

## 6. Save and auto-save

- [x] Measure capture, serialization, snapshot writes, and metadata updates separately. Compare no edits, cursor movement, a resized split, a new tab, a changed working directory, and a terminal transition.
- [ ] Count duplicate captures and writes during explicit save, switch, and exit. Eliminate redundant work within an operation before considering incremental persistence. The profile now counts this work; it does not establish that either switch capture can be removed safely.
- [ ] Skip a write only when equivalence and the required persistence guarantees can be established. Do not rely on editor events alone. Test external changes, missing snapshots, failed writes, and a subsequent restore in a fresh process.

## 7. Handle rapid input and slow Git commands

- [ ] Replay next, next, next, previous while status requests are pending. Coalesce redraws and discard obsolete read results. Preserve the order and safety checks of accepted lifecycle operations, including their hooks and diagnostics. The busy replay verifies the accepted order with normal background work, but does not force a status request to remain pending.
- [ ] Open several sessions from linked worktrees. Share repository discovery and worktree inventory where valid. Keep branch and dirty state specific to each worktree. Refresh affected information after worktree changes.
- [ ] Delay Git and tmux responses deliberately. Verify that navigation stays usable, late responses cannot overwrite newer state, and failed commands remain distinguishable from clean or idle status.

## 8. Check long-running sessions

- [x] In a disposable store, open 20 sessions, switch 500 times, open and close the sidebar and picker 100 times each, cycle terminal jobs, then unload the sessions.
- [ ] Compare timers, autocmds, pending requests, cache entries, retained memory after collection, and interaction latency before and after each batch. Wait for scheduled callbacks to settle before sampling.
- [ ] Repeat the cycle to distinguish bounded cache growth from leaks. Investigate steadily rising resource counts, callbacks targeting closed views, and worsening p95 latency. Both measured batches retained inactive handles with Telescope; no leak-free result is claimed.

## Acceptance checks

For each workflow, record the baseline, the measured bottleneck, the change, and the result. Include the busiest fixture and any trade-off in freshness, memory, or first-use latency. Add deterministic regression tests for correctness and work counts. Follow the [foundations acceptance checks](completed/performance-foundations.md#acceptance-checks) for implementation changes. Leave unmet targets visible rather than weakening safety checks to meet them.
