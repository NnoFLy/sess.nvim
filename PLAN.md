# Choose what to restore from how Neovim starts

## Goal

Running `nvim` should resume the last active workspace. Running `nvim .` should open just that project. Opening a file should leave Neovim in control. A quick visit to another project must not replace the workspace that bare `nvim` will restore.

## Proposed default

Add `smart_auto_load = "auto"` and make it the default for `require("sess").setup()`. Resolve it once per Neovim instance. The last column applies only to this new mode.

| Invocation | Startup action | May replace `resume.json` on managed exit? |
| --- | --- | --- |
| `nvim` | Restore the last active set (`all`) | Yes |
| `nvim .`, `nvim ../app`, `nvim ~/projects/app` | Restore or safely create the exact directory's session (`current`) | No |
| `nvim file.lua`, `nvim new-file.lua` | Leave the file alone (`none`) | No |
| Multiple targets, stdin, explicit commands, native sessions or ambiguous arguments | Leave startup to Neovim (`none`) | No |

Keep explicitly configured `"all"`, `"current"` and `"none"` unchanged, including their existing startup guards and managed-exit behavior. In particular, explicit `"current"` still uses the working directory on an implicit launch. Users who want the old default can set it explicitly.

## What gets saved

Today, `lua/sess/lifecycle/resume.lua` writes `resume.json` on every managed exit. Separate the decision to save a session snapshot from the decision to write the global active set.

- **Session snapshots are shared.** Keep the existing catalog and one snapshot per saved session. Respect `auto_save`, excluded filetypes and required-save failures in every launch context.
- **The global active set belongs to bare launches in auto mode.** Keep the existing version-1 `resume.json` with ordered active IDs, current ID and optional previous ID. Directory and file launches must leave it untouched, even after the user manually creates, loads, switches or unloads sessions.
- **Ownership does not follow the current session.** A bare launch with no prior record can establish the first workspace through manual session use. An instance that never managed a session writes nothing. Unloading every session in a global instance intentionally records an empty set.

No new storage format, migration or per-directory resume files. Concurrent writers to the same snapshot and concurrent global instances retain the existing write rules.

## Acceptance scenario

1. Run `nvim`, activate `frontend` and `backend` in that order, select `backend` with `frontend` as the previous session, then exit.
2. From another directory, run `nvim ~/projects/dotfiles`. Work there, manually activate another session and exit. Verify that `resume.json` is byte-for-byte unchanged.
3. Run `nvim ~/projects/frontend`, change its window layout and exit with auto-save enabled. Verify that the snapshot changed but `resume.json` did not.
4. Open a file directly. Confirm no session loads. Manually load a session and exit. Verify that the global record still hasn't changed.
5. Run `nvim`. Expect only `frontend` and `backend`, in their original order, with `backend` current, `frontend` previous and the updated `frontend` layout available.

## Implementation sequence

### 1. Resolve the launch target

- [ ] Extend the argument handling in `lua/sess/startup.lua`. Return a startup action, an optional absolute directory and permission to update the global record. Keep command-line parsing out of the lifecycle layer.
- [ ] Distinguish option operands from targets, honor `--` and recognize exactly one existing directory. Treat a missing path as a possible new file. Never infer a project from a file's parent.
- [ ] Resolve relative paths against the launch directory before plugins can change the working directory. Reuse catalog path normalization. If the target cannot be established safely, skip restoration rather than substituting the current directory.
- [ ] Keep the existing stdin, typed-input, native-session, restart and managed-state checks. Recheck eligibility before deferred work. Repeated setup must not replay startup or grant a directory or file launch permission to publish the global record.

### 2. Restore the requested directory safely

- [ ] Pass the resolved directory through `lua/sess/autocmd.lua` and `lua/sess/api/resume.lua` into `lua/sess/lifecycle/resume.lua`. Use it for both lookup and creation without changing the working directory just to look up a session.
- [ ] Match the exact directory, not an ancestor. Create only on a clean catalog miss and a safe startup layout. Report corrupt or incompatible records without creating replacements.
- [ ] Test what Neovim and netrw open for a directory before changing the empty-startup check. Allow only a verified, untouched directory view for that target as a startup placeholder. If an explorer or another plugin has created state Sess cannot safely replace, leave it alone. Never force-close modified buffers, unrelated non-file buffers or terminal jobs.
- [ ] Reuse the existing `all` restore path for bare launches. A missing or intentionally empty record leaves the layout alone. Report corrupt records and skip unusable entries without falling back to the working directory.

### 3. Apply the exit policy

- [ ] Retain the launch decision for the exit adapter. Do not infer it from the final working directory, active count or a later `setup()` call.
- [ ] Run the existing managed-exit snapshot checks first. Gate only the call that publishes the global record. A required save failure must still reach the caller and leave the previous record intact.
- [ ] Cover both exit orders with a global instance and a directory instance sharing one store. Verify that a directory exit cannot create a missing global record or replace an existing one, including when `auto_save = false`.

### 4. Switch the default and document the change

- [ ] Update option validation, defaults and Lua types in `lua/sess/api/opts.lua` and `lua/sess/types.lua`. Keep explicit-mode regression tests distinct from tests of the new default.
- [ ] Update `README.md`, `doc/sessionizer.txt` and `docs/architecture.md`. Explain first launch, directory creation, shared snapshots, exit ownership and how to keep the old default. Flag the default change in release notes.

## Verification

Use isolated stores and real Neovim invocations for argument parsing and startup timing. Extend the existing cases under `tests/cases/`:

- `current_startup.lua`, `startup_preservation.lua`: relative and absolute directory targets from a different working directory, paths with spaces, `--`, missing files, multiple targets, stdin, commands, explorer views and user input before deferred restoration.
- `resume_startup.lua`, `resume_recovery.lua`, `native_restart.lua`: first launch, empty and corrupt records, partial restores, native restart and explicit-mode compatibility.
- `resume_exit.lua`, `resume_concurrent.lua`: the acceptance scenario, manual session use, repeated setup, unload-all, save failures and both exit orders.

Run `sh tests/run.sh` through the repository's heavy queue and `stylua --check` on the changed Lua files. Manually verify `nvim .` with the default directory browser and with a third-party explorer before claiming support for that explorer.
