# Keep the sidebar in place across session switches

**Goal:** A user watching the sidebar during a switch sees the selection change, not the sidebar disappear. A plugin tracking its window sees the same window and buffer IDs. Both are acceptance requirements.

Use an instance-owned sidebar and replace the editing area in place (B1). A global window is still a native split in exactly one tab. “Global” describes who manages its lifetime, not a new kind of Neovim window. Start with the sidebar only. No public pinning interface, arbitrary plugin adoption, hidden fleet of session tabs, overlay, or migration of old snapshots.

## Why this takes more than keeping a buffer alive

- `lua/sess/ui/sidebar.lua` already reuses a hidden scratch buffer. Its transient owner closes the split in `suspend_transient()` and attaches another in `resume_transient()`.
- `lifecycle/save.lua` captures a live view **and** writes a disk snapshot. In `editor.lua`, both native snapshot generation and protected editor changes can invoke `transient_call()`. A warm switch can therefore close the split even if restore never reads disk. Count both phases; don't skip required saves.
- `lifecycle/load.lua` prefers live views, otherwise sources a native session. Generated `:only` and `:tabonly` assume control of the whole editor. Hiding a float didn't protect it from `:only` in a local probe. Don't edit generated Vimscript or rely on `lazyredraw` for correctness.

## Evidence and limits

Neovim's [window interface](https://neovim.io/doc/user/api.html#nvim_win_set_config()) allows cross-tab moves except for the source tab's last window. On local Neovim 0.14.0-dev, 20 alternating moves preserved IDs, width and editing focus with zero sidebar `WinClosed` events. With a nested target, `{ win = -1, split = "left", width = 22 }` placed the split outside the target layout. A separate `:tabclose` closed the sidebar **before** `TabLeave`. These were small headless probes, not measurements of Sess or a guarantee on stable Neovim.

## 1. Establish the baseline before changing behavior

- [ ] Extend the embedded UI approach in `tests/cases/native_restart.lua` and `startup_ui2.lua`. Use isolated stores, fixed dimensions and distinct sidebar/editor text. Record sidebar IDs, width, focus, event order and timings around save, editor replacement, rollback, commit and scheduled refresh.
- [ ] Replay line-grid events in order, including clear, scroll, resize and repeated cells. Inspect completed frames at [flush](https://neovim.io/doc/user/api-ui-events.html#ui-event-flush), not individual grid edits. Include the frame before input and continue through settled refresh and a following keystroke. Prove the detector fails on a deliberately missing sidebar frame even if the final frame is correct. Report whether the current plugin actually produces a bad frame.
- [ ] Verify on latest stable and local dev: same-tab reuse, cross-tab moves into nested splits on each supported side, focused sidebar, narrow screens, last-window refusal, user close and external tab destruction. Record versions and failures. If a normal move cannot preserve identity, resolve that before committing to a storage change.
- [ ] Compare sidebar open vs closed, warm vs restart-backed loads. Record frame counts, close counts, median/p95 input-to-usable-editor time and longest stall with sample sizes. Separate foreground work from async metadata. Don't infer lag from window events alone.

## 2. Implementation order

1. [Editing area and window ownership](persistent-sidebar-layout.md): prove in-place replacement and rollback using live views, without changing production persistence.
2. [Structured snapshots](persistent-sidebar-snapshots.md): build the disk projection against the tested layout contract. Switch readers and writers together. Keep the existing production path until both plans pass their integration checks.
3. Enable persistent ownership throughout the lifecycle. Remove the sidebar's close/reopen protocol, not the safeguards used by other transient UI. Audit save, create, load, selected-tab load, unload, workspace changes, startup/resume, exit, and rollback. No remaining route may run a whole-editor command against a protected split.

## 3. Release checks

- [ ] For successful Sess-controlled switches and recoverable failures with an open sidebar: same valid window and buffer, zero sidebar closes, exactly one attachment, **zero completed frames with a missing, blank or displaced sidebar** at fixed dimensions. No frame showing the editor expanded through the sidebar. Repeat with rapid next/previous, sidebar actions, commands and picker loads. Compare timing to baseline; investigate regressions even if no blink remains.
- [ ] Verify expected active row, tab, editing focus, width, view and polling after scheduled work finishes. A closed sidebar stays closed. Test failed save, failed restore, cancellation, busy callbacks and external closure separately; don't count explicit user closes as switch failures.
- [ ] Update `README.md`, `doc/sessionizer.txt` and `docs/architecture.md` together. Explain the new format, unsupported records, what survives restart, and the difference between switching and external tab closure.
- [ ] Run focused tests, StyLua checks for changed Lua, and the full `sh tests/run.sh` through the repository's heavy queue. Report missing UI, platform and tmux coverage explicitly. Review unrelated working-tree changes separately.
