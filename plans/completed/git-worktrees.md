# Git worktrees in Sess

## Goal

Open `:Sess wt:`, type a branch name, and press `<Enter>` to start working. Sess opens the existing worktree or offers to create what is missing. Switching back restores the previous editing context without checking out another branch in place.

Scope discovery to the current repository, including its main and linked worktrees. Each worktree root is a directory session **in the current workspace**, not a workspace of its own. Git owns branches and worktree registrations. Sess owns editing state. Do not persist a second worktree registry or key sessions by branch name.

Support discovery, creation, opening, and safe removal. Leave fetching, merging, rebasing, branch deletion, force removal, and pruning to Git.

## Picker

Add `wt:` (Worktrees) to the unified Telescope picker. Support `:Sess wt:`, `:Sess wt:feat/auth`, and switching contexts in place. Resolve the repository from the current session directory, falling back to the invoking editor's working directory when there is no session. Capture that location before opening the UI. Never search unrelated saved projects.

```text
Worktrees                                      sess.nvim
wt: feat/auth
  > ◉ feat/authentication     active · π working
    ○ feat/auth-middleware    local
    ↓ origin/feat/auth-ui     remote
    + Create feat/auth
```

Show the current worktree first, then other active worktrees, remaining worktrees, available local branches, and remote-only branches. Show each worktree once, including detached worktrees identified by path and short commit ID. Don't repeat a checked-out branch as an available local branch. Keep remote names visible when multiple remotes offer the same branch.

Search branch names and paths. Preview the selected path, branch or detached commit, and available session and agent information. For creation, show the proposed path and starting ref instead. Browsing, previewing, refreshing, and cancelling must not change Git, session, or editor state.

| Key | Action |
| --- | --- |
| `<CR>` | Act on the selected row |
| `<C-n>` / `<C-p>` | Next / previous result, never creation |
| `<C-d>` | Request removal of the selected existing worktree |
| `<C-r>` | Refresh discovery without losing the query |
| `<Tab>` / `<S-Tab>` | Cycle contexts with the existing query |
| `?` | Show context actions and filters |

Keep the picker's existing clear-query and empty-backspace behavior. No dedicated creation shortcut.

## Enter opens or creates

| Selected row | Action |
| --- | --- |
| Existing worktree | Focus, restore, or create the session for its root through the existing directory-load path. Never reset an already current session. |
| Available local branch | Confirm the destination, create a worktree for that branch, then open it. |
| Remote-only branch | Confirm the remote ref, local tracking branch, and destination, then create and open. |
| `+ Create {name}` | Confirm the new branch, starting ref, and destination, then create and open. |

The selected row, not the raw prompt, determines what `<Enter>` does. Append a virtual creation row only for a nonempty, valid new branch name without an exact match, including remote candidates. Exclude filter expressions, invalid names, and incomplete or failed discovery. Keep the row last even after fuzzy sorting. Select it by default only when it is the sole result. For example, `feat/auth` can still be created when `feat/authentication` matches. An empty result list by itself never authorizes creation.

Existing worktrees open immediately. For Git changes, show an editable confirmation before writing anything. Cancelling leaves the user in the picker. Revalidate the selected ref, worktree registration, and destination immediately before creation. If another process changed them, refresh and ask for a new selection rather than silently changing the action.

## Commands without Telescope

The native no-argument chooser below is a follow-up, not part of the shipped
feature. `:Sess worktree` opens the Telescope picker; without Telescope, pass
an exact target to `:Sess worktree {branch}`. Removal still has a native chooser.

| Command | Behavior |
| --- | --- |
| `:Sess worktree` | Native chooser for this repository, including a way to enter a new branch name. |
| `:Sess worktree {branch}` | Resolve an exact target and follow the same open-or-create flow. No fuzzy selection. |
| `:Sess worktree remove` | Choose an existing worktree and request removal. |

Complete subcommands and existing targets. Ask the user to disambiguate multiple matching remote refs or worktrees. Never guess a remote or create a branch to work around an ambiguous target. Reserve the exact `remove` subcommand; a branch named `remove` remains selectable in `wt:` and the native chooser.

## Safety and failure cases

- Run Git with argument arrays and an explicit repository directory. Use machine-readable, NUL-delimited worktree records and full ref names. Validate branch names with Git and reject option-like or shorthand inputs that would change their meaning.
- Validate generated and edited destinations. Reject collisions, path escapes from the configured root for generated names, and overlapping worktrees. Never overwrite or adopt an unrelated directory. Missing or stale registrations are diagnostics, not permission to recreate or prune them.
- Missing Git, a non-repository directory, or failed discovery should explain why worktrees are unavailable without breaking other picker contexts. Use locally known refs only. Don't run Git on every keystroke. Ignore stale asynchronous results after a refresh, context change, or picker close.
- If Git fails, report the error and refresh actual state before offering another action. If creation succeeds but session loading fails, report both outcomes and the created path. Leave the worktree and branch intact so the user can retry opening them.
- Reuse session transition guards, hooks, and diagnostics. Do not bypass a failed before-transition hook or undo a committed transition because an observer failed.
- Removal is a separate, explicitly confirmed operation with Cancel selected by default. Refuse the main, current, locked, dirty, or unsafe worktree. Check untracked files, live buffers, active sessions, terminals, and agents, including resources outside the root session that use the directory. If safety cannot be established, stop. Ask the user to resolve blockers rather than unloading sessions or stopping jobs automatically.
- Recheck the target before invoking normal, non-forced Git worktree removal. Preserve the branch and saved session. Explain that the snapshot remains even though its directory is gone. Never couple session deletion to filesystem removal.

## Proposed defaults to settle before implementation

- **Destination:** `../{repo}.worktrees/{branch}` relative to the main worktree, preserving branch path components. Discover existing worktrees regardless of their location.
- **Starting ref:** use the repository default branch when known locally; otherwise ask. Always show the resolved ref before creating a branch.
- **Remote visibility:** show remote-only branches by default. Decide whether large repositories need an opt-in filter.
- **Secondary UI:** keep sidebar ordering unchanged. Consider derived branch labels in Sessions and the sidebar after the picker works. Preserve custom names. Repository grouping and project setup hooks are not required for the initial feature.

## Implementation sequence

1. Add isolated Git fixtures and read-only discovery. Join worktree roots to existing directory sessions. Cover linked roots, detached HEAD, remote refs, and stale records.
2. Add shared target resolution and opening. Wire the native chooser, direct command, `wt:` context, completion, preview, and help to the same behavior.
3. Add the virtual creation row, editable confirmation, and creation flows. Test partial failures and retrying an open without creating a second worktree.
4. Add guarded removal and refresh. Document commands and configuration in `README.md`, behavior and diagnostics in `doc/sessionizer.txt`, and Git versus session ownership in the architecture documentation.

## Acceptance checks

- From a linked worktree, discover the same repository's main and sibling worktrees, never another repository's sessions. Switching keeps the workspace, unsaved edits, and running jobs intact.
- Verify exact matches, fuzzy matches plus a creation row, no matches, invalid input, ambiguous remotes, and failed discovery. `<C-n>` and `<C-p>` only move selection. `<Enter>` acts on the highlighted row.
- Test all creation paths in temporary repositories with spaces in paths and slashes in branch names. Verify cancellation, destination collisions, stale selection, Git failure, and a session hook veto after successful creation.
- Verify removal refuses unsafe targets and preserves branches, snapshots, unrelated directories, and live editor state. Confirm a clean, inactive linked worktree can be removed.
- Exercise exact-target and removal commands without Telescope and existing picker contexts without Git. Run `sh tests/run.sh` and `stylua --check` on changed Lua files when implementing.
