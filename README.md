# Sess.nvim

Sess.nvim saves, switches, and restores independent Neovim sessions for your
projects and working directories.

A session preserves buffers, windows, cursor positions, working directories,
and terminal state.

## Installation

Telescope and plenary.nvim are optional. Install them only if you want the
session picker.

### lazy.nvim

```lua
{
    "NnoFLy/sess.nvim",
    lazy = false,
    config = function()
        require("sess").setup()
    end,
    dependencies = {
        "nvim-lua/plenary.nvim",
        "nvim-telescope/telescope.nvim",
    },
}
```

### Native packages

```lua
vim.pack.add({
    "https://github.com/NnoFLy/sess.nvim",
    "https://github.com/nvim-lua/plenary.nvim",
    "https://github.com/nvim-telescope/telescope.nvim",
})

require("sess").setup()
```

If you do not use the picker, omit plenary.nvim and telescope.nvim.

## Configuration

The defaults are ready to use:

```lua
require("sess").setup()
```

A common setup looks like this:

```lua
require("sess").setup({
    paths = {
        "~/code/personal/project",
        "~/code/work/*",
    },
    smart_auto_load = "current", -- current | all | none
    auto_save = true,
    integrations = {
        git = { enabled = true },
        tmux = {
            server = nil,
            history_limit = 2000,
            agent_resume = false,
            agent_resume_on_reboot = false,
        },
    },
    exclude_filetypes = { "gitcommit" },
    marks = {
        enabled = true,
        keymaps = {
            prefix = "<C-q>",
            set_mark = "<C-q>",
            edit_marks = "<C-e>",
        },
    },
    terminal_icons = true,
    tabline = { enabled = true, show_agent_status = true },
    notifications = {
        enabled = true,
        done = true,
        blocked = true,
        refresh_interval = 1000, -- milliseconds
    },
    sidebar = {
        enabled = true,
        start_open = false,
        position = "left", -- left | right
        width = 32, -- initial width in columns
        show_all_tabs = true,
        active_expand = "all", -- all | current | none
        cursor_follow = "tab", -- tab | session | none
        toggle_key = false,
        refresh_interval = 1000, -- positive integer milliseconds
        mouse = true,
        keymaps = {}, -- override any of the Sidebar shortcuts below
    },
})
```

`smart_auto_load` defaults to `"current"`: at an implicit startup, load the session
for the exact normalized cwd. If none matches, create one only when the startup
editor is empty; meaningful unmanaged state is left untouched. Choose
`"all"` to resume the previous managed editor instance's active sessions, in
recorded order, with its current session visible. Saved-only sessions stay
inactive. Choose `"none"` to disable automatic loading; booleans are rejected.
Omitted/nil configuration uses the default.

On Neovim versions with `:restart`, `"all"` also resumes the managed sessions
when Neovim carries over a Sess snapshot as its current session.

Both loading modes skip explicit files/directories, stdin, `-S`, `-c`, `+cmd`,
`--cmd`, late setup, and existing sessions. Typed input before the deferred attempt
cancels restoration; programmatic plugin buffers (even modified), splits, floats,
and cwd/view changes do not. The restored session owns the visible layout.
Displaced startup buffers and terminal jobs remain alive but unlisted: recover
them with `:ls!` and `:buffer N` (ordinary buffer pickers may hide them). They are
not automatically saved or adopted into the restored session. Their old layout
is not retained. Plugins that inject typed input also cancel restoration;
arbitrary destructive sourced code/autocmds cannot be fully rolled back.
Ambiguous lookups or failed loads never create replacements; all mode never falls
back to cwd creation. Unusable resume entries are skipped with warnings;
execution failures stop further restores and retain earlier commits.

Normal managed exits remember active membership and current selection in every
mode, including `"none"`. They also remember the previous session for `:Sess last`
when resuming in `"all"` mode. A never-managed one-off edit leaves history untouched;
unloading every session remembers an empty set. `auto_save` and
`exclude_filetypes` control current-session exit snapshots. Membership
bookkeeping runs independently of those settings. Required save failures
prevent publication. The last successful managed exit wins; snapshots and
membership are not one transaction.

Resume uses ordinary saved snapshots, not historical backups or live process
recovery. Keep the store private: resume history is validated data, but ordinary
session snapshots execute trusted Vimscript. Corrupt history is reported without
repair or deletion. See `:help sess-resume` for ordering and failure details.

`:Sess sidebar` toggles the optional native sidebar. It shows active sessions
and agents, refreshes while open, and preserves selection across tab changes.
Managed terminal views also refresh the sidebar when they open or report new
output, pane titles, or workload changes.
It picks up agents that start or stop inside an open shell or tmux pane.
Each session shows its name and indicators above its working directory.
With RGB colors enabled, both lines of every session header use the same
tint. Transparent colorschemes use a dark or light fallback background.
Customize the tint with `SessSidebarStripe`.
When a Git summary is available, the directory appears beside the name and the
second line shows the branch and color-coded counts, such as
`main ↑2 +1 ~3 ?4`. `↑` counts commits ahead of the configured upstream.
`+` counts staged files, `~` counts unstaged files, and `?` counts untracked
files. A file with both staged and unstaged changes contributes to both counts.
Unmerged files count as unstaged. Changes inside submodule worktrees are
excluded. Only nonzero file counts appear.

Git summaries are enabled by default. Sess checks Git asynchronously from the
session's working directory after creating or switching to a session. While the
sidebar is open, it also refreshes the current session when you save a file in
its Git worktree, return focus to Neovim, or leave Terminal mode. Opening the
sidebar refreshes the current session too. The last saved summary remains
visible after you switch away and after a failed check.
Git status can run repository-configured filters. Set
`integrations.git.enabled = false` to disable these checks and summaries.
Session actions work from either line.
A recognized input prompt shows as idle on startup, including when it contains
a suggestion or draft. When a detected agent finishes in the background, it
shows as done until you focus its terminal. An agent that finishes in the focused
terminal shows as idle. An undetermined status displays as unknown.
Repeated diagnostics from completed refreshes appear once while they persist in
the open sidebar.
Resize the sidebar by dragging its split separator or running
`:vertical resize <columns>` from the sidebar. On a clean exit, Sess.nvim saves
visibility and the chosen width for the next Neovim launch using the same store.
`sidebar.width` sets the initial width. Legacy `min_width` and `max_width`
settings are ignored. `sidebar.start_open = true` opens it
at startup. With `false` (the default), it restores saved visibility and keeps
focus in the editing window. If the startup buffer's filetype is in
`exclude_filetypes` (`gitcommit` by default), the sidebar stays closed and the
saved preference is preserved. `:Sess sidebar` can still open it on demand.
`●` marks the attached session; `◆` marks the previous session.
`sidebar.cursor_follow` defaults to `"tab"` when omitted or set to `nil`.
This selects the current tab on first open and on tab or session
switches, using the attached session header when the tab row is hidden. Set it to
`"session"` to select the header on first open and on session switches, or `"none"`
to keep the sidebar selection when possible. Automatic selection stays within
the sidebar's visible lines. Refresh preserves the cursor and manual expansion
choices. Sidebar sessions start expanded by default,
including newly listed sessions. With `active_expand = "current"`, expansion
follows the current session unless you have toggled it manually.
Expanded sessions show their tabs in order by default. The sidebar highlights
the current tab and shows the layout captured when you left each other active
session. If a tab's editing window shows an agent, its tab row displays the
agent's status and uses the agent's name unless the tab has a custom name. File
tabs default to the editing window's filename. Regular terminals show a
descriptive title from their shell or program when available. The default labels
use Nerd Fonts icons with the starting folder for a regular terminal, the current
folder for a live tmux terminal, and the short ID and starting folder for history.
Set `terminal_icons = false` for the text prefixes `Term`, `Tmux`, and `Hist`.
Terminal labels show `./` when their folder is the session root. Live tmux
tabs show subfolders as `./some/path` and folders outside the session as absolute
paths, abbreviating the home directory to `~`. The history ID comes from
`:Sess terms`. Older terminals without a starting folder use the session folder.
The built-in native tabline shows agent names and statuses, such as
`codex ● working`. It uses the sidebar's agent name and status when the
sidebar shows them for a tab, including while browsing live terminal scrollback.
Press `rr` on a tab in the current session to name it, or submit an empty name to
restore its default label.
Custom names appear in the built-in native tabline and are saved for tabs
included in the editor snapshot. A tab containing only persistent terminal or
history views keeps its name during in-process session switches.
Set `sidebar.show_all_tabs = false` to show only agents under expanded sessions.
The sidebar picks up agents started inside an already open persistent tmux terminal.
The sidebar refreshes when a terminal job exits or its buffer unloads, removing
the detected agent when its target is gone.
The cursor can move freely onto the title and separators without refresh
snapping it back to a session or agent.
You can switch sessions while the sidebar refreshes in the background.
Set `sidebar.keymaps` to override Sidebar normal-mode shortcuts. Omitted entries
keep their defaults. Set an entry to `false` to disable that shortcut. For example,
`sidebar = { keymaps = { copy_path = "<C-y>" } }` restores the previous copy key.
Use a mouse button press such as `<LeftMouse>` for `accept_mouse`.

| Default key | `sidebar.keymaps` entry | Action |
| --- | --- | --- |
| `<CR>` | `accept` | Open the selected tab, switching sessions if needed, or load a session and focus its selected or remembered agent. |
| `<Tab>` / `<S-Tab>` | `toggle_expansion` / `toggle_all` | Toggle parent expansion / collapse all if any expanded, else expand all. |
| `<C-j>` / `<C-k>` | `next_session` / `prev_session` | Next / previous session header, wrapping. |
| `r` / `<C-r>` | `refresh` / `refresh_alt` | Refresh. |
| `rr` / `uu` / `dd` | `rename` / `unload` / `delete` | Rename the selected session or a tab in the current session / safely unload the session / confirm session deletion. |
| `<C-b>` / `um` | `set_mark` / `clear_mark` | Assign / clear mark. |
| `p` / `yp` | `toggle_pin` / `copy_path` | Toggle pin / copy full cwd to the `+` register. |
| `<C-o>` | `focus_agent` | Focus the selected agent in the current session. A tab row focuses that tab's copy. |
| `?` | `help` | Open scrollable help. |
| `q` / `<Esc>` | `close` / `close_alt` | Close the Sidebar. |
| `<2-LeftMouse>` | `accept_mouse` | Accept the clicked row when `sidebar.mouse` is enabled. |

Help shows the configured shortcuts and lists available actions first, followed
by dimmed unavailable actions grouped under a `▸` heading for each shared reason.
Press `q` or `<Esc>` inside the help window to dismiss it.

`:Sess next` and `:Sess prev` move between session headers when the sidebar
has focus. From an editing window they switch active sessions in sidebar
order, even with the sidebar closed. Both wrap at the ends.
`:Sess move up` and `:Sess move down` reorder the selected session when the
sidebar has focus and the current session from an editing window, even with
the sidebar closed. Reordering stops at the ends. A clean exit saves the order for
`smart_auto_load = "all"`.

You can bind the commands directly. The Lua helpers also return an error
for callers that handle failures themselves.

```lua
vim.keymap.set("n", "<C-M-j>", "<Cmd>Sess next<CR>")
vim.keymap.set("n", "<C-M-k>", "<Cmd>Sess prev<CR>")
vim.keymap.set("n", "<C-M-S-j>", "<Cmd>Sess move down<CR>")
vim.keymap.set("n", "<C-M-S-k>", "<Cmd>Sess move up<CR>")
```

Row actions require the cursor on a session, tab, or agent row. Session
operations on child rows target their parent. Title and separator lines
never act on a remembered selection. The sidebar remembers expansion and scroll
position on reopen. Refreshes and session or tab switches keep the viewport in
place as long as those lines still exist. Headers show pins and existing marks.
A click selects and a double-click accepts when
mouse reporting is enabled; Sess.nvim never changes the global `mouse` option.
Press `<C-w>o` or `<C-w><C-o>` to close other splits while keeping the sidebar
open. From the sidebar, this keeps and focuses the most recent editing window.
Buffers with unsaved edits or scratch contents stay available if their splits close.
The sidebar follows the current tab. Closing the last editing window closes
a sidebar-only tab, including when display-only floating windows can be
hidden with their buffers intact. In the final tab, Sess opens a blank editing
window. The sidebar stays open after switches, unloads and deletes, including
cancellation or failure. Unload uses the shared Save/Discard/Cancel and
Stop/Cancel safety prompts. Sidebar/help resources are transient and excluded
from session captures. The sidebar does not require
Telescope or provide search, create, restore-deleted, density control or
configurable action keys.

### Native tabline

Setup defaults to `tabline = { enabled = true, show_agent_status = true }`.
It decorates an existing custom native tabline without changing its dynamic
content, click targets or highlights. When `vim.o.tabline` is empty, Sess supplies
a clickable tab list. To hide status indicators in that list:

```lua
require("sess").setup({ tabline = { show_agent_status = false } })
```

To opt out entirely:

```lua
require("sess").setup({ tabline = { enabled = false } })
```

`enabled` and `show_agent_status` are booleans. Disabling `enabled` leaves
both `tabline` and `showtabline` untouched. Setup is one-shot. Sandboxed providers
and raw script-local references are left unchanged, with a warning; explicit
`<SNR>` references are supported. Providers installed later are not rewrapped.
Sess.nvim never changes `showtabline`: `0` hides the tabline, `1` shows it only
with multiple tabs, and `2` always shows it.

When the native tabline is visible, `ACTIVE SESSIONS` moves above the sidebar,
matching its displayed width and edge. It stays there across tab switches and
resizing without flashing inside the sidebar. Tabs retain native click targets
and selected-tab highlights. Custom names take precedence. Otherwise, each tab
uses the name of the detected agent, the terminal label, or the filename from
its focused editing window. Sess remembers the editing window while its own UI
has focus.
Closing the sidebar leaves the tab list in place. Hidden, replaced, or externally
drawn tablines keep the in-buffer heading instead. No tabline plugin is required;
third-party provider configuration is unchanged.
See `:help sess-tabline` for fallback and low-level helper contracts.

See [`:help sess-api.opts`](doc/sessionizer.txt) for all options and
[`:help sess-telescope`](doc/sessionizer.txt) for picker options.

Sess.nvim owns the `SessNvimInternal` autocmd group. Use a different augroup
for your own autocommands.

## Commands

| Command | Description |
| --- | --- |
| `:Sess create [path]` | Create or load the session for a directory. Defaults to the current directory. |
| `:Sess load [name/id/path/@mark]` | Load a saved session, or create one for a directory with no session. Defaults to the current directory. |
| `:Sess save` | Save a snapshot of the current session, not modified files. |
| `:Sess term [command]` | Start a persistent terminal and open its live view. |
| `:Sess terms [all]` | List running persistent and built-in terminals. With `all`, include other sessions and show each terminal's session name. |
| `:Sess terms recover` | Inspect or resume an eligible agent conversation in the current session. |
| `:Sess last` | Return to the previous or most recently used session. |
| `:Sess unload [target]` | Close resources owned exclusively by a session. |
| `:Sess pin [target]` | Toggle a session's pinned state. |
| `:Sess rename [target] [name]` | Rename a session. |
| `:Sess delete [target]` | Move a session to trash. |
| `:Sess restore [target]` | Restore a deleted session or open the restore picker. |
| `:Sess mark @mark [target]` | Assign a persistent mark to a session. |
| `:Sess unmark @mark` | Remove a mark. |
| `:Sess list` | Open the Telescope session picker. |
| `:Sess sidebar` | Toggle the optional native active-session sidebar. |
| `:Sess next` / `:Sess prev` | Navigate session headers or switch active sessions in sidebar order. |
| `:Sess move up` / `:Sess move down` | Reorder the sidebar selection or the current session, depending on focus. |

Run `:Sess load` to start or return to the session for the current directory.
For another directory, use a path beginning with `./`, `../`, `~/`, or `/`, such
as `:Sess load ./project`. A bare name such as `:Sess load project` looks up a
saved session instead. Directories must already exist; an invalid path or failed
lookup does not create a replacement session.

Switching sessions keeps the outgoing session active, including its modified
buffers and running jobs. Use `:Sess unload` to close resources owned exclusively
by a session, with confirmation for unsaved buffers and running jobs. The saved
snapshot remains available to load later.

Unloading or deleting the current session returns to the previous session and
clears `:Sess last` for this Neovim instance until another switch establishes
a previous session. If the previous session is unavailable, the editor has no
current session after removal. See `:help sess-commands` for target defaults and
confirmation behavior.

For example:

```lua
vim.keymap.set("n", "<M-s>s", "<cmd>Sess save<cr>")
vim.keymap.set("n", "<M-s>l", "<cmd>Sess list<cr>")
vim.keymap.set("n", "<leader><C-^>", "<cmd>Sess last<cr>")
```

### Marks

Marks are single lowercase letters or digits. The default mappings are:

- `<C-q><key>` loads the session assigned to `key`.
- `<C-q><C-q><key>` assigns `key` to the current session.
- `<C-q><C-e>` opens the mark manager.

Override the shortcuts in `marks.keymaps`. Set `marks.enabled = false` to skip
installing the global shortcuts. You can still manage marks with `:Sess mark`,
`:Sess unmark`, or the Lua API.

## Persistent terminals

Use `:Sess term` for the configured Neovim shell, or give it a shell command.
It requires a current Sess session and uses your originating window's working
directory. Commands support shell quoting, expansion, pipelines, and redirection.
The live view opens in a new tab by default. Use `:vert Sess term` for a vertical
split, `:hor Sess term` for a horizontal split, or `:tab Sess term` to explicitly
open a tab. Use modifiers such as `:aboveleft vert Sess term` to place a split
or `:0tab Sess term` to open the first tab.

`:Sess terms` lists running terminals in the current session, grouped as
**Persistent** (tmux) or **Built-in** (Neovim jobs). It uses Telescope if
available, otherwise `vim.ui.select`. Use `:Sess terms all` to include running
tmux terminals from other saved sessions and built-in terminals from this Neovim
instance's session views. Each row in the all-sessions picker names its
session. Selecting it switches sessions if needed and opens the terminal.
The picker refreshes each time it opens, so exited jobs and killed panes no
longer appear.

In the current-session list, selecting a persistent terminal offers **Open**,
**Open history**, **Stop**, and **Remove**. **Open history** captures retained
output for Normal-mode search and yank. **Stop** ends the workload after
confirmation and keeps its output. **Remove** confirms before stopping the
workload and discarding the pane and its history.

An interactive shell's view closes when the shell exits. A command's final
output stays visible; press Enter in Terminal mode to close the view, or use
`Ctrl-\ Ctrl-N` to inspect it in Normal mode.

While a workload is running, press `Ctrl-\ Ctrl-N` or scroll up in the focused
terminal window to browse retained output in Normal mode. Wheel scrolling
requires Neovim mouse reporting. Full-screen and mouse-aware programs keep their
wheel input in Terminal mode. Use normal motions, search, or Visual mode to inspect
and yank text.
Press `i`, `I`, `a`, or `A`, or use `:startinsert` to resume live input.
Each visit captures the pane and up to the configured number of retained
history rows, including output from before reconnecting. Widening the window
reflows the fixed snapshot of wrapped shell output. The pager skips
`TermOpen` and `TermClose`.
If the live client detaches while you browse, resuming reconnects to the same
running workload.

Set `remap = true` on a custom Terminal-mode shortcut so it invokes Sess's
buffer-local scrollback mapping.

```lua
vim.keymap.set("t", "<M-[>", "<C-\\><C-N>", { remap = true, silent = true })
```

Set `integrations.tmux.server` to `"sess"` to use the server selected by `tmux -L sess`.
Omit it or set it to `nil` to use tmux's main server (`default`), even when
Neovim runs inside a different tmux server. Use the same server name and store
in each editor that should reconnect to those terminals. Keep tmux's global
`exit-unattached` option off so workloads survive the last client detaching.
Terminals created on the store's earlier private server remain available there
until removed. The smallest attached view determines the
terminal size. Switching sessions, closing a view, and exiting Neovim leave
the workload running. A load reconnects to running
terminals found in tmux, and repeated loads reuse existing views. Sess snapshots
omit the terminal and history views. Normal files and ordinary Neovim terminals
follow the usual session behavior.

Set `integrations.tmux.history_limit` to an integer from 0 to 100,000
(default 2,000). It sets tmux history retention for new managed panes and
limits how many retained rows Sess includes in history captures alongside the
visible pane. Existing panes keep their original tmux retention. Use 0 to
capture only the visible pane and disable history retention in new panes.

Persistent terminals require tmux with the options used by tmux 3.8. Where
`/usr/bin/env -C` is available, new shells start in the requested directory
even if the tmux server's original directory was deleted. Safe Stop
of running workloads requires Linux and pidfd support in the kernel and system
C library. A shell or job can still exit normally and be removed on a system
without that support. Descendants that move into a separate OS process session
are outside the managed terminal. The workload and history last until Remove,
session deletion, or loss of the tmux server, including on reboot.

Unloading an active session prompts before stopping its persistent workloads,
even if no local view is open. Deleting any session prompts before removing its
persistent terminals and history. Restoring a deleted Sess session recovers its
editor snapshot. Terminal and history data removed from tmux cannot be recovered
from that snapshot.

#### Recovering an agent conversation

On Linux, set `integrations.tmux.agent_resume = true` and install the
integration for each provider you use. Capture starts in new shells created
with `:Sess term` without a command. Existing panes still reattach as usual.
Launch agents interactively from the shell and keep using their native controls
to switch conversations.

- **Claude Code.** Merge [claude.json](integrations/agent-resume/claude.json)
  into `~/.claude/settings.json`. Replace `SESS_REPORT` in each command
  with the shell-quoted absolute path to the checkout's
  `integrations/agent-resume/report` script. Keep the provider argument.
  Follow Claude Code's workspace trust prompt. [Claude Code hooks](https://code.claude.com/docs/en/hooks)
- **Codex.** Merge [codex.json](integrations/agent-resume/codex.json)
  into `$CODEX_HOME/hooks.json` (defaults to `~/.codex/hooks.json`).
  Replace `SESS_REPORT` with the shell-quoted absolute path to the same
  script and keep the provider argument. Review and trust the hooks with
  `/hooks`. Start Codex with `codex --no-daemon` so its hooks run under the
  Codex process in this pane. A shared daemon can report a different pane's
  environment. Codex 0.177.1 emits `SessionStart` at the first turn in a
  conversation, so opening the conversation can precede capture.
  [Codex hooks](https://learn.chatgpt.com/docs/hooks), [Codex attribution issue](https://github.com/openai/codex/issues/48500)
- **Pi.** Place [pi.ts](integrations/agent-resume/pi.ts) in
  `~/.pi/agent/extensions/` or the trusted project's `.pi/extensions/`.
  The extension receives the report helper's path from the managed pane.
  It records the current session file and ID, including after `/reload`,
  `/new`, `/resume`, and `/fork`. A new file may first appear after a
  message. An ephemeral session clears the previous candidate.
  [Pi extensions](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/extensions.md#session-events)

The report helper works even when all editors are closed. Sess accepts reports
only from the verified foreground provider in the managed pane and stores the
reference and working directory outside the editor snapshot. An unreported
conversation switch can leave the previous conversation eligible.

After tmux and the old workload are both verified gone, including after a
reboot on the same host, use `:Sess terms recover` to see the last reported
provider, directory, and reference. Selecting **Resume** authorizes reopening
that conversation in a replacement pane with the provider's native CLI.
By default, loading a session only reattaches to live terminals. Set
`integrations.tmux.agent_resume_on_reboot = true` alongside `agent_resume` to
automatically reopen eligible conversations when Sess loads their session after
a verified reboot on the same host, including at Neovim startup. Nothing launches
at system boot. After a same-boot tmux crash, use **Resume** instead. Sess keeps
focus in the editor and skips conversations claimed by multiple terminals.

A surviving workload, uncertain ownership, or a recorded completion or stop
blocks replacement.
Pi recovery also requires a readable session file whose header still matches
the reported ID. Sess keeps the launch reservation visible in `:Sess terms recover`
until the replacement reports the matching conversation. You can reopen a
live replacement pane while it waits for that report. A failed or unconfirmed
launch blocks another Resume. To discard a missing terminal's recovery record,
check for workloads still running outside tmux, then select **Remove**. Stop,
Remove, and session deletion record intent before touching tmux.

#### Shell aliases

`integrations.tmux.aliases` is an opt-in table of Bash function bodies, keyed by
command name. Sess installs them after `~/.bashrc` in new interactive
`:Sess term` panes when Neovim's `shell` is Bash without extra arguments. It
leaves existing panes, other shells, and `:Sess term {command}` alone. Use
`"$@"` to forward arguments, and `command` to bypass the function.

The `integrations.tmux.aliases.nvim` example below opens files in the Neovim
instance that last attached to the pane. It runs `nvim` normally if the editor
is unreachable, no arguments are supplied, or any argument is an option.

```lua
require("sess").setup({
    integrations = {
        tmux = {
            aliases = {
                nvim = [[
local editor path
local -a files=()
for path in "$@"; do
    case "$path" in
        ''|-*|+*) command nvim "$@"; return ;;
        /*) files+=("$path") ;;
        *) files+=("$PWD/$path") ;;
    esac
done

if (( $# > 0 )) && editor=$(sess_editor) &&
    command nvim --server "$editor" --remote-expr 1 >/dev/null 2>&1; then
    command nvim --clean --cmd cquit --server "$editor" --remote-tab "${files[@]}"
else
    command nvim "$@"
fi
]],
            },
        },
    },
})
```

## Safe switching

When switching, Sess.nvim saves the outgoing session and hides its buffers.
Modified buffers, non-file buffers, and running terminal jobs remain alive.
Switching back restores the session without reloading its snapshot.

Sessions can share buffers, so a file that is already open is usually reused.
Window IDs and some plugin-specific window settings may change.

Sess.nvim reports and preserves corrupt or incompatible records. You can still
explicitly create or restore a session when other records are unreadable.
These operations check for conflicts with readable records and protect occupied
IDs. A saved project path remains usable if it becomes a symlink.

A mark for a deleted session works again when you restore that session with
`:Sess restore <id>`. Use `:Sess unmark @<mark>` to remove the binding.
Unload refuses to discard unconfirmed edits or running jobs, and persistence
failures are returned to callers.

Run `:checkhealth sess` to check setup, storage access, metadata, and snapshots.

## Lua API

The API is split into session and state operations:

```lua
local api = require("sess.api")

local ok, err, session, diagnostics = api.session.load("my-project")
if not ok then
    -- The core does not prompt or notify. Handle errors in your UI.
end

api.session.save()
api.session.last()
api.session.unload("my-project")

local current = api.state.current()
local previous = api.state.prev()
local active = api.state.active()
```

Mutating operations return `ok`, an error when they fail, the operation result,
and diagnostic strings. Successful operations may include warnings from
metadata updates, restoration, hooks, or events. State getters return
defensive copies.

Pass `{ confirm = callback }` to `api.session.unload()` or
`api.session.delete()` to handle a `persistent_terminals` confirmation request.
Return `"stop"` to approve the reported terminals. If an operation fails after
stopping or removing a terminal, its error reports the effects that succeeded.
Retrying looks up the remaining terminals. See [`:help sess-api`](doc/sessionizer.txt)
for the request fields and ordering.

Sidebar agent status is runtime-only. Detected and registered agents appear
in `:Sess sidebar`. Discovery checks ordinary
terminal jobs, live persistent terminal panes, and the active pane of manually
attached tmux clients when their server and client can be resolved.
Status detection reads the terminal display or captures the live tmux pane,
including its alternate screen. Codex detection recognizes activity above the
composer even when status details wrap. It also recognizes ready Plan Mode
composers and falls back to title hints when the screen is inconclusive.
On Linux, supported versions of Codex, Claude Code, and Pi can also provide
native OSC 7501 status in Neovim terminals or through a tmux server with
native program status support. Fresh integration reports and visible approval
or question prompts still participate in status selection.
See [`:help sess-api`](doc/sessionizer.txt) for the agent integration API and full
failure behavior.

Neovim notifies you when an agent finishes or needs input in any active
session, including with the sidebar closed. The first status observed for
each agent is recorded silently. Each poll groups agents that finish or need
input into one `vim.notify` message per status, with requests for input first.
Completions from terminal detection are eligible for a notice until you focus
the agent's terminal. A screen-derived completion requires a new ready screen
after observed work in the same run. Title hints are display-only and do not
trigger notices. Each notice identifies the agents and their sessions.
Polling runs while a Neovim UI is attached and can miss brief changes between
polls. Set `notifications.done` or `notifications.blocked` to `false` to turn off that
event, or `notifications.enabled = false` to disable agent notifications.

## Hooks and events

Use hooks to run code around lifecycle operations:

```lua
require("sess").setup({
    hooks = {
        before_transition = function(context)
            -- Throwing aborts the operation.
        end,
        after_operation = function(context)
            -- State is already committed. Errors become diagnostics.
        end,
    },
})
```

Subscribe to lifecycle events with a `User` autocommand:

```lua
vim.api.nvim_create_autocmd("User", {
    pattern = { "SessLoaded", "SessCreated", "SessUnloaded" },
    callback = function(event)
        local current = event.data.current
    end,
})
```

Available events are `SessCreated`, `SessLoaded`, `SessSaved`, `SessUnloaded`,
`SessDeleted`, `SessRestored`, `SessRenamed`, `SessPinned`, `SessMarked`, and
`SessUnmarked`.

State is committed before post-operation hooks and events run. A failing
before-transition hook aborts the operation; failures in post-operation hooks
or subscribers become diagnostics and do not undo a successful operation.

## Telescope picker

After installing Telescope and plenary.nvim, load the extension:

```lua
require("telescope").load_extension("sess")
```

The picker can load, create, pin, mark, rename, unload, delete, and restore
sessions. It supports search, sorting, and session previews. See
`:help sess-telescope` for configuration.

## Development

Run the test suite:

```sh
sh tests/run.sh
NVIM_BIN=/path/to/latest-stable/nvim sh tests/run.sh
```

Format Lua files with `stylua`:

```sh
stylua path/to/file.lua
stylua --check path/to/file.lua
```

The tests run Neovim in isolated temporary environments. Telescope is not
required.
