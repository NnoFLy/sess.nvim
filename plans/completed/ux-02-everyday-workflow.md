# UX phase 2: Make everyday navigation predictable

## Goal

A user who starts Neovim in project A and switches to B can tell which workspace will resume, what Enter will do and how to get back after a failed switch.

Use [phase 1](ux-01-trust-and-consistency.md) terminology for session state and partial outcomes.

## Implementation order

- [x] Add a read-only `:Sess status` command through `lua/sess/ui/command.lua` and its command adapter. Show the workspace anchor, current session, directory, active count and resume setting from existing state. Distinguish no anchor, an empty workspace and disabled auto-resume. Do not infer the anchor from the current directory or force Git, tmux or agent discovery.
- [x] Check command completion and the existing free-text search contract before reserving `status`. Document how to select a session named `status` with `:Sess load status`. Keep unknown words searchable. On a failed bare-name lookup, suggest an explicit relative path only when the matching directory exists. Never silently create or switch.
- [x] In the Telescope picker, show the mode and selected action: load, create, switch workspace, restore or open a worktree. Give empty results a mode-specific next step. Show known worktree removal restrictions before selection, but retain final Git and editor safety checks.
- [x] Preserve close-before-transition in `lua/telescope/_extensions/sess/actions.lua`. Capture mode, query and stable selection identity before closing. Offer to resume the search after a failed transition. Rebuild results, reselect only a matching identity and never replay the action. Do not reopen on normal cancellation or a committed operation with warnings.
- [x] Reduce duplicate switch notifications only when the destination is visibly identified. Preserve explicit save/create feedback, errors and diagnostics. Keep a useful confirmation for users without visible session UI.
- [x] In `lua/sess/ui/rows.lua`, `sidebar.lua` and `sidebar_help.lua`, preserve current-session identity, selection and attention before secondary paths or labels. Make similar names distinguishable at narrow widths. Show applicable actions in help without moving focus or adding global mappings.

## Acceptance checks

- [x] Launch in A, load B, change local directories, then explicitly switch workspace. Verify status follows the anchor, not the current directory. Repeat without auto-resume and without Telescope.
- [x] Fail a filtered load, remove the selected item, then resume. The query survives, no stale target runs and the editor keeps focus until the user requests the picker.
- [x] Check an empty store, a session and directory with the same name, spaces in paths, and an unavailable worktree. Completion and dispatch agree.
- [x] At 20, 25 and 40 columns, refresh agent and Git data while navigating. Selection, scroll position and expansion remain stable. Exercise both sidebar modes and text-only icons.
- [x] Extend listing, command, sidebar cursor and help tests. Document status and retry behavior in README and help. Run the queued suite and StyLua checks.

Next: [Agents and terminals](ux-03-agents-and-terminals.md).
