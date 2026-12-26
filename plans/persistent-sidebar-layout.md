# Replace the editing area without closing the sidebar

Part 1 of [Persistent sidebar](persistent-sidebar.md). Begin after the window probes. Prove this with live views before changing the disk format.

## 1. Give the editor one ownership rule

- [ ] Trace `editor.lua`'s excluded buffers/windows, transient owners, UI2 floats and editing-window selection. Distinguish an instance-owned split from a dismissible popup. Keep sidebar help transient. Don't assume every unlisted buffer, filetype or non-file window is global.
- [ ] Have the sidebar identify its owned buffer and current split to the editor. Verify handles, buffer identity and owner generation before each mutation and after callbacks. Retire stale ownership on closure, replacement or wipeout. A window repurposed by the user must not be closed or moved as a sidebar.
- [ ] Centralize selection of editable windows, layout capture and protected resources in the editor module. Lifecycle callers request capture or replacement, not lists of exceptions. Keep sidebar rendering, keymaps, view, width and polling in `ui/sidebar.lua`. Avoid a public registry until a second consumer needs one.
- [ ] Separate pausing refresh from detaching the split. Suspend work only during editor mutation, not prompts. Balance nested calls and errors. Ignore stale async results; coalesce to one final refresh using committed state. Preserve existing cursor-follow policy rather than restoring an obsolete cursor unconditionally.

## 2. Capture and rebuild a live layout

- [ ] Start with `editor.capture()`, `prune_layout()`, `layout()` and `editor.restore()`. Capture only editing leaves, collapse single-child branches, and preserve logical tab order, selected editing leaf, repeated views of one buffer, window-local view and directory scopes. If the sidebar has focus, use the last valid editing window and its cwd, never the sidebar's.
- [ ] Measure sibling proportions on the pruned tree, excluding panel space and separators. Rebuild within the actual available editing rectangle. Round deterministically and respect window minima. Preflight impossible layouts and fail safely rather than sacrificing the sidebar. Test asymmetric nested splits, fixed dimensions, resize, and open-on-save/closed-on-restore in both directions.
- [ ] Reuse the current tab as the incoming selected tab and one safe editing window as the root. Reconstruct other tabs in saved order without moving the sidebar through intermediate tabs. Do not copy sidebar window options or cwd to new editing windows. A temporary editing root must be plugin-owned and removable only while still pristine.
- [ ] Audit `M.hide()`, `empty_impl()`, `only_window()`, tab creation and rollback for implicit whole-editor operations. Replace broad closes where they affect protected resources with targeted, checked operations. Do not force-close modified buffers, special buffers, foreign windows or jobs. Preserve hidden live views, buffer listing and terminal identity. Revalidate after autocmds; abort on lost ownership or an unsafe last window.

## 3. Follow real tab changes

- [ ] On ordinary user tab navigation, move the existing split once to the outer edge of the current tab with `nvim_win_set_config`. Skip moves when already attached. Preserve destination focus, saved width and view. Coordinate with existing `TabEnter`, `WinClosed`, resize, and last-editing-window handling. Suppress recursive moves during layout construction, then reconcile the final target.
- [ ] For a Sess-controlled tab removal, retain an editing window in the source until transfer succeeds. If the sidebar is the last window, establish a safe root first or refuse the move. Never close the source and hope to recover the same ID.
- [ ] Distinguish explicit sidebar close from deletion of its host tab. For external tab destruction only, reconcile after the event sequence settles: if still requested, attach once using the surviving buffer, or report failure. Never resurrect a panel closed by a later action. Cover `:close`, `:quit`, `:tabclose`, buffer wipeout and exit.

## 4. Rollback and proof

- [ ] Exercise the editor module directly with captured views before wiring the new disk path. Inject failures after clearing an editing leaf, creating a tab, restoring cwd and moving the panel. Restore the outgoing layout, selection, listing, cwd and live jobs without closing the panel. Surface both original and rollback errors if recovery fails.
- [ ] Preserve `lifecycle/editor_rollback.lua` and operation-scope guarantees: before-hook failure prevents mutation, commit precedes observers, observer errors remain diagnostics, nested lifecycle mutations stay blocked. Check that rollback cannot trigger an unintended sidebar move or duplicate polling.
- [ ] Extend `tests/cases/sidebar_switch.lua`, `sidebar.lua`, `cwd_scopes.lua` and terminal transition coverage. Assert actual window IDs and close counts, not only `bufwinid`. Verify two sessions can share a modified file buffer without losing text. Run the attached-frame checks from the parent plan again after disk integration.
