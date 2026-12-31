# Open Sess projects directly in native tmux clients

Draft · Design and implementation plan

## What the user sees

Start Claude, a shell and tests in `sess.nvim`. Open RootShell on the same tmux server. The picker shows `sess-nvim` and `agents` alongside unrelated user sessions. Open `sess-nvim` to see `sess.nvim · Claude`, `Shell` and `Tests`. Open `agents` to reach the same Claude process alongside agents from other projects. Neither route starts a second process.

Create a window or split on the phone, disconnect, then return to Neovim. The new workload is available through the existing terminal UI. The editor still has its own tabs, splits and focus. This works without a mobile command, a sync step or a running desktop editor.

Use native workspaces by default for persistent tmux terminals. Keep the configured server. No phone detection, app-specific protocol, web UI, dashboard, background daemon or second session database. Built-in Neovim terminals stay local.

## Scope and feasibility

Keep session persistence, editor layout, agent detection and UI in place. A focused rewrite of the tmux implementation is preferable to maintaining two ownership models. No migration or compatibility layer is required. Leave old sessions, live jobs and incompatible records untouched; report them rather than adopting, deleting or restarting them.

Today `lua/sess/terminal/tmux.lua` creates a dedicated session per terminal, checks for one window and one pane, attaches to the session and can remove a completed terminal with `kill-session`. Changing names or adding links alone would expose internal sessions. Relaxing those checks without replacing the destructive operations could kill an entire project.

**First prove independent attachment.** A normal tmux client follows its session's selected window. A link shares a whole window, including its name, splits and panes. It cannot project one pane into a different tab. Neither a hidden naming prefix nor temporary editor sessions meet the clean-picker requirement. These are constraints on the design, not details to defer until release.

## Phase 0 — Prove the design before changing ownership

Use an isolated tmux socket, disposable workloads and an unmodified tmux configuration. Record the tested tmux and client versions. Start with one project, two windows, an agent and shell sharing a split, and a second project with another agent.

| Probe | Required evidence |
| --- | --- |
| Independent Neovim views | Display two different panes concurrently in Neovim. Switch the phone's window and pane, type distinct test strings in each view, then reconnect. Each view keeps its intended output and input target. No extra sessions appear in `list-sessions`, even while attached. |
| Native agent collection | Link one single-pane agent window into `agents`. Then add a shell split and a second agent in that window. Record exactly what the phone sees and what happens when one agent exits. Never move a pane out of the user's layout to make the test pass. |
| External creation | With Neovim closed, distinguish a new window or split from a link, move, join or respawn. Check session-scoped tmux hooks and metadata, including whether they run in both project and aggregate contexts. Preserve user hooks and global options. |
| Sizing | Compare the current policy with window-local `window-size latest` using a wide desktop, narrow phone, rotation, keyboard changes, backgrounding and disconnect. Measure pane dimensions and whether the active device can read and type without manual resizing. Repeat in control mode. |
| Last window and retained output | Verify native exit, explicit stop, last-link removal and completed-pane visibility. Check that removing an aggregate link cannot remove the last surviving workload reference. |

Try stock tmux facilities first. If plain attachment follows the wrong window, evaluate only a bounded proof of pane-targeted control-mode I/O in `lua/sess/terminal/views.lua`. Test initial screen, live output, input, resize, reconnect and full-screen programs. A stream of future pane output alone is not a working terminal view.

**Decision gate:** ordinary links are suitable for single-pane agent windows, not a live-agent-only view of arbitrary mixed splits. If satisfying the agreed behavior requires a terminal proxy, a new renderer, extra visible sessions or restructuring user splits, stop and document the failing example and smallest trade-off. Do not silently drop split agents, expose unrelated panes as agents or start a broad rewrite. Resolve the trade-off before implementing the affected path.

## Native behavior decisions

### Identity and discovery

- One project workspace per Sess session with eligible terminals. Create it with the first terminal. Keep it across editor switches and exits. A retained result counts as content. Never create a placeholder shell to keep an empty workspace alive.
- `agents` is a derived collection of live agents across projects. Create it on first use and remove it when empty, provided nothing unmanaged remains. A finished turn is still live. An exited process is not. Never claim an existing user session named `agents`.
- Use the project display name without a prefix. Normalize unsupported characters (`sess.nvim` → `sess-nvim`), handle empty names and resolve collisions deterministically, for example `backend-sess` then a stable short suffix. Preserve the chosen name across reconnection. Match by verified identity, never by display name.
- Use the saved Sess ID for project ownership and the existing logical terminal ID for each workload. Bind them to the live tmux server, pane and process instance. A window is a presentation group, not a terminal ID. Enumerate linked panes once, regardless of how many workspaces reference them. Validate metadata and live identity again before mutations, including after respawn or server replacement.

### Names, ordering and external edits

- Share one compact naming policy with Neovim: manual label, detected agent, meaningful foreground program, directory basename away from the project root, then `Shell`. Use stable numeric suffixes for duplicates. Ignore brief foreground changes that would cause title flicker.
- Put project context first for agent windows, including manual names: `backend · Review`. Links share the name. A split window has one native title; preserve an explicit group name, otherwise use a stable representative pane. Keep individual pane labels in Sess.
- Start with Sess order, falling back to stable creation order. Group `agents` by Sess project order, then terminal order. Never reorder on activity. Preserve split membership and relative pane order; do not rebuild layouts to match a flat list.
- Respect native window reordering and explicit single-pane renames. Import unambiguous changes into existing Sess ordering and labels. Keep multi-pane renames at window scope. Do not treat program titles as manual edits or write aggregate ordering back to projects.
- Preserve an external workspace rename as its tmux name, without renaming the saved project. An explicit Sess rename updates the workspace after collision checks. Linking or moving an existing pane does not transfer project ownership. Preserve conflicting edits and report ambiguity rather than starting a rename loop.

### Creation and synchronization

- Use the project root as the default directory for native new windows when the client supplies none. Respect explicit client directories and native split behavior. Keep the existing effective-directory behavior for `:Sess term`.
- Automatically adopt genuinely new windows and panes created in a verified project workspace, including while Neovim is closed. Record creation provenance at the tmux event where possible; a later inventory alone cannot prove origin. Never infer ownership from a name, cwd or current membership. Leave ambiguous and aggregate-created workloads unmanaged.
- Reconcile on existing terminal lifecycle events, discovery and reconnect. Use scoped tmux events for changes that must occur without Neovim. Prove that launching and exiting an agent inside an existing shell updates `agents` while the editor is closed. If no reliable event exists, report that gap at the feasibility gate rather than adding a polling daemon.
- Reuse existing agent evidence. No new provider wrappers, settings, injected input or speculative status badges. Do not promise recovery for an externally launched process without the same verified evidence as a desktop launch.
- Make reconciliation repeatable across two editors. A failed link, rename or metadata update must not restart a command, discard output or roll back a live workload. Return diagnostics and retry only safe, verified presentation changes on later discovery.

### Interaction, completion and safety

- Native clients share the workload's input, output and PTY size, not Neovim's layout. Prefer `latest` only if the sizing probe confirms usable behavior. Scope changes to managed windows. Never detach another client to win focus or resize a user-owned session.
- Disconnect, hide, close Neovim and switch projects without stopping jobs. Preserve logical terminal slots in snapshots per ADR 0002. Keep phone navigation out of saved editor focus and layout.
- Retain eligible completed results in their project under existing retention rules. Show `✓` for exit zero, `✗` for failure or signal and `?` for unavailable status. Do not label a whole split window completed while another pane is live. Keep results inspectable without restarting commands. Remove exited agents from the aggregate, not from retained project history.
- Respect native kill and unlink semantics. A native kill can destroy a workload across all its links; Sess cannot intercept arbitrary external commands. Inspect surviving resources before reconciling. Never delete a saved Sess project because a tmux session disappeared.
- Preserve confirmation, stop-intent and recovery safeguards. No automatic replay after ambiguous external loss. Offer explicit agent recovery only with verified evidence and no known completion or stop. Keep verified reboot recovery distinct from same-boot loss.
- Sess operations target only the verified workload. Never use session-wide or window-wide deletion to remove an individual pane. Refuse ambiguous destructive operations. Preserve unrelated panes, external links, user hooks and unmanaged windows, including those left inside an otherwise empty workspace.

## Implementation sequence after the probes

1. **Replace dedicated-session assumptions.** Add isolated regression fixtures for linked windows, mixed splits, duplicate names, respawn and stale metadata. Update discovery, creation, guarded removal and stop checks together in `lua/sess/terminal/tmux.lua`, `inventory.lua`, `operations.lua` and `stop.lua` under the same directory. Exercise failures before exposing shared workspaces to existing destructive paths.
2. **Connect editor views.** Implement the proven attachment method in `views.lua`. Verify two editors, independent focus, history, input routing, snapshot restoration and disconnect. Keep Neovim UI adapters unaware of tmux topology.
3. **Maintain project workspaces.** Add naming, order, scoped creation tracking and reconciliation. Test native creation with Neovim closed, external edits, two reconcilers, partial failures and foreign resources. Confirm the picker contains no internal sessions.
4. **Maintain `agents` and retained results.** Apply the proven projection rules. Test agent launch, turn completion, process exit, mixed splits, duplicate links, project renames, explicit removal and the last surviving link. Check that the same agent never launches twice.
5. **Validate and document.** Run the queued `sh tests/run.sh` suite and `stylua --check` on changed Lua files. Update `README.md`, `doc/sessionizer.txt` and architecture documentation for ownership, external destructive actions, retained results, sizing, recovery limits and the break from the previous tmux layout. Document how to select the same tmux server without adding Sess commands.

## Manual acceptance

Use RootShell's native tmux mode and a plain SSH tmux client. Repeat with another native client where available. Record app versions, server selection, observed picker names and any differences in control mode. Verify the actual Orca product can open external tmux sessions before claiming support.

1. Open two desktop projects with agents, shells and a long-running command. Connect from the phone without running a Sess command. Only the two projects, `agents` and unrelated user sessions appear.
2. Switch projects, type in an agent, rotate the phone and disconnect. Desktop views keep their targets and layout. The agent receives the message once.
3. Close Neovim. Create a phone window and split, start an agent and inspect a failed command. Reopen Neovim. Each eligible workload appears once, with the original project and inspectable output.
4. Rename, reorder, unlink and kill disposable targets from the phone. Check that other workloads survive, no saved project disappears, and no terminated command restarts. Repeat with unrelated linked panes and a pre-existing user session named `agents`.
