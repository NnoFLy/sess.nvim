# Architecture

## Problem

Sess.nvim manages multiple Neovim editing contexts. A session combines a project or working directory with the editor state needed to return to it later. Switching must not lose unsaved buffers, terminal jobs, window state, or session metadata.

Operations coordinate three kinds of state:

1. **Persistent state**: metadata and editor snapshots on disk.
2. **Runtime state**: active sessions, the current and previous sessions, and captured views.
3. **Live editor state**: buffers, windows, tabpages, jobs, cursor positions, and working directories.

They must keep these states consistent while handling filesystem failures, corrupt data, user callbacks, and Neovim errors.

## Boundaries

```text
User commands / Telescope / Lua API
                |
                v
        Session lifecycle
          /      |      \
         v       v       v
      Catalog  Runtime  Editor
         |      state      |
         v        |        v
       Storage <- views <- paths/callbacks
          ^
          marks registry

Read-only application queries such as `api.active.snapshot()` compose runtime
state, marks, detected agents, and diagnostics. The picker-independent
`lua/sess/ui/rows.lua` model converts those queries into stable semantic rows
before adapters format them for Telescope or other pickers.
```

### Public entry points

Consumers use the setup function, Lua API, user commands, User events, and optional Telescope integration. These entry points should delegate session operations rather than reimplement them.

### Session catalog

The catalog owns session records and metadata operations such as discovery, lookup, creation, renaming, pinning, deletion, restoration, and persistent mark lookup. It validates names, IDs, paths, uniqueness, metadata, and mark registry entries before lifecycle code changes editor state. Mark syntax/value validation lives in domain-neutral `sess.mark`; storage only validates and persists the registry, lifecycle marks owns assignment/replacement semantics, and UI owns prefix parsing, confirmation, and notifications. Marks are independent of snapshots and agent runtime state.

### Lifecycle layers

The lifecycle API is a thin facade over focused modules under `lua/sess/lifecycle/`:

- `target` resolves caller input through the catalog and never trusts caller metadata;
- `observer` runs pre-transition hooks and publishes post-operation hooks/events. Hook callbacks are resolved by the public API and passed in an operation context;
- `operation_scope` owns the transition guard and exception/result boundary;
- `editor_rollback` captures, protects, and restores reversible editor state;
- `commit` applies runtime activation after persistence and editor changes succeed;
- `transaction` is only a compatibility facade for those focused modules;
- `save` captures the live view, projects its durable layout, and coordinates atomic snapshot replacement, usage metadata, outgoing saves, and diagnostics;
- `resume` owns startup current/all orchestration and normal-exit publication, using ordinary `create`, `load`, and `save` operations under one scope. `api.resume` resolves setup/configuration/hooks for public calls; `startup` owns launch-intent/session eligibility, a temporary typed-input cancellation listener, and deferred revalidation; `autocmd` delegates and reports. Programmatic buffer/layout/cwd activity does not veto active-set replay or loading a saved explicit `current` match. The lifecycle protects unmanaged startup buffers/jobs across those resume operations; ordinary hide leaves them unlisted and manually recoverable with `:ls!` / `:buffer N`, outside outgoing views and snapshots unless explicitly displayed later. No unnamed context or startup snapshot is created. Current mode applies the editor adapter's stricter empty-state check only to unmatched creation. All-mode preflight skips unusable catalog/cwd/snapshot entries, then ordinary loads revalidate each survivor. A failed transition stops with partial committed progress and diagnostics; after-observer warnings remain nonfatal.
- `create`, `load`, `unload`, `mutations`, and `marks` own operation-specific catalog/editor/runtime mutations. They receive an operation context and never import the public options API. Mark operations only update the registry and publish observers; loading a mark delegates to `load`.

Operation modules follow this ordering:

1. Validate and resolve the target.
2. Run the pre-transition hook.
3. Revalidate after hooks and outgoing observers when needed.
4. Save outgoing state when needed.
5. Change or capture editor state.
6. Persist metadata or snapshots.
7. Commit runtime state.
8. Run post-operation hooks and emit events.
9. Return errors and diagnostics separately.

The guard remains held through post-operation observers. Rollback restores reversible editor state; it cannot undo user callbacks or revive stopped jobs. A failed operation reports its initiating error first, followed by any rollback errors and cleanup diagnostics.

Workspace replay and ordinary loads share target readiness checks. They always
validate the saved snapshot for a candidate and check disk restore prerequisites
when there is no live view. Ordinary loads revalidate after the before hook
and after outgoing save observers; replay preflight is not a substitute for
those checks. Replay reports and skips an unusable previous selection without
changing the saved record.

Current-session unload and delete commit removal, clear the previous selection,
and use the load lifecycle to restore that session before publishing removal
events. If restoration fails, the removal result carries the load diagnostic.
Runtime state records the explicit clear for the life of the instance until a
transition establishes a new previous selection.

### Runtime state

Runtime state is the in-memory source of truth for the current and previous sessions, ordered active sessions, and per-session views. It remembers whether this instance has ever managed a session, independently of current membership. Resume selection is a defensive data-only projection; an exact-permutation helper restores recorded active order after loading the visible selection last (including partial progress). It also owns process-local agent records and focused-agent IDs keyed by canonical session ID. Reads and writes should use defensive copies so callers cannot mutate internal state accidentally. Runtime agent records do not enter session metadata or layout snapshots.
The sidebar reads detached tab summaries for inactive sessions, using the
same saved-window selection as the editor. It reads the current tab layout
from Neovim rather than from runtime state.

### Editor adapter

The editor adapter owns the editing layout. `sidebar_window(tab?)` (default:
current tab) and `is_sidebar_window(win)` verify sidebar view ownership.
Captures exclude all owned sidebar views, UI2 and transient UI from the layout
and buffer listing. A capture holds live buffer IDs, ordered tabs, editing
focus, per-window views and cwd scopes, and sibling proportions in the pruned
split tree. Restore reuses the host tab for the
incoming selected tab and replaces its editing windows around its existing
sidebar view. It reconstructs the other tabs in saved order and prepares
sidebar views in them before placing their editing windows. Loads check that
each incoming split tree fits before replacing editing windows. The editor
supplies the available space for each tab; the sidebar supplies the width
policy. Construction uses those per-tab widths rather than reapplying the
preferred width. A logically open sidebar may have panes only in inactive
tabs. Rollback uses the same restore path and reports captured buffers it
cannot recover. Buffer
protection covers wipe-on-hide buffers, including those created by callbacks
during teardown.

`snapshot.lua` projects that capture to versioned `session.json`: portable
buffer references and layout data, without runtime handles, unsaved text or
executable commands. Storage reads and validates the whole record through the
trusted filesystem boundary and writes with a unique, fsynced sibling temporary
file and atomic rename. It rejects legacy-only records and mixed-format
directories. Create writes the initial snapshot before publishing metadata
under the creation lock; failure cleanup can only remove an empty directory.
Load prefers a live view. Otherwise it materializes the snapshot already
validated before editor mutation. Each validation still reads the snapshot
safely from disk. Within one load, storage can reuse the parsed record only if
the target, file identity, and freshly read bytes all match. Restore availability
is checked separately. Storage does not carry parsed records across transitions
or use them for snapshot replacement. The editor applies
either view without resolving a session ID or reopening the snapshot file.

Input cancellation trusts Neovim's `vim.on_key` typed argument: non-typed plugin
feedkeys do not cancel, but APIs that inject typed input are indistinguishable
from user input.

### Persistent terminals

Tmux owns each live persistent terminal and its retained output. `terminal/tmux.lua`
uses the tmux socket name selected by `integrations.tmux.server_name`, defaulting to
`default`.
It starts tmux on explicit creation and applies options to the new tmux session
and window. Each terminal occupies one tmux session, one window, and one pane.
The tmux session name includes a version, a hash of the canonical store path,
a random creation nonce, and the Sess session ID. Discovery filters by store
on the selected server and reports malformed records in that namespace. It
also checks the store's original private socket for terminals created by older
versions. Targeted
operations verify the nonce, owner, server, window and pane identity. Attachment,
capture, and removal also check the target in the tmux command queue. The fixed
launcher passes shell arguments and command text as data and hands the text to
the configured shell only during explicit creation.

`terminal/views.lua` owns the process-local association between terminal identities
and Neovim buffers. A live buffer's job attaches to tmux. While the client is
attached, the view checks for completion asynchronously using the same pane
identity checks as other targeted operations. A completed view keeps its final
screen until dismissed with a key in Terminal mode. A history buffer replays
one bounded, styled capture to a local terminal channel. In-place scrollback
temporarily displays that capture in the live window while keeping its tmux
client attached. It replays the same capture on window-width changes and
verifies or reconnects the client before resuming input. Agent discovery and
focus resolve the scrollback buffer to that live client. Only the live client
participates in tmux sizing.

Terminal layout reconciliation and snapshot rollback share a pristine-buffer
check, not ownership or deletion policy. A failure to remove an unused
placeholder after attachment is a cleanup diagnostic; the live attachment
stays in place.
Live captures keep managed buffers. Disk snapshots store a logical terminal ID
for a view owned by the session, not a job handle, title or launcher command.
After commit, reconciliation attaches the matching running tmux terminal to its
restored editing slots, sharing one live buffer. Missing targets leave empty
slots and add diagnostics. A standalone history view retains only its slot.
Ordinary Neovim terminal buffers remain live across warm switches, but cannot
be restarted from a snapshot. See
[ADR 0002](adr/0002-preserve-persistent-terminal-layout.md).

`terminal/operations.lua` shares the lifecycle mutation guard and the storage
creation lock. It checks catalog ownership under the lock before terminal
creation. Session deletion holds that lock from final discovery through trash
publication. Confirmation occurs before taking the lock, so the final action
validates the confirmed identities and rejects newly discovered targets. An
attach failure after creation returns the terminal identity for reopening.
The UI never owns the tmux lifecycle.

`terminal/inventory.lua` builds rows on demand. It joins store-scoped tmux
metadata to verified saved session owners and finds running built-in jobs in
the current layout or an in-memory session view. It excludes managed tmux
client and history buffers from the built-in results. The default is live
only; `completed = true` includes verified retained persistent records, and
`session = target` narrows discovery to one catalog owner. Incomplete discovery
emits diagnostics alongside usable results. The inventory reads no pane
output and keeps no terminal registry. Recovery records are queried separately.

`ui/workload_status.lua` formats reported exit status or signal without
inventing a result when neither was reported. Workload, view, and agent state
are independent. `ui/terminal.lua` describes action eligibility from the
listed snapshot and shares action labels and confirmations across UI adapters.
Inspect revalidates the entry and formats metadata without capturing output.

Listed entries preserve proof of the owner's session incarnation and pane
identity (or built-in buffer and job). Operations recheck the selected
workload's state and PID, including after confirmation under the creation
lock. These checks do not prove exact workload identity for standalone
Remove: tmux can omit a dead pane's PID, and same-pane, same-second
replacements can report identical results. When exact identity cannot be
proved, Remove fails before confirmation or Stop. Separately confirmed
whole-session deletion and terminal cleanup are unchanged. A stale
selection must be refreshed, not redirected by name or
converted into a different action. Opening a live target in another session
uses the normal load path and revalidates afterward. Browsing live output and
opening completed history capture and recheck the original target before
showing a standalone read-only snapshot; neither loads the owner, attaches a
client, nor starts a job. Capture failure does not invalidate a known result.

`terminal/stop.lua` validates the pane process against its tmux parent and OS
process-session ID. On Linux, process descriptors pin signal targets across PID
reuse. Stop opens descriptors for the other members while the pane leader
still establishes ownership. It signals the leader first so a supervising
shell cannot restart a child in response to its termination. It then signals
the verified members and checks for survivors. A late fork whose ownership
cannot be verified produces an error. Tmux retains the pane, status, and
history.
Stop fails when ownership or pidfd support cannot be established. Normal exits
and local view cleanup use the tmux client's lifetime independently of the
workload.

### Persistent terminal recovery

On Linux, `terminal/agent_resume.lua` owns the reboot recovery ledger,
separate from the editor snapshot and live tmux inventory. It records the
logical terminal ID, host and boot, Sess session identity, physical launch
nonce, working directory, and optional foreground program name. It does not
record output, command text, arguments, or conversation references.
Sess reserves an identity before launch and confirms it only after tmux
reports a running pane. Storage places the session incarnation token in the
session directory; it survives device-number changes and trash restoration,
but not recreation. The view poll probes the foreground process and
checkpoints changes under the catalog lock. On clean editor exit, Sess
marks ledger entries that no longer match running panes, even if no editor
snapshot is published. Partial inventory checks do not replace the last
verified state. A tmux pane-exit hook retires normally completed
terminals even without an editor. Stop and session deletion persist
intent before touching tmux.

On session activation, Sess looks for eligible records from a prior boot on
the same host. Under the catalog lock, it reuses a surviving pane or reserves a
replacement. The shared agent registry maps verified foreground IDs to
launcher basenames. Recovery resolves those names using the current
configuration and PATH, then launches without arguments. The tmux launcher
can fall back to the configured shell in the same pane. Sess does not retry
an uncertain tmux launch. Older records with matching device and inode can
be upgraded on verified use. When only the device changed, the terminal
operation requires explicit confirmation and revalidates the candidates
before adoption. Legacy conversation records are left untouched. Recovery
errors appear as diagnostics without failing the session load.

With `auto_save` enabled, `lifecycle/save.lua` coalesces layout checkpoints
for sessions with terminal slots. The terminal view adapter uses the
logical ID in the existing snapshot format to attach a surviving or
replacement pane without changing the saved window selection.

### Runtime agents

The agent API validates registrations and delegates focus to the editor adapter.
`agent/process_probe.lua` identifies commands from process and job trees.
`agent/terminal_probe.lua` reads terminal jobs, names, and output.
`agent/status.lua` classifies output, and `agent/discovery.lua` combines probes
with runtime views for best-effort discovery in live terminal buffers.

The classifier uses recent visible output. Codex title hints have lower
confidence than visible controls, activity, and a recognized composer. Only
screen-observed work followed by a new ready screen can infer a completion.
For Pi and Codex, the classifier reports whether the composer is visible.
Discovery retains that evidence across approval overlays: activity can
disappear without the work ending. Title hints don't establish a completion
baseline.

`agent/program_status.lua` listens for direct terminal OSC 7501 requests
independently of UI visibility. Linux foreground process checks bind reports
to the PTY job, recognized reporter, and process PID and start time.
Discovery prefers that verified foreground identity over other agents in
the process tree. The receiver validates bounded payloads and stores status,
record identity, and fixed diagnostic text, never raw report content. A
capability query receives a fixed reply on the originating PTY. The receiver
publishes coalesced changes through the Sidebar's existing refresh path.

Discovery applies manual and fresh integration precedence, then native
status and screen fallback. A visible high-confidence blocker can override
a non-blocking native or lifecycle status. Run replacement, source changes,
and root clears reset transition history. The sidebar, tabline, pickers,
and notification poller consume the same status decision as the explanation
API. `ui/agent_status.lua` translates existing snapshots into display labels,
status parts, and session counts without probing or mutating state. The sidebar
and Telescope own row layout, selection, and snapshot refresh; filtering keeps
canonical status values separate from the display labels. Inspect actions and
`:Sess agent-info` request `api.agent.explain()` explicitly and pass the result
to the shared details formatter. That formatter selects safe fields rather than
printing raw evidence or diagnostics. The command uses the remembered focus
for the current session without focusing or acknowledging the agent.

`agent/attention.lua` tracks seen state and transition time for verified
runs in memory. Discovery projects the run key and transition token into
agent snapshots; a new view does not create another occurrence. Passive
focus marks completion seen and dismisses only screen-derived completion.
The guarded live acknowledgement API checks the selected transition before
explicitly dismissing a completion. Refresh and observers run after commit;
a failure there is reported separately rather than rolling back the dismissal.

`ui/attention.lua` orders and deduplicates eligible snapshot entries without
probing terminals. Commands, the sidebar and Telescope use its action names
and availability; the agent API, not the snapshot check, is the authority for
live identity and transition validity. Cycling requires the selected event to
remain eligible, while ordinary Focus only guards the workload. The shared
`ui/attention_clock.lua` repaints visible elapsed labels without polling,
resorting, or notifying.

Discovery only reads runtime state. Focus is limited to the current session.
Unload and delete remove registered agent records after editor, storage, and
runtime changes commit and before observers run. Failed or cancelled operations
preserve the records.

Persistent terminal views expose their live pane records to agent discovery
from the same read-only tmux check that watches for completion. Ordinary jobs
enter detection at the Neovim job PID. When the process probe encounters a tmux
client, the terminal adapter can resolve its active pane by matching the client
PID on that server. Both paths retain the verified endpoint and take a
bounded, read-only capture of the live pane grid. They recheck pane identity
and share recent samples across views of the same verified pane, even when
clients use different socket paths. The sample's grid revision drives screen
caching independently of buffer history.
Optional tmux program fields must match the verified foreground run; the
first sample only establishes a baseline for fields that can survive exit.
A failed capture provides no usable native state and breaks the transition
baseline, without accepting an inherited value on retry. Stock tmux needs
neither an extra client nor a pipe for screen fallback. The local terminal
buffer remains the focus target.

The `agent_programs` mapping adds executable basenames to the process probe
and expected application names to the native receiver. It changes neither
report parsing nor how providers launch. Sess does not query Claude Code's
live listing. Its schema and local side effects still need verification
before adding a background observer.

### Storage

Storage owns the on-disk representation, including metadata, snapshots, session directories, deleted-session entries, the `marks.json` registry, the anchor-keyed `workspaces/` records, and the `sidebar.json` preferences. It is responsible for:

- validating filesystem-derived identifiers;
- creating private directories;
- validating metadata and versions;
- atomic metadata and snapshot writes;
- listing records with diagnostics;
- moving deleted records to reversible trash;
- validating and atomically replacing the independent mark registry;
- validating versioned data-only resume selections and atomically publishing a whole document without merging instances or repairing corrupt history;
- validating and atomically replacing sidebar visibility and width per store;
- refusing unsafe paths and malformed records.

Storage failures must be visible to callers. Corrupt records are skipped with diagnostics and are not automatically repaired or removed. On Linux, Darwin, and FreeBSD with an exposed `/proc/self/fd` or `/dev/fd` namespace, reads and writes walk opened storage-directory descriptors with `O_DIRECTORY|O_NOFOLLOW`; regular-file reads add `O_NOFOLLOW`, and temporary snapshot writes use the opened file descriptor itself. Other platforms, and restricted POSIX environments without these primitives, retain compatibility through a private-store path fallback: every existing component is checked as a directory and symlinked components are rejected, but a concurrent pathname replacement can still race between checks. The fallback does not claim descriptor-level containment; users must keep the store private, and operation-specific filesystem failures remain visible as errors (or diagnostics when the operation can complete) rather than making initialization fail.

Catalog reads share one directory enumeration and reuse metadata checks within
that read. A rebuild records the stamp of the descriptor that supplied the
metadata, not a later observation of the path. Separate reads still check the
store for additions, removals, and replacements. Once metadata is published,
a catalog maintenance failure invalidates the cache and returns an error;
it does not roll back the published metadata or delete the session directory.

### UI adapters

Commands and picker adapters handle input, targeting, confirmation,
notifications, and rendering. They call the shared API/lifecycle
implementation so command and picker behavior remain consistent.
The row model at `lua/sess/ui/rows.lua` bridges read-only queries and picker
adapters. It owns stable semantic keys, hierarchy, expansion, display segments,
search fields, ordinals, and row actions. Telescope converts those rows into
finder entries; other pickers can consume them without rebuilding parent
relationships or lifecycle behavior. The UI load-or-create helper validates the
directory, then calls `api.session.load()` or `api.session.create()` without
changing the low-level API contract. The Telescope session picker fills agent
search fields with `api.active.snapshot_async()`.

Session row formatting only affects presentation. State, tree, mark, name, cwd,
and metadata are separate columns measured in display cells. Finder ordinals
retain the full searchable fields, and actions never use the truncated cwd.

The plugin registers `:Sess` without loading command handlers or the API
facade. Completion reads only the data its argument needs, and execution loads
the selected handler. The router resolves exact direct operations before
loading Telescope. `sess.ui.picker_query` describes the contexts and parses leading prefixes
independently of Telescope. The unified picker owns one prompt buffer, its
fixed context label, selection, mappings and refresh generations. Sessions
keeps its existing finder and asynchronous agent hydration; the other providers
adapt workspace, terminal, trash, agent, mark and worktree queries to finder rows.
Context switches drop the previous selection and preview and cancel its
hydration. Leaving or closing the Worktrees context also stops obsolete Git
discovery from advancing to the next query. Providers do not read storage or
inspect jobs directly.

The search adapter normalizes fields once per entry and parses only the current
provider's `field=value` filters. Name matches beat path-only matches; exact names and marks rank highest.
Recent, pinned, activity, and name sorts run before finder construction. They do
not change default ordering or lifecycle selection. Command completion and
Telescope share read-only directory enumeration.

The optional Telescope preview pane formats a defensive selected-entry value and
read-only active snapshot. `api.session.preview()` checks metadata and snapshot
availability without applying the layout or entering lifecycle code.
The preview uses Telescope's private nofile scratch buffer, and Telescope owns
its cleanup with the picker. Agent hydration is shown as loading or stale; a
preview error is content in the pane and never prevents picker filtering or
refresh. Completed terminal previews show metadata only; opening retained
history is a separate read-only action. For a selected live persistent
terminal, the provider captures output asynchronously using the running
pane's server-side identity guard. Changing selection or context, or
closing the picker, cancels the outstanding capture. A reply is ignored if
its preview buffer is no longer current. If only the active session generation
changed, the preview reports that it is unavailable instead of displaying the
stale output.
The pure `telescope._extensions.sess.layout` helper measures the active
result window in display cells, allocates identity/path/metadata columns, and
truncates paths from the middle and agent info from the end. Resize callbacks
rebuild display rows without changing finder ordinals or session data; narrow
terminals collapse optional metadata and omit the preview below its configured
minimum width.

Telescope help combines the context list with the current provider's filters
and activation action. In Sessions it also derives insert- and normal-mode
actions from the configured mappings. Session-only actions are gated by
context; a configurable Sessions action can still own the help key in its mode. The help list is a temporary floating
scratch buffer tied to the picker prompt buffer; closing the picker closes the
list and restores the prompt window. It never changes prompt text, selection, or
filter state. Mutating actions keep a local pending guard around synchronous
lifecycle calls and asynchronous input prompts, so repeated mappings cannot
start competing operations. They refresh only after a committed success, keep
the prompt and selection when possible, relocate selection when a row vanishes,
and expose lifecycle errors separately from successful diagnostics. Current
layout-replacing operations retain their close-before-transition ordering;
non-current failures leave the picker and target visible. Refresh guards prevent
callbacks from recursively triggering refresh/lifecycle work.

`sess.lifecycle.workspace` owns manual rebinding. It uses the same storage
records and session transitions as startup, checks the selected saved record's
identity, and publishes the outgoing writable workspace before replacing
membership. Outgoing-only views stay parked with their jobs; the final
selection and workspace binding commit before the workspace completion event.
A partial switch protects saved records from exit publication rather than
discarding views or retrying failed loads.

The notification monitor starts after session startup and polls active agent
snapshots on its own interval while a UI is attached. `api.active` can share a
pending agent query across asynchronous snapshot consumers in the same active
generation. Each consumer owns its marks, fallbacks, and returned snapshot.
Notifications batch new verified events and recheck attention before delivery.
They do not read or populate the completed picker cache. Cancelling one consumer
leaves the others' query active. Status arbitration and discovery remain in the
agent API; delivering a notice does not mutate attention.

The native sidebar owns its window and polling for each open instance and
retains its expansion and cursor view across close/reopen in memory.
The event adapter restores width at setup and visibility after session startup.
Once the sidebar has opened successfully, exit saves changed preferences. The
sidebar consumes shared active snapshots and semantic rows in snapshot order.
It skips rebuilding rows when the inputs are unchanged. With stable row positions,
it updates only lines whose text or highlights changed. Entering a prepared tab
restores the sidebar view without rewriting intact text, and a cleared sidebar
namespace is restored without rebuilding rows. Header navigation moves the cursor directly when the
rendered view is intact; if it is not, it uses the usual repair path. Row
actions resolve the actual cursor row and revalidate
live parent IDs; a failed redraw leaves those actions disabled until repair.
Pending tokens span complete input prompts, reject competing refresh/actions,
and invalidate late callbacks on close/reopen. Mutations remain
API/lifecycle-owned. Shared mark assignment
and safe-unload confirmation adapters accept an optional owner-liveness check
before accepting prompt results. `ui/sidebar_help.lua` owns only the temporary
native scrollable help window and origin-focus restoration. The sidebar owns
rendering, keymaps and polling for one logical sidebar and shared buffer. It
prepares a native view in each eligible editing tab, including inactive tabs
when opening. The preferred width is shared, but is bounded by each tab's
layout. Tab entry synchronizes the logical cursor and scroll position on a
best-effort basis without moving a split or resizing editing windows. Closing
an individual sidebar split explicitly closes the logical sidebar; tab
destruction retires only that tab's view. When the last editing window closes,
Sess removes a sidebar-only tab or creates an editing root in the final tab.
During editor mutation the sidebar dismisses help and pauses refresh work.
Preflight reserves space for the sidebar independently in each incoming tab.
Restore keeps the host view when it fits and prepares new views before
placing editing buffers. A tab with no room can restore without a view; it
does not close the logical sidebar. A coalesced refresh reads committed state
after the operation settles.
Persistent terminal views suppress window autocmds during creation. Sess
prepares a new terminal tab's sidebar view before starting the terminal, then
requests a fresh active snapshot once the view opens. The existing managed-pane
watcher also requests a sidebar refresh when it observes a new buffer revision,
pane title, or workload. Lifecycle events refresh current session rows after commit.
When the Git integration is enabled, the sidebar observes session creation
and load events and asks the Git module to update the session summary
asynchronously. The module supersedes pending probes for the same session.
Storage checks the session directory identity under the creation lock before
writing the summary. Saved summaries remain available after a switch or restart.
`cursor_follow` controls automatic selection on initial render and successful
session switches. Tab mode also follows tab handle changes and uses the session
header when the tab row is hidden. The `"none"` mode uses ordinary selection
preservation across switches. In `sidebar.mode = "tabs"`, editor events rebuild
the attached session's tab rows from live tabpage handles. Other active sessions
use tabs from their captured runtime views. Shared rows match agents to the
editing window and fall back to the editing buffer. The editor remembers the
last editing window while transient UI has focus. Opening a captured tab restores its session through
the lifecycle with that tab selected, before terminals are reconciled and
post-load observers run. Tab names are tab-local and are captured in runtime
views and for tabs included in the saved snapshot.
`tab_name.lua` formats default terminal labels for both native UIs. Managed
terminal views supply the label kind and detail, while `ui/icons.lua` supplies
the glyphs and abbreviated text. A managed view emits the internal
`SessTerminalViewDirectoryChanged` event after updating its runtime directory.
Both native UIs listen for it and redraw their labels. The built-in tabline
tracks one display entry per terminal buffer and job shown as a tab label.
Rendering reads editor and label state, including cached workload identity, but
does not sample the workload or run discovery. While visible, a deferred sweep
checks liveness and refreshes names one buffer at a time, optionally sampling
agent status. Terminal lifecycle
events and identity changes retire stale names. With the sidebar open, the
tabline can reuse a label from the shared agent probe only if its observed
buffer and terminal identity still match. This display state is not used for
decisions about discarding terminal jobs.
The sidebar opts into pins and the previous-session marker. Its two-line
session header places agent counts on the second line, beside Git information
or the directory. Both lines resolve to the same session row.
Setup installs `ui/tabline.lua`'s native tabline integration by default
(`tabline.enabled=true`), without changing visibility preferences. When the
option is empty, the built-in clickable UI applies `tabline.status_style` to
cached status. In `auto`, it tries full labels, then symbols, then reserves
space for attention markers before shortening displayed names. For an existing
format or top-level expression, Sess can add the sidebar heading without
applying styles or rewriting the provider's labels. Disabling integration
leaves both native options untouched. A native
expression trampoline evaluates the original provider once and wraps its FORMAT
result without flattening click targets, highlights or nested expressions. Partial
native option edits retain Neovim's hidden insecure-option flag; a script-local
Vimscript bridge catches sandbox prohibition and returns the original format.
Deferred reconciliation restores sandboxed options with one warning. A direct
`SafeState` check also handles first renders delayed until after setup's scheduled
work; idle checks do not schedule recurring work. Raw script-local expression
references fall back unchanged with a warning; explicit `<SNR>` references remain
supported. Later provider replacements are never adopted. The tabline uses
the editor's remembered focus and wraps native tabline text using the sidebar's
displayed edge geometry. The sidebar owns buffer rendering and row, cursor and
highlight mapping. Heading reconciliation is
scheduled outside tabline evaluation. Once confirmed, heading ownership does not
depend on cached render geometry, so reattaching the sidebar does not briefly
restore the in-buffer heading. Neither adapter changes editor visibility
preferences or lifecycle behavior.

Mark commands and the Telescope picker use the same session API. The
`ui/marks.lua` adapter parses interactive input and confirms replacements;
the lifecycle owns registry validation and persistence. The picker verifies a
mark's owner before loading and passes the selected owner to the API when
clearing, so a mark moved since rendering is not removed accidentally.

## Operation semantics

### Save

Capture the current editor view, write the session snapshot, update usage metadata, update runtime state, then run observers. A metadata warning does not hide a successful snapshot save; it is returned as a diagnostic.

### Git worktrees

Git owns branch refs and worktree registration. `sess.worktree.git` reads
the invoking repository's Git inventory and revalidates the selected ref,
directory and registration before mutating it. Sess does not store a
worktree registry or key a session by branch name. It joins worktree roots
to the existing directory session catalog and opens them through the
regular load-or-create path without rebinding the workspace.

The native command and Telescope use the same confirmation and action
adapter. Each Telescope picker captures its repository source directory
and owns its discovery generation; stale callbacks do not replace the
visible results or authorize an action. Session hooks run during the actual
session transition. A failed transition does not roll back Git creation.

Removal checks Git status and editor resources separately. It checks paths
without relying on resource ownership by the root session, and inspects
running terminal and managed tmux workloads for local process references.
The final editor check runs inside the lifecycle guard, after fresh Git
preflight and before non-forced removal. Sess never unloads a session,
stops a job, or deletes a snapshot as part of Git removal.

### Load or create

Resolve or create the target, save the outgoing session when applicable, protect the editor transition, restore or initialize the target, commit runtime state, and notify observers. If the editor transition fails, reversible editor state should be restored.

Successful loads reconcile persistent terminals before observers run, including
startup resume and the already-current path. Terminal discovery and attachment
errors are diagnostics. They leave the restored session available. Agent
conversation recovery requires a separate picker action.

### Startup resume and exit

The startup adapter classifies argv and checks stdin, typed input, native
state, and the editor layout. A bare launch captures the cwd at setup; an
explicit directory uses Neovim's initial argument. The adapter rechecks the
verified empty editor or directory placeholder before binding the fixed
normalized anchor in runtime state, independently of session selection. Late
setup, native restart, uncertain layouts, and `auto_resume = false` don't
automatically bind a workspace. Ordinary session operations never rebind it.

The lifecycle tries the anchored record before the exact-directory catalog
lookup. A missing record allows load/create on a clean lookup; an empty record
is a no-op. Unreadable records and partial or failed restores leave the run
ineligible for publication. Replay preflights IDs without sourcing snapshots,
then uses the normal load transaction under one operation guard. It continues
after individual failures, commits members in recorded order, and selects
from successfully restored members if the recorded current cannot be loaded.
After-operation diagnostics are distinct from replay failures.

An explicit switch through `api.resume.switch` shares startup's lookup and
replay code. It saves the
outgoing current snapshot and publishes eligible outgoing membership before
changing the editor. The first successful member transition (or a protected
empty layout) commits the new anchor and replaces active membership; normal
member observers then see the destination state. Per-session live views and
agents survive this change. A partial replay keeps successful transitions but
leaves the destination ineligible for publication. The direct workspace
command and its no-argument picker use this guarded resume API.

The unified Telescope Workspaces context uses `api.workspace`. Both APIs
share the storage scan, but the unified picker carries a record identity
from listing through selection. Its lifecycle rejects stale selections,
unavailable members and unmanaged editor layouts before switching, and
respects `auto_resume` for publication. It commits membership and the anchor
after selecting the destination layout. Pinning and deleting also go through
`api.workspace`, not through the picker.

`sess.lifecycle.workspace_persistence` shares publication policy across both
switch paths and managed exit. Live workspace membership does not contain
pin or timestamp metadata. Storage carries that metadata forward when it
publishes membership and checks record identity when updating last use.
A failed last-use update is a diagnostic, not a failed restore. Deleting the
bound workspace suspends publication without changing the live layout or
session membership. A binding that already restored or published a record also
skips publication, with a diagnostic, if another editor removed that record.

Managed exit applies the ordinary current-snapshot policy regardless of
workspace eligibility. A required save must succeed before publication;
`auto_save = false` and excluded filetypes skip only the snapshot save. A
writable workspace publishes if the editor managed a session, including an
empty membership after intentional unload. Storage validates the exact anchor
and ID/selection invariants, opens the trusted workspace directory, and
atomically replaces a single SHA-256-keyed record. Concurrent directories
never replace one another's records; same-anchor last successful publication
wins without merging. Cooperating writers take a per-anchor lock across the
read, identity check, and mutation. Contention fails before changing the
record. An interrupted writer may leave a lock behind; storage does not
assume that an existing lock is safe to remove. Snapshot saves are separate
and shared. Legacy
`resume.json` is ignored. Exit errors and diagnostics reach the adapter, and
real exit saves suppress observers.

### Unload

Check for modified buffers and running jobs before removing a session from the live editor. Unload must not silently discard user work.

Unloading an active session also discovers its running persistent terminals.
Gather all confirmations before required writes. After the writes, revalidate
ownership and stop the confirmed workloads. Keep the completed panes and their
history. Close local buffers separately. If a later action fails, report
completed stops alongside the error. A retry rediscovers the remaining work.

### Delete and restore

Deletion is soft deletion into private trash. Restoration moves persisted data back and does not implicitly load or alter the live editor. Duplicate IDs, names, or working-directory identities must be rejected.

For deletion, discover persistent terminals even if the session is inactive.
After confirmation, stop running workloads and remove the confirmed panes and
their history before moving the session record to trash. A failure before that
move keeps the session record and reports the terminal effects already applied.
Restoration only recovers the Sess record and its editor snapshot. Current-state
changes and existing lifecycle events follow the storage commit. Bulk deletion
runs the regular delete lifecycle for each record within one mutation scope.
It confirms against a catalog snapshot, checks each directory's identity again,
and stops at the first failure without rolling back earlier commits.

Trash retention is opt-in. Setup and explicit cleanup use the deletion timestamp
in each trash key and share the catalog lock with delete and restore. Cleanup
purges only validated, expired records without changing the editor or notifying
observers. Skipped entries and cleanup failures are reported separately from
session setup and lifecycle results.

## Observer model

Pre-transition hooks run before a mutating lifecycle operation and may abort it. Post-operation hooks and User autocmd subscribers run after state is committed. Observer failures become diagnostics and must not roll back an otherwise successful operation.

Observers receive defensive payloads containing the operation, affected session, and current session. Recursive lifecycle mutations are rejected while an operation is in progress. Agent register/update/unregister/focus are independent runtime operations but are explicitly rejected while a lifecycle operation is scoped; focus therefore cannot mutate editor state from a transition hook.

## Design rules for future changes

- Keep persistence, lifecycle, editor, state, and UI responsibilities separate.
- Add behavior at the shared lifecycle/API layer instead of duplicating it in commands or Telescope.
- Treat rollback as limited to reversible editor operations; do not claim to undo arbitrary user code or autocmd side effects.
- Preserve the distinction between operation failure and successful operation with diagnostics.
- Keep editor-owned UI buffers and plugin callbacks outside session teardown; drain queued lifecycle callbacks before destructive buffer cleanup.
- Skip UI observers during VimLeavePre autosave while still persisting the session.
- Add regression tests for both success and failure paths, especially around corruption, partial I/O failure, hooks, events, and unload safety.
