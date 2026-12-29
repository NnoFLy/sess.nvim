---
status: accepted
---

# Tmux owns persistent terminals

[ADR 0002](0002-preserve-persistent-terminal-layout.md) supersedes this ADR's
terminal snapshot placement and reboot placement rules. Tmux ownership and
the other lifecycle decisions below still apply.

Persistent terminals must survive Neovim closing or crashing without restarting their commands. The tmux server selected by `integrations.tmux.server_name` owns these terminals and their association with stable Sess session IDs. The main tmux server is the default. Sess scopes terminal options and ownership checks to the sessions it creates. This separates workload lifetime from editor lifetime while preserving the options on existing tmux sessions.

Tmux is the source of truth for existing terminal identity, ownership, workload status, and retained output. Ownership is recorded in tmux during creation so discovery does not depend on a later session save. Snapshots omit terminal views and history buffers and collapse the affected splits and tabs while preserving ordinary editor content. Ordinary Neovim terminals retain their existing behavior. On Linux, Sess keeps a separate recovery record for managed terminals. That record describes how to replace a lost terminal after reboot; it does not override live tmux state.

If a persistent terminal is focused at save time, the snapshot records only its identity and tab number. After opening or recovering the terminal, Sess places and focuses its tab without restoring the terminal's split layout or scrollback.

## User behavior

- `:Sess term [command]` requires a current Sess session and creates a new terminal with a live view in its own tab while the workload runs. An omitted command uses the configured shell. Supplied text uses shell quoting, expansion, pipelines, and redirection. Creation honors the current window's effective cwd.
- Loading a session discovers its terminals from tmux and opens one terminal view in its own tab for each running terminal. Switching to an already-active session preserves existing views and adds tabs for newly discovered running terminals. `:Sess terms` lists only running persistent and built-in terminals, using Telescope when available. `:Sess terms all` includes other sessions and names each owner. In the current session, running persistent terminals offer Open, Open history, Stop, and Remove. Completed or missing panes are not listed.
- A terminal view uses a plain tmux attachment for live input and output. Open history captures the bounded output retained by tmux at that moment and renders it in a separate Neovim terminal buffer. The buffer preserves colors and text attributes and supports native search and yank. Reopen history to take a fresh capture. History buffers have no input channel to the workload.
- Several editors may attach to one terminal. The smallest attached view determines the shared process's terminal size. A confirmed stop affects every attached editor.
- Opt-in Bash functions are installed at shell startup. Tmux stores the last Sess attachment's editor socket on the pane so the functions can find it without restarting the shell or inheriting a stale `NVIM` variable. The shell can outlive that socket; reachability is checked by functions that need a live editor.
- When a command exits, each attached editor keeps its final output visible until the user dismisses the local view. When an ordinary interactive shell exits or is killed, tmux removes its dedicated session even without an attached editor. Explicit Stop, confirmed unload, commands, and agent-recovery panes retain their output and exit status until removed. Load skips missing terminals and reconnects to running workloads in their current directory.
- On Linux, a session load after verified reboot reopens eligible terminals in fresh tabs. Sess starts a shell in the saved directory or reopens the exact verified agent conversation. It does not rerun ordinary commands or restore scrollback or terminal layouts. A completion, explicit stop, or ambiguous identity blocks replacement.
- Built-in provider capture applies to both named agents launched as `:Sess term {command}` and agents started through the pane-local PATH in a new Sess shell. Same-boot tmux loss still requires explicit Resume in `:Sess terms recover`. No provider settings are installed or modified.
- Missing or unusable tmux produces a clear error for explicit terminal operations, without installation or nonpersistent fallback. Recovery failures are diagnostics on session load. Live processes and tmux history do not survive tmux or machine shutdown.

## Stop and deletion semantics

| Action | Persistent-terminal outcome |
| --- | --- |
| Hide a view, switch sessions, or close Neovim | Keep the process running. |
| Delete a terminal view or history buffer | Close the local buffer. Any attached client for that view detaches. The terminal, workload, and retained history in tmux survive. This applies to forced Ex commands and `nvim_buf_delete()`. |
| Stop a running terminal from `:Sess terms` | Confirm and persist intent before ending the workload. Retain the completed terminal, exit status, and history. |
| Remove a terminal from `:Sess terms` | Confirm and persist intent before removing the terminal and its retained history. Tell the user when removal will also end a running workload. |
| Unload a session | Offer Stop / Cancel; after confirmed stopping, retain completed terminals/history. |
| Delete a Sess session | Offer Stop / Cancel, persist deletion intent, and remove its terminals/history after confirmation. Warn that restoring the deleted Sess session cannot recover them. |

Obtain all required confirmations before destructive work. Cancellation preserves the session, views, and processes. Only an explicit Sess operation can authorize stopping a workload or removing a terminal. Failures after irreversible external effects must report partial progress.

## Evidence and implementation prerequisites

The [original feasibility probes](0001-feasibility.md) on Neovim 0.12.7 and `v0.13.0-dev-2257+gd6dda69f19` with tmux 3.8 showed that plain attachment leaves retained history in tmux. Forced `nvim_buf_delete()` could discard the buffer despite an attempted cancellation. Nested attachment, shared resizing, and retention after stopping a controlled workload worked. A separate history capture avoids a handoff between captured and live output. Sess can ask for confirmation before issuing a workload mutation, independently of Neovim's buffer events.

Before production implementation, verify styled, searchable and yankable history capture on supported stable Neovim. Verify that native buffer deletion leaves tmux state alone and that an explicit confirmed Stop retains terminal identity, status, and history for workloads beyond the controlled shell used in the original probe. The [implementation plan](../../PLAN.md) lists the reproduction and acceptance cases.

## Trust boundary

Tmux ownership metadata and targets, filesystem data, user command text, provider reports, and editor callbacks are fallible inputs. Sess validates the configured socket name, uses tmux's standard socket directory, and validates ownership against the store namespace before attachment or termination. Terminals from the previous private server remain on their original socket. Sess verifies that socket's ownership and directory permissions before using it. Sess keeps tmux control arguments separate from shell command text and executes user command text only on explicit creation.

The headless reporter verifies the tmux server, pane, and foreground provider
process before recording conversation identity. Recovery passes the recorded
reference to the provider's CLI as literal arguments. Before invoking tmux,
Sess rereads and validates the record, checks for duplicate claims, and
publishes the reservation under the catalog lock. A failed or ambiguous
launch leaves the reservation visible. Protect unrelated tmux objects and
preserve records after a failure.
