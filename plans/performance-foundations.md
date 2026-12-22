# Sess performance: startup and shared infrastructure

Use the [runtime plan](performance-runtime.md) to prioritize these changes by their effect on everyday editing. Both plans use the same benchmark fixtures.

## Goal

Make Sess cheaper to start, quieter while idle, and faster to use with many saved sessions or active agents. Measure the time users wait for the first command and the first usable editor view so that deferring work does not hide a regression.

Command registration was the initial measured cost. The [paired benchmark results](../benchmarks/RESULTS.md) now cover startup and first use, shared agent probes, sidebar refresh, catalog reads, Git discovery, tmux preview, switching, and copying. Unchecked items are partial or deferred; the results explain the remaining gaps.

## Baseline and targets

Five fresh headless Neovim processes (`v0.14.0-dev-26+gf6ee388dae`, `-u NONE -i NONE -n`, repository prepended to `runtimepath`) took 35.80–36.41 ms to source `plugin/sess.lua`, averaging 36.03 ms. This loaded 83 `sess` modules before `setup()`. In a separate process, requiring `sess.api` first took 24.84 ms and loaded 50 modules. These timings overlap. They exclude Neovim startup and do not represent a user's configured bytecode cache.

Use these initial targets on the same benchmark host. Treat timing targets as investigation thresholds, not portable CI assertions.

| Metric | Initial target |
| --- | --- |
| Source `plugin/sess.lua` | Under 2 ms and 1–3 Sess modules |
| Registration plus default `setup()` without restoring a session | Under 10 ms |
| Warm listing of 100 saved sessions | Under 10 ms |
| Main-thread work per unchanged sidebar refresh | Under 1 ms |
| Duplicate concurrent probes for the same agent and compatible request | Zero |
| Structural sidebar rebuilds while idle after initial render | Zero |

## Implementation sequence

### 1. Establish repeatable measurements

- [x] Use isolated data directories and disposable fixtures. Record the revision, Neovim version, loader settings, OS, filesystem, and relevant Git and tmux versions. Never benchmark against the user's live session store.
- [ ] Time registration, setup, first completion, first command, first picker results, and subsequent opens separately. Count loaded Sess modules after each stage. Compare fresh processes with and without the bytecode cache, and keep warm in-process runs separate.
- [x] Compare stores with 0, 100, and 1,000 sessions. Exercise idle and changing agents with the sidebar and notifications enabled separately and together. Include a no-agent case and a closed sidebar.
- [ ] Record elapsed time, main-thread stalls, and counts of probes, spawned processes, filesystem checks, and UI writes. Report median and p95 over at least 30 runs per timed scenario. Use fixed observation windows for idle work.
- [x] Keep instrumentation opt-in. Prefer deterministic work counts in regression tests. Compare each change with its baseline on the same fixtures, including any cost moved to first use.

### 2. Load commands and API modules on demand

Start at `plugin/sess.lua`, `lua/sess/ui/command.lua`, `lua/sess/api/init.lua`, and `lua/sess/init.lua`.

- [x] Register `:Sess` with lightweight execution and completion callbacks. Load the selected handler on demand. Completion must not load unrelated handlers or optional integrations.
- [x] Replace eager imports on the registration and setup paths with direct imports of the required modules. Preserve the public `sess.api` interface. Check marks, sidebar, tabline, and autocmd setup for imports that pull the whole graph back in.
- [x] Preserve startup restore timing, configured keymaps, repeated setup behavior, and errors before setup. Test command execution and completion when either is the first interaction, including without Telescope installed.

### 3. Share agent probes across consumers

Trace `lua/sess/api/active.lua`, `lua/sess/ui/notifications.lua`, `lua/sess/ui/sidebar.lua`, and the tabline's actual status source. Count underlying probes before introducing another cache.

- [x] Reuse in-flight agent work for compatible snapshot consumers. Keep marks, notification status epochs, and consumer-specific filtering separate. Respect requests that bypass the snapshot cache. The native tabline's per-terminal probes remain independent; they are not covered by the snapshot work counts.
- [x] Do not add completed-result reuse beyond existing freshness requirements. Discard stale results after a generation change. Cancelling one consumer must not cancel another's work or publish a partial snapshot.
- [x] Stop polling when no interested consumer remains. Test overlapping refreshes, session switches during a probe, failed probes, and closing the sidebar mid-request. Verify each eligible notification is delivered exactly once.

### 4. Refresh only changed sidebar content

- [ ] In `lua/sess/ui/sidebar.lua`, distinguish changes to tree structure from changes to selection, agent status, and Git indicators. Use committed lifecycle events and relevant editor events for changes Sess can observe. Coalesce bursts during a transition.
- [x] Retain throttled checks for external changes without a reliable event. Update only affected rows and highlights. Skip buffer writes when output is unchanged.
- [x] Verify that idle refreshes preserve cursor position, expansion, scroll position, and selection. Test tab changes, renames, terminal exits, external Git changes, and rapid switches. Check that closing and reopening the sidebar leaves no duplicate timers.

### 5. Reduce blocking Git and tmux calls

- [x] Inventory synchronous waits in `lua/sess/worktree/git.lua` and `lua/sess/terminal/tmux.lua`. Separate informational queries from operations whose success determines whether a transition can proceed.
- [ ] Move informational queries off the rendering path. Batch compatible tmux requests, reuse repository facts within an operation, and cache stable capability checks only while their environment remains valid.
- [x] Keep required ordering, timeouts, exit-status checks, and diagnostics. Test slow, missing, and failing tools. Ignore late replies for replaced sessions or closed views. Never infer that a job is safe to discard from a stale or failed probe.

### 6. Reduce repeated catalog validation

`lua/sess/storage.lua` lists the store and checks metadata stamps even on a warm catalog hit. Measure directory scans, stamp checks, JSON reads, and copying separately.

- [x] First reuse validated results within a single read operation. Invalidate affected entries after writes and invalidate uncertain state on failure. Avoid sharing results across callbacks that can change the store.
- [ ] If repeated UI reads remain expensive, compare a bounded freshness window with filesystem notifications. Define how missed events and external writers are handled before accepting stale display data. Revalidate targets against authoritative storage before mutation. Deferred: the 100-session warm target is already met.
- [x] Extend `tests/cases/catalog_cache.lua` and related lookup cases for external additions, edits, removals, corrupt records, and partial writes. Preserve diagnostics and never repair or delete records as a cache optimization.

### 7. Profile session switching by stage

- [ ] Time safety checks, outgoing capture and save, target reads, buffer and window restoration, directory scopes, terminal restoration, metadata updates, observers, and final redraw. Measure both time to a usable editor and time to completion.
- [x] Compare small and large layouts, cold and already-loaded buffers, and warm sessions with and without a built-in live terminal. `auto_save` only applies on exit, not to the required outgoing switch save. A busy UI-attached switching target remains open; no lifecycle change was justified by the headless results.
- [ ] Remove proven duplicate enumeration and metadata reads. Reuse buffers only when identity and live state match. Defer redundant UI work, not required persistence, safety checks, or hooks.
- [x] Test failed saves, failed restores, modified and non-file buffers, running jobs, and rollback. Before-hook failures must abort. Commit state before post-operation observers; preserve diagnostics and recursion guards.

### 8. Reduce copying only where profiling justifies it

- [x] Measure allocation and garbage collection proxies in active snapshots and catalog reads. Time deep copies separately from the request and retain the copies protecting callers and observers.
- [x] Keep defensive copies at public boundaries and test that mutating returned data cannot alter cached results, other consumers, or future snapshots. The profiles did not justify further copy removal.

## Acceptance checks

For each implementation step, record before-and-after results and any regressions. Add focused behavior tests, run `sh tests/run.sh`, and run `stylua --check` on changed Lua files. Review the diff for changes to persistence, live editor state, error reporting, and event order. Update `docs/architecture.md` if ownership changes, and update the README and Neovim help if user-facing behavior changes.

Finish by rerunning the original scenarios together. Report missed targets and deferred work explicitly, including optimizations ruled out by measurements.
