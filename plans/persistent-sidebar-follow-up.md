# Fix session restore edge cases and reduce switch latency

Follow-up to [Persistent sidebar](completed/persistent-sidebar.md), [editing layouts](completed/persistent-sidebar-layout.md) and [snapshots](completed/persistent-sidebar-snapshots.md). The review covered the worktree based on `98ecf32`. Fix the three P1 cases before merging. Treat the performance changes as hypotheses: measure each one independently and keep only changes that justify their complexity.

## Implementation outcome

The restore, resume, rollback and placeholder fixes are implemented. The
retained performance changes are bottom-up geometry capture, inactive-tab
summaries, and transition-local reuse after a fresh byte-identical snapshot
read. See the [paired probe results](../tests/probes/sidebar-follow-up.md).

Buffer protection still rescans where a callback can change the affected
buffers. The ownership index and narrower writer scan were not adopted; see
the measured costs and safety trade-offs in the probe results.

## 1. Make sidebar layout decisions consistent (P1)

- [x] **Fit each destination tab independently.** Extend `tests/cases/layout_preflight.lua` with warm and cold switches from a wide sidebar to a narrower layout. At 80 columns, five editing windows with a minimum width of 10 plus four separators need 54 columns. A 48-column sidebar won't fit, but a 25-column sidebar plus its separator will. Test both a reused host tab and a newly created tab.
- [x] Use the same width calculation in `lua/sess/editor.lua` preflight and layout construction, with the sidebar's width policy supplied by `lua/sess/ui/sidebar.lua`. Account for minimum sizes, separators, status lines, tabline and winbar. Preserve the preferred width for roomier tabs and the host pane's identity. Reject genuinely impossible layouts before teardown. Verify the original editor and sidebar survive failure.
- [x] **Open from a crowded tab.** Reverse the opening order in a new `tests/cases/sidebar_tab_views.lua` case. Start in a tab without space for a pane, with a second eligible tab. Keep the sidebar logically open if another tab was prepared. Do not steal focus or close successful panes because the current tab has none.
- [x] Check switching to the roomy tab, making space in the crowded tab, explicit close and reopen, and opening when no tab qualifies. Preserve real preparation errors and avoid orphaned windows, mappings or refresh callbacks. Exercise left and right placements.

## 2. Validate resume targets and report rollback failures

- [x] **Unusable previous session (P1).** In `tests/cases/resume.lua` or `resume_transitions.lua`, remove only an inactive previous session's window-local directory. Keep its metadata cwd and snapshot intact. Replay must skip the unusable selection with a diagnostic, preserve the saved record and restore eligible sessions. Verify `:Sess-last` does not select the rejected entry.
- [x] Share the readiness check between `lua/sess/lifecycle/resume.lua` and `load.lua`. Check snapshot structure for all candidates and disk restore prerequisites only when no live view exists. Cover a missing tab-local directory and a usable live view with stale disk paths. Keep revalidation after hooks and outgoing saves.
- [x] **Rollback diagnostics (P2).** In `lua/sess/lifecycle/editor_rollback.lua`, collect diagnostics returned by `editor.restore(original, true)`. Report them alongside the initiating error without hiding a failed restoration or deleted-buffer error. Inject a temporary-buffer cleanup failure during rollback in `tests/cases/editor_in_place.lua` or `transitions.lua`. Assert the caller sees both errors, the original one first, and no destination commit occurs.

## 3. Establish a scaling baseline

The [paired UI measurements](../tests/probes/sidebar-baseline.md) found lower open-sidebar medians but slightly higher closed-sidebar tail latency in small samples. They do not establish how large sessions behave. A separate headless `editor.only_window()` check counted eight full enumerations of 201 buffers while closing seven splits. Reproduce that count before changing protection.

- [x] Record a baseline on the corrected worktree before optimizing. Use the same Neovim build, fixture, screen size and sample count for each before/after pair. Keep the original small fixture. Add 100 and 1,000 buffers, 5 and 20 tabs, and nested splits. Vary one dimension at a time and include a terminal-heavy case.
- [x] Use `tests/probes/sidebar_ui.lua` for warm and restart-backed switches with the sidebar open and closed. Use `benchmarks/runtime_save.lua` for save costs. Record median, p95, longest stall, sample count, pane identity changes and bad frames. Separate foreground work from scheduled refreshes.
- [x] Count full buffer scans and visits, window geometry reads, inactive view copies, snapshot reads, JSON scans and decodes in test or benchmark code only. Compare counts as well as timings. Repeat noisy results rather than treating small local timing differences as thresholds.

## 4. Reduce editor traversal costs

- **Deferred: Buffer protection.** Trace `preserve_buffers()`, `protect_buffers()`, `close_window()` and `hide()` in `lua/sess/editor.lua`. Aim for one initial pass per protection scope and targeted rechecks before destructive operations. Track buffers created, repurposed or given new lifetime options by callbacks. Retain a full rescan wherever affected buffers cannot be identified safely.
- **Deferred with buffer protection.** Verify ordinary split closure no longer visits every buffer per close. Test nested protection, callback-created buffers, changed `bufhidden`, modified files, non-file buffers, running terminals, user cancellation and failed teardown. Restore original options on success and failure. Do not weaken native close checks.
- [x] **Geometry capture.** Compute subtree dimensions and sibling weights bottom-up in one traversal. Reuse measured leaf sizes instead of walking descendants again. Check all consumers, including floats and rollback, before dropping saved width or height fields. Compare mixed horizontal/vertical trees, proportions, focus and cursor views after warm switch, restart and rollback.

## 5. Reduce sidebar refresh work

- [x] **Inactive tab summaries.** In `lua/sess/state.lua`, expose only the data `session_tabs()` needs for expanded inactive sessions: tab identity, name, editing window and buffer. Preserve the editor's window-selection fallback. Return detached summaries, not mutable state or deep copies of whole views. Keep current-tab reads live.
- [x] Verify unchanged refreshes avoid full inactive-view copies. Check tab selection, renames, buffer changes, terminal identity, Git status and cursor-follow behavior. Preserve row invalidation when any displayed input changes.
- **Measured; index not adopted.** Measure `is_session_excluded_buffer()` in `editor.lua` and the `WinClosed` handler in `ui/sidebar.lua`. Prefer direct lookup from valid handles. If an index is needed, update it at registration and retirement, including shared buffers, failed preparation, closure, repurposing and wipeout. Test stale handles and unrelated editing-window closures. Never claim a user window based on an old handle alone.

## 6. Avoid parsing unchanged snapshots twice

- [x] Profile `lua/sess/lifecycle/load.lua` and `lua/sess/storage.lua` separately for read, byte scan, decode, schema validation and cold-path availability checks. Keep every required storage read, including the final read after outgoing observers. `tests/cases/switch_validation.lua` already checks read order.
- [x] If parsing dominates, reuse a validated record only within one transition and only after a fresh, safe read of identical bytes for the same target. Keep the record private and unmodified. Do not trust timestamps alone. Bound retained memory and discard it on every exit. Recheck filesystem availability and file identity independently of parsing.
- [x] Evaluate a narrower check for newly encoded records separately. Keep the strict scanner for disk input and validate existing records before replacement. Prove the write path cannot emit data the reader rejects, including invalid UTF-8, numeric values, depth and size limits. Keep the current scanner if equivalence is unclear or savings are negligible.
- [x] Extend `snapshot_records.lua`, `switch_validation.lua` and storage tests for unchanged bytes, same-size replacements, deletion or corruption by observers, duplicate keys, unavailable paths and failed writes. Verify corrupt records are never overwritten and atomic replacement and durability checks remain intact.

## 7. Consolidate placeholder safety checks

- [x] Compare `lua/sess/terminal/views.lua` and `lua/sess/snapshot.lua`. Share only the pristine-buffer checks that agree: validity, original changed tick, expected options, name, modified flag and empty contents. Keep ownership, listing, visibility and deletion policy with each caller.
- [x] Test both cleanup paths with an untouched placeholder, text added then undone, a renamed or repurposed buffer, changed options and a visible buffer. Preserve anything the caller cannot prove it owns and can safely remove. Report cleanup failures.

## Completion checks

- [x] Add a failing regression before each behavior fix. Run the focused cases after each change. Keep correctness fixes independent of benchmark results.
- [x] Run `stylua --check` on changed Lua files and `sh tests/run.sh` through the repository's required heavy-job queue for the full suite. Queue resource-intensive benchmarks and probes there too.
- [x] Repeat the strict sidebar UI probe with its negative control and terminal cohorts. Record Neovim versions, missing dependencies and known native right-split resize failures separately. Do not count unrun cases as passing.
- [x] Publish paired measurements in the repository's benchmark or probe notes. Explain any regression or defer the optimization. Verify no new pane reattachments, bad frames, lost diagnostics or discarded editor state.
- [x] Reconcile `README.md`, `doc/sessionizer.txt` and `docs/architecture.md` with the tested behavior and ownership boundaries. Review the final diff for unrelated changes.
