---
status: accepted
---

# Tmux owns persistent terminals

Persistent terminals must survive Neovim closing or crashing without restarting their commands. An isolated, Sess-managed tmux server owns these terminals and their association with stable Sess session IDs. It does not load user tmux configuration or expose tmux status bars and prefix bindings. This separates workload lifetime from editor lifetime without changing the user's existing tmux sessions.

Tmux is the source of truth for terminal identity, ownership, workload status, and retained output. Ownership is recorded in tmux during creation so discovery does not depend on a later session save. Sess stores no persistent-terminal identities, commands, history, or layout references in snapshots or a separate terminal registry. Snapshots omit terminal views and history buffers and collapse the affected splits and tabs while preserving ordinary editor content. Ordinary Neovim terminals retain their existing behavior.

## User behavior

- `:Sess term [command]` requires a current Sess session and always creates a new terminal in a new tab. There is no placement setting. An omitted command uses the configured shell; supplied text uses shell quoting, expansion, pipelines, and redirection. Creation honors the current window's effective cwd.
- Loading a session discovers its terminals from tmux and opens one terminal view in its own tab for each terminal. Switching to an already-active session preserves existing views and adds tabs only for newly discovered terminals. `:Sess terms` lists the current session's terminals and offers Open, Open history, Stop, and Remove without requiring Telescope.
- A terminal view uses a plain tmux attachment for live input and output. Open history captures the bounded output retained by tmux at that moment and renders it in a separate Neovim terminal buffer. The buffer preserves colors and text attributes and supports native search and yank. Reopen history to take a fresh capture. History buffers have no input channel to the workload.
- Several editors may attach to one terminal. The smallest attached view determines the shared process's terminal size. A confirmed stop affects every attached editor.
- Completed terminals retain their output and exit status until removed. Missing terminals are skipped with diagnostics, never replaced with unavailable placeholders or restarted. Reconnection does not reset a running shell's cwd.
- Missing or unusable tmux produces a clear error for explicit terminal operations, without installation or nonpersistent fallback. Other Sess functionality remains usable. Persistence does not promise survival after tmux stops or the computer reboots.

## Stop and deletion semantics

| Action | Persistent-terminal outcome |
| --- | --- |
| Hide a view, switch sessions, or close Neovim | Keep the process running. |
| Delete a terminal view or history buffer | Close the local buffer. Any attached client for that view detaches. The terminal, workload, and retained history in tmux survive. This applies to forced Ex commands and `nvim_buf_delete()`. |
| Stop a running terminal from `:Sess terms` | Confirm before ending the workload. Retain the completed terminal, exit status, and history. |
| Remove a terminal from `:Sess terms` | Confirm before removing the terminal and its retained history. Tell the user when removal will also end a running workload. |
| Unload a session | Offer Stop / Cancel; after confirmed stopping, retain completed terminals/history. |
| Delete a Sess session | Offer Stop / Cancel and remove its terminals/history after confirmation. Warn that restoring the deleted Sess session cannot recover them. |

Obtain all required confirmations before destructive work. Cancellation preserves the session, views, and processes. Only an explicit Sess operation can authorize stopping a workload or removing a terminal. Failures after irreversible external effects must report partial progress.

## Evidence and implementation prerequisites

The [original feasibility probes](0001-feasibility.md) on Neovim 0.12.7 and `v0.13.0-dev-2257+gd6dda69f19` with tmux 3.8 showed that plain attachment leaves retained history in tmux. Forced `nvim_buf_delete()` could discard the buffer despite an attempted cancellation. Nested attachment, shared resizing, and retention after stopping a controlled workload worked. A separate history capture avoids a handoff between captured and live output. Sess can ask for confirmation before issuing a workload mutation, independently of Neovim's buffer events.

Before production implementation, verify styled, searchable and yankable history capture on supported stable Neovim. Verify that native buffer deletion leaves tmux state alone and that an explicit confirmed Stop retains terminal identity, status, and history for workloads beyond the controlled shell used in the original probe. The [implementation plan](../../PLAN.md) lists the reproduction and acceptance cases.

## Trust boundary

Tmux ownership metadata and targets, filesystem data, user command text, and editor callbacks are fallible inputs. An implementation must validate terminal ownership before attachment or termination, use a private managed socket, and keep tmux control arguments separate from shell command text. Execute the user command only on explicit creation, never by replaying saved metadata or guessing a replacement target. Protect unrelated tmux objects and never silently delete or repair records after a failure.
