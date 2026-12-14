# Session contexts

Sess.nvim manages independent editing contexts for projects and working directories. These terms distinguish saved contexts, contexts in use, and the context currently visible in the editor.

## Language

**Session**:
An editing context associated with a project or working directory, including the editor state needed to return to it.

**Saved session**:
A session retained for later use. Being saved does not mean the session is active.

**Active session**:
A session loaded into the running editor instance and available to switch to without unloading the other active sessions.
_Avoid_: Loaded session

**Current session**:
The active session whose editing context is currently visible. Other sessions may remain active while it is current.
_Avoid_: Current project

**Session snapshot**:
The saved editor state of one session. It does not promise to preserve live processes or every runtime object.

**Persistent terminal**:
A terminal owned by one session whose live process can continue running after the editor instance closes. Persistence does not imply restarting a process that has exited or surviving a computer reboot.

**Terminal view**:
An editor buffer through which a persistent terminal is displayed and controlled. One persistent terminal may have views in multiple editor instances.

**Agent conversation reference**:
An identifier reported by a provider and used by its CLI to reopen the conversation. Pi's reference includes the session file path and the ID in its header.

**Agent conversation recovery**:
Reopening the last reported conversation in a replacement pane after confirming tmux and the old workload are gone. Recovery starts through Resume in `:Sess terms recover` or automatically, if enabled, when the owning session loads after a verified reboot.

**Workspace**:
The remembered active sessions, their order, and the current and previous selections for one anchor in one session store. A workspace shares the saved session catalog and snapshots with other workspaces; it does not contain editor state itself.

**Anchor**:
The normalized directory that identifies a workspace. Launching in a directory or explicitly switching workspaces can select an anchor; changing directories or loading individual sessions does not.
_Avoid_: All saved sessions, whole-editor snapshot
