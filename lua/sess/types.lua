---@alias Sess.Version integer
---@alias Sess.Timestamp integer
---@alias Sess.SessionId string
---@alias Sess.Cwd string
---@alias Sess.log_level "debug" | "info" | "warn" | "error"
---@alias Sess.DBPath string

---@class Sess.SessionMetadata
---@field version Sess.Version
---@field name string
---@field cwd Sess.Cwd Absolute canonical project identity; snapshots retain the actual editor cwd scopes.
---@field created_at Sess.Timestamp
---@field last_used_at Sess.Timestamp
---@field pinned boolean

---@class Sess.Session
---@field id Sess.SessionId
---@field metadata Sess.SessionMetadata

---@class Sess.WorkspaceMembership
---@field version integer Currently 1.
---@field anchor string Normalized absolute launch directory.
---@field active_ids Sess.SessionId[] Recorded active order, not all saved sessions.
---@field current_id Sess.SessionId?
---@field previous_id Sess.SessionId? May refer to a saved, inactive session.

---@class Sess.WorkspaceRecord: Sess.WorkspaceMembership
---@field pinned boolean? Absent in older records (unpinned).
---@field created_at Sess.Timestamp? First publication, unknown for older records.
---@field last_used_at Sess.Timestamp? Most recent successful restore or first publication.

---@class Sess.ResumeResult
---@field restored_ids Sess.SessionId[] Committed restores in recorded order.
---@field current_id Sess.SessionId?

---@alias Sess.Mark string One lowercase ASCII letter or digit.

---@class Sess.MarkEntry
---@field mark Sess.Mark
---@field id Sess.SessionId Owner, including a missing or deleted session.
---@field session Sess.Session?
---@field stale boolean
---@field error string?

---@class Sess.SetMarkOpts: Sess.OperationOpts
---@field replace boolean? Explicit permission to replace an existing owner.

---@class Sess.MoveMarkOpts: Sess.OperationOpts
---@field replace boolean? Explicit permission to replace an existing destination.

---@class Sess.AgentTarget
---@field bufnr integer Valid at registration time; may disappear later.
---@field winid integer? Last known window containing bufnr.

---@class Sess.Agent
---@field id string Session-local stable identifier.
---@field name string Short display name.
---@field info string? Optional display information.
---@field status string? Optional status: idle, working, blocked, done, unknown, or integration-defined.
---@field target Sess.AgentTarget

---@class Sess.DeletedSession
---@field key string
---@field id Sess.SessionId
---@field metadata Sess.SessionMetadata
---@field deleted_at Sess.Timestamp
---@field identity integer[] Opaque identity for restoring this exact trash listing entry.

---@class Sess.Preview
---@field session Sess.Session
---@field snapshot_status "available"|"invalid"|"unavailable"
---@field snapshot_available boolean
---@field snapshot_error string?

---@class Sess.Operation
---@field operation "create"|"load"|"save"|"unload"|"delete"|"rename"|"pin"|"restore"|"mark"|"unmark"|"workspace"
---@field session Sess.Session? May be nil when clearing a stale mark or switching workspaces.
---@field anchor string? Destination anchor on workspace switches.
---@field previous_anchor string? Outgoing anchor after a workspace switch, if bound.
---@field complete boolean? Whether the destination was fully restored after a workspace switch.
---@field workspace Sess.WorkspaceRecord? After a successful workspace switch.
---@field mark Sess.Mark? Mark/unmark operations only.
---@field session_id Sess.SessionId? Mark owner, even when stale.
---@field previous_id Sess.SessionId? Previous owner on mark replacement.
---@field current Sess.Session? Current before a pre-hook, after a post-hook/event.

---@class Sess.Hooks
---@field before_transition fun(context: Sess.Operation)? May throw to prevent create/load/unload/restore/workspace/current-delete.
---@field after_operation fun(context: Sess.Operation)? Errors become diagnostics after success.

---@class Sess.OperationOpts
---@field hooks Sess.Hooks?

---@class Sess.UnloadBuffer
---@field buf integer
---@field name string
---@field modified boolean
---@field changedtick integer
---@field terminal boolean
---@field job integer? Live terminal job ID, if any.

---@class Sess.UnloadConfirmation
---@field kind "buffers"|"jobs"
---@field session Sess.Session
---@field buffers Sess.UnloadBuffer[] Only exclusive resources needing consent.

---Return save/discard for buffers, stop for jobs; anything else cancels.
---The optional second result supplies unnamed-buffer save paths.
---@class Sess.UnloadOpts: Sess.OperationOpts
---@field confirm? fun(request: Sess.UnloadConfirmation): string, table<integer, string>?

---@class Sess.CreateOpts: Sess.OperationOpts
---@field name string?
---@field cwd string? Internal catalog only; public create accepts cwd as its first argument.
---@field id Sess.SessionId?

---@class Sess.MarkKeymaps
---@field prefix string
---@field set_mark string
---@field edit_marks string

---@class Sess.MarkOptions
---@field enabled boolean
---@field keymaps Sess.MarkKeymaps

---@class Sess.MarkWindowKeymap
---@field open string
---@field load_prefix string
---@field delete string
---@field undo string
---@field change_mark string
---@field rename string

---@class Sess.MarkWindowOptions
---@field position string
---@field width integer
---@field height integer
---@field margin integer
---@field border string
---@field title string
---@field title_pos "left"|"center"|"right"
---@field win_options { cursorline: boolean, winblend: integer, winhighlight: string }
---@field keymap Sess.MarkWindowKeymap

---@class Sess.SidebarKeymaps
---@field accept string | false
---@field toggle_expansion string | false
---@field toggle_all string | false
---@field next_session string | false
---@field prev_session string | false
---@field refresh string | false
---@field refresh_alt string | false
---@field rename string | false
---@field unload string | false
---@field delete string | false
---@field set_mark string | false
---@field clear_mark string | false
---@field toggle_pin string | false
---@field copy_path string | false
---@field focus_agent string | false
---@field help string | false
---@field close string | false
---@field close_alt string | false
---@field accept_mouse string | false

---@class Sess.SidebarOptions
---@field enabled boolean
---@field position "left" | "right"
---@field width integer
---@field mode "agents" | "tabs"
---@field active_expand "all" | "current" | "none"
---@field cursor_follow? "tab" | "session" | "none"
---@field refresh_interval integer Milliseconds.
---@field keymaps Sess.SidebarKeymaps

---@class Sess.NotificationOptions
---@field enabled boolean
---@field done boolean
---@field blocked boolean
---@field refresh_interval integer Milliseconds.

---@class Sess.Opts
---@field paths string[]
---@field log_level Sess.log_level
---@field auto_resume boolean
---@field auto_save boolean
---@field exclude_filetypes string[]
---@field hooks Sess.Hooks
---@field integrations { git: { enabled: boolean }, tmux: { server_name: string?, history_limit: integer, restore_on_reboot: boolean, auto_close_commands: string[] } }
---@field store_path Sess.DBPath
---@field marks Sess.MarkOptions
---@field mark_window Sess.MarkWindowOptions
---@field tabline { enabled: boolean, show_agent_status: boolean }
---@field sidebar Sess.SidebarOptions
---@field notifications Sess.NotificationOptions
