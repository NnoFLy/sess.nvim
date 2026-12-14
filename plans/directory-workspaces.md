# Resume a workspace by its launch directory

## Goal

Open `nvim ~/project-1`, run `:Sess load ~/project-2`, and quit with project-2 current. Starting `nvim` in `~/project-1` should bring back both sessions in order, with project-2 current and project-1 available through `:Sess last`. Opening `~/project-3` should start a separate workspace.

Replace global resume behavior outright. Directory workspaces are the default, not an additional startup mode. No migration or compatibility layer.

## Workspace contract

A **workspace** is the resume state for one directory in one session store. Its **anchor** is the exact directory the user explicitly opened, or the working directory at Sess setup for a bare launch. Neovim does not expose a separate launch cwd after init code changes it; configure Sess before such changes to anchor bare launches to the original cwd. Keep the captured anchor fixed until exit, even after `:cd`, `:tcd`, `:lcd`, session switches, or unloading the session for the anchor itself.

Only the anchor selects a workspace. Opening project-2 directly resumes project-2's own workspace, even if project-1 remembers it as a member. `:Sess load ~/project-2` loads just that session into the current workspace. It never imports another workspace or changes the anchor.

Workspaces share the session catalog and the latest snapshot of each session. They remember membership, order, current selection, and previous selection independently. They do not isolate concurrent edits to the same snapshot or create copies of terminal jobs.

## Startup

| Launch | Anchor |
| --- | --- |
| `nvim` or `neovide` without targets | Working directory when Sess runs `setup()` |
| `nvim .` or `nvim path/to/project` | Explicit directory resolved against the initial working directory |
| File, new file, multiple targets, stdin, startup commands, native session, or uncertain layout | None |

Use the existing session directory normalization rules. Do not search parents, infer a Git root, or look up workspaces by member ID. Keep the existing startup safety checks: only take over a verified empty editor or the expected directory placeholder. Recheck before making changes. Never clear a file explorer or user buffer to force a restore.

For an eligible launch, read the anchor's record before looking for an individual session:

| Record | Action |
| --- | --- |
| Missing | Load the exact directory's saved session. Create one only after a clean lookup confirms absence and the editor is still safe. |
| Valid, nonempty | Restore the ordered active sessions through the existing lifecycle. Restore current and previous selection without adding the anchor as an extra member. |
| Valid, empty | Leave the editor alone. The user deliberately unloaded every session. |
| Unreadable, corrupt, incompatible, or wrong anchor | Report the problem. Do not create a replacement workspace or fall back to another record. |

Keep successful loads if another member fails. Report skipped members and use the existing selection fallback among successful loads. Never treat a failed restore as a first launch. If lookup or restore fails or membership is incomplete, protect the original record from exit writes for that run. Tell the user when workspace changes will not be remembered. Nonfatal observer warnings alone do not block publication.

## Configuration and API break

- Replace `smart_auto_load` and its `auto`, `current`, `all`, and `none` branches with `auto_resume = true` by default. `false` disables automatic workspace restore and publication. Reject the removed option with an actionable setup error; do not map old values.
- Remove mode arguments and global publication flags from the resume API and its callers. Pass a validated anchor to startup. Exit uses the workspace bound at startup, never the current directory at exit. Keep launch detection in the editor adapter.
- An unanchored launch stays unanchored, even after a manual `:Sess load`. Manual session operations and `auto_save` still work independently of workspace publication.
- Stop reading and writing the store's `resume.json`. Leave existing files untouched. Do not import global membership into the first directory opened. Existing saved sessions remain available.

## Storage and exit

Store one data-only record at `workspaces/<sha256(normalized-anchor)>.json` under the configured store. For example:

```json
{
  "version": 1,
  "anchor": "/home/user/project-1",
  "active_ids": ["project-1-id", "project-2-id"],
  "current_id": "project-2-id",
  "previous_id": "project-1-id"
}
```

Validate the store boundary, directory and record paths, record version, exact anchor match, and session IDs. Reuse the resume validator's ordering and selection rules: active IDs are unique, current belongs to the active set when present, and previous may refer to an inactive saved session. Resolve IDs through the catalog, never through paths supplied by the record.

On managed exit:

1. Apply ordinary snapshot save rules. A failed required save prevents workspace publication. `auto_save = false` skips the snapshot save, not the workspace write.
2. Publish only for a writable, anchored run that managed a session. Distinguish never managing a session from explicitly unloading the last one. The latter writes an empty active list.
3. Atomically replace only this anchor's record. Report failures and preserve the previous record. A failed workspace write cannot roll back snapshots already saved.

Different anchors never replace each other's records. For two instances using the same anchor, the last successful publication wins. Do not merge membership: a merge could resurrect deliberately unloaded sessions.

## Implementation order

1. **Specify the launch contract.** Add a headless, multi-launch regression for the opening example using an isolated store. Verify both bare and explicit directory launches, then open a member directly to prove it is not an alias.
2. **Scope storage.** Replace global resume reads and writes in `lua/sess/storage.lua` with anchor-keyed operations. Cover record validation, missing versus empty records, unsafe paths, and failed atomic replacement in `tests/cases/resume_storage.lua`.
3. **Bind the workspace.** Update `lua/sess/startup.lua`, `editor.lua`, and `autocmd.lua` to capture the launch target once. Keep the anchor and publication eligibility in runtime state, separate from current-session selection. Remove the old option and mode types from `api/opts.lua` and `types.lua`.
4. **Reuse lifecycle operations.** Update `lua/sess/api/resume.lua` and `lua/sess/lifecycle/resume.lua` to restore by anchor and gate exit writes. Preserve operation guards, hook ordering, committed results, and diagnostics. Remove obsolete global paths and replace mode-specific test expectations rather than maintaining two implementations.
5. **Document the break.** Update `README.md`, `doc/sessionizer.txt`, `GLOSSARY.md`, `docs/architecture.md`, and the changelog. Explain the new default, opt-out, shared snapshots, failure behavior, and fate of `resume.json`.

## Acceptance checks

- [ ] `nvim ~/project-1`, `cd ~/project-1 && nvim`, and `nvim .` from project-1 resolve to the same workspace. A child directory does not inherit it.
- [ ] Switching to project-2, changing working directories, or unloading project-1 never redirects the exit write. Reopening project-1 does not reinsert an unloaded member.
- [ ] A first launch reuses an existing exact-directory session or safely creates one. Unloading all sessions and reopening does not recreate it.
- [ ] File, stdin, native restart, multi-target, unsafe layout, and disabled launches neither restore nor publish workspaces, including after manual loads.
- [ ] A corrupt record, missing member, failed hook, failed required save, or failed write cannot silently replace good history with a reduced or empty set. Test nonfatal diagnostics separately.
- [ ] Two instances closing in either order preserve different anchors. Same-anchor writes follow the documented last-writer rule.
- [ ] A pre-existing global `resume.json` remains byte-for-byte unchanged and has no effect on startup. Removed configuration fails clearly.
- [ ] Run `sh tests/run.sh` through the project checks queue and `stylua --check` on changed Lua files. Review the diff for remaining global resume callers and stale documentation.

Named workspaces, manual rebinding, workspace management commands, project-root detection, and per-workspace copies of snapshots are out of scope.
