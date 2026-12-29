---
status: accepted
---

# Preserve persistent terminal layout in session snapshots

A session snapshot records the logical IDs of persistent terminals in their
tabs and splits instead of dropping those windows and remembering only the
focused terminal. After the editor layout is restored, Sess attaches each
matching running terminal to its saved slots; unavailable targets keep their
slots empty. This preserves the editor layout without making the snapshot
responsible for launching a workload, owning a tmux pane, or storing output.

This supersedes the placement rules in
[ADR 0001](0001-tmux-owns-persistent-terminals.md). Tmux still owns terminal
identity, liveness and history. Reboot recovery still uses its separate
recovery records: a replacement with a matching logical ID reuses the saved
slots. Standalone history windows retain their space, not their contents.
