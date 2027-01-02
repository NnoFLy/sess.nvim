# Sess.nvim

Save and switch between Neovim workspaces without closing the project you were
working on. Each session remembers its buffers, window layout, cursor positions,
and working directories. Switch back to pick up unsaved edits and running jobs,
or load a saved snapshot in another Neovim instance.

## Installation

Use the latest stable Neovim release. If you don't use the
[Telescope picker](#telescope-picker), omit Telescope and plenary.nvim from
either install example.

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

<details>
<summary>Install with native packages instead</summary>

### Native packages

```lua
vim.pack.add({
    "https://github.com/NnoFLy/sess.nvim",
    "https://github.com/nvim-lua/plenary.nvim",
    "https://github.com/nvim-telescope/telescope.nvim",
})

require("sess").setup()
```

</details>

## Quick start

From your project directory, run `:Sess load` to open its session or create one.
Open another project with `:Sess load ./other-project`, then use `:Sess last` to
switch back. Use an explicit path (`./`, `../`, `~/`, or `/`) for a directory
that already exists. A bare name like `project` looks up a saved session. If
only the directory exists, Sess suggests `:Sess load ./project` and leaves the
editor unchanged. To load a session named `status`, use `:Sess load status`.

- `:Sess status` shows the workspace anchor, current session and its directory,
  active session count, and whether auto-resume is enabled. No Telescope needed.
- `:Sess workspace ~/.config/nvim` restores that directory's workspace. If none
  is saved, Sess opens the directory's own session. `:Sess workspace`
  without a path is shorthand for `:Sess ws:` in the unified Telescope picker.
- `:Sess save` saves the current session's layout, not unsaved file edits.
- `:Sess sidebar` shows active sessions, tabs, and agents. No Telescope needed.
- `:Sess unload` closes the current session but keeps its saved snapshot.

### Safe switching

Switching saves a snapshot of the outgoing session but keeps its buffers and
jobs alive in Neovim. `:Sess workspace {dir}` also saves the outgoing workspace's
session list before switching; `:Sess load` only switches sessions within the
current workspace. Unloading is different: Sess asks before discarding
unsaved edits or stopping jobs. `session.json` stores the editing layout as
versioned data, not Vimscript. On restart, Sess restores files, tabs, splits,
views and working directories, and reconnects owned tmux terminals. It does
not save unsaved text or restart ordinary terminal jobs. Directory buffers
aren't reopened: visible ones leave an empty split, and hidden ones are skipped.
This also applies to older snapshots that recorded directories as files.

Sess reports corrupt and unsupported snapshots without replacing them. It
never sources or migrates legacy `session.vim` snapshots. Directories with
both formats are ambiguous. Trash retention leaves these records untouched.
To start fresh without touching old data, point `store_path` at a new directory.
Keep the store private and run `:checkhealth sess` if setup or loading fails.

## Sidebar and tabline

`:Sess sidebar` toggles the sidebar without moving focus. To focus it, use
`:Sess sidebar focus`, which opens it if needed. Press `<CR>` to open a row,
`<Tab>` to expand or collapse a session, and `?` for shortcuts for the selected
row. Help leaves focus in the sidebar. Use `<C-j>` and `<C-k>` to scroll it,
and `?`, `q`, or `<Esc>` to dismiss it. `●` marks the current session and `◆`
marks the previous one. At narrow widths, session names and attention markers
have priority over paths and status details. Session headers show Git status
when available. Set `integrations.git.enabled = false` to skip Git
checks, which may run repository-configured filters.

By default (`sidebar.mode = "tabs"`), expanded sessions show tabs and any
agents not already on a tab row. Set `sidebar.mode = "agents"` to hide tab rows.
Sess reopens the sidebar on startup only if it was saved as open and you're
not launching Neovim with a file (existing or new). Starting with a file leaves
that preference unchanged. You can still open it with `:Sess sidebar`.
An open sidebar uses one shared buffer and one native split per editing tab
with room. Opening it also prepares inactive tabs, so the sidebar can stay
open even if the current tab cannot show it. It appears there once the tab has
room. Sess does not move the sidebar or resize editing windows when you
switch between prepared tabs. Neovim's own window preferences still apply.
Resizing the sidebar sets its preferred width, but Sess fits each restored tab
independently. Sess preserves the sidebar selection and scroll position across
tabs when possible.

Closing a sidebar split closes the sidebar everywhere and keeps it closed across
session switches. Closing a tab removes only its own view. The sidebar does not
keep a tab open after its last editing split closes, including when a terminal
exits and closes its split. In the final tab, Sess leaves an empty editing window
beside the sidebar.

Press `<CR>` or double-click an agent row to focus its window, even in
another tab. If the buffer is hidden, Sess opens it in a new tab without
restarting the agent.

From an editing window, `:Sess next` and `:Sess prev` switch sessions in sidebar
order, even with the sidebar closed. With the sidebar focused, they move the
selection instead. Use `:Sess move up` and `:Sess move down` to change the order.

The sidebar shows status on agent rows and their associated tabs.
The built-in tabline shows tab names without status by default. Press `rr` on one of
the current session's tab rows in the sidebar to name it. If you already have
a native tabline, Sess can add the sidebar heading to it without changing your
tab labels. Set `terminal_icons = false` for text labels instead of Nerd Font
glyphs in the sidebar and built-in tabline. See `:help :Sess-sidebar` and
`:help sess-tabline`.

<details>
<summary>Tabline settings and session navigation keymaps</summary>

### Native tabline

Choose `tabline.status_style` for the built-in tabline:

| Value | Agent status |
| --- | --- |
| `full` (default) | Symbol and label, such as `! needs input` |
| `compact` | Symbols only |
| `attention` | Blockers and displayed completions only |
| `auto` | Try full labels, then symbols. In less space, keep attention markers before shortening tab names. |

These styles do not change an existing tabline provider. To show agent status
in the built-in tabline:

```lua
require("sess").setup({ tabline = { show_agent_status = true } })
```

Leave your tabline alone:

```lua
require("sess").setup({ tabline = { enabled = false } })
```

Bind session navigation and reordering directly:

```lua
vim.keymap.set("n", "<C-M-j>", "<Cmd>Sess next<CR>")
vim.keymap.set("n", "<C-M-k>", "<Cmd>Sess prev<CR>")
vim.keymap.set("n", "<C-M-S-j>", "<Cmd>Sess move down<CR>")
vim.keymap.set("n", "<C-M-S-k>", "<Cmd>Sess move up<CR>")
```

</details>

## Configuration

Call setup once. The defaults work without any options:

```lua
require("sess").setup()
```

With `auto_resume = true` (the default), Sess remembers a **workspace** for
each launch directory in the configured store:

| Launch | Workspace anchor |
| --- | --- |
| `nvim` or `neovide` without targets | The working directory when Sess runs `setup()`. |
| `nvim .` or `nvim ../project` | The single directory you opened, resolved against the initial working directory. |
| File or new file, multiple targets, stdin, startup commands, native session, or uncertain layout | None. |

For example, open `nvim ~/project-1`, run `:Sess load ~/project-2`, and quit
with project-2 current. Starting Neovim in project-1 reopens both sessions,
with project-2 current and project-1 available through `:Sess last`. Opening
project-2 directly selects its own workspace, not project-1's. `:cd`, `:tcd`,
`:lcd`, and ordinary session operations don't change the anchor; only an explicit
`:Sess workspace` switch does. `:Sess status` distinguishes an unbound workspace
from a bound workspace with no active sessions. Manual workspace switching
also works with `auto_resume = false`. If init code changes directories, call
`setup()` first to use the original cwd for bare launches. Sess doesn't search
parent directories or infer a Git root.

On a first launch, Sess loads the exact directory's saved session or creates
one after a clean catalog lookup. It only takes over an empty editor or a
verified directory placeholder, never a custom explorer or user buffer.
Unloading all sessions remembers an empty workspace, so the next launch
leaves the editor alone. Sess reports missing or unusable members and previous
selections, including saved layouts with missing tab- or window-local directories
when no live view is available. Successful loads stay active, but an incomplete
restore doesn't replace the workspace at exit.

Workspaces remember membership, order, and current and previous selections.
They share the same saved sessions and latest snapshots; they don't isolate
concurrent edits or copy terminal jobs. Set `auto_resume = false` to disable
automatic workspace restore and publication. Manual session operations still
work. With `auto_save = true` (the default), Sess saves a layout snapshot of
the current session on quit unless the current buffer's filetype is excluded.
On Linux, reboot recovery also checkpoints layouts with persistent terminals
while you work. Neither operation writes modified files. The
`smart_auto_load` option has been removed. Legacy
`resume.json` files are left unchanged and ignored. See `:help sess-startup`.

Sess shows agent activity even when the sidebar is closed. It prefers reports
from the verified foreground process. On stock tmux 3.8, it estimates status
from the live pane, even for hidden Sess terminals. If Pi's working indicator
vanishes but the same editor remains, Sess shows `idle` without sending a
completion notice: a quiet wait and a finished turn can look the same. Where
tmux exposes native program status, Sess uses Pi's verified report instead.

The sidebar, picker and built-in tabline label `blocked` as **needs input**
and `done` as **finished**. Finished means work ended, not that it succeeded.
The other labels are **working**, **unknown** and **idle**. Session summaries
show nonzero counts for needs input, unseen finishes, and working, in that
order, even when the sidebar session is collapsed. Several views of the
same agent count once. Idle does not imply readiness for input. Filters still
use API state names such as `status=blocked` and `status=done` and can match
seen finishes.

Run `:Sess agent-info` to inspect the agent you last focused in the current
session. To inspect an agent in the sidebar or Telescope, look for **Inspect**
in that view's key help. Inspection shows the status and the kind of evidence
available, without showing raw terminal output, moving focus to the agent, or
acknowledging a completion.

A verified completion observed away from its live terminal is unseen until
that terminal is focused or the result is acknowledged. Focusing a blocked
agent does not clear its input request. A native report can still show a muted
**finished** label after focus. Selecting, previewing, or inspecting a row
does not mark it seen. Attention is kept in memory; a completion already
present when first observed is not treated as unread.

Use `:Sess attention` to find blockers and unseen finishes in Telescope.
`:Sess next-blocked` and `:Sess next-done` visit targets across sessions and
wrap at the end, without Telescope. After a jump that switches sessions,
use `:Sess last` to return to the previous session. `:Sess acknowledge` acts
on the live terminal you are actually in; focusing an unrelated terminal
leaves other finishes unseen. Agent rows offer **Inspect**, **Focus**, and
**Acknowledge** in their key help. These commands add no global mappings.

Agent rows show elapsed whole minutes since an observed status change when
there is room. At narrower widths, a marker can replace the full label while
still showing the age. If only the marker fits, the age is omitted. Details
say what the elapsed time measures; an unknown start time has no duration.
A long wait alone does not mean an agent is stuck. Time labels refresh only
while a relevant view is visible.

Sess groups new notices and reports a verified event at most once across
terminal views. It does not notify for the focused live workload. Set
`notifications.blocked = true` to opt in to input notices, or
`notifications.enabled = false` to turn agent notifications off. To recognize
another OSC 7501 reporter, map its executable basename to its application name
with `agent_programs = { ["my-agent"] = "my-app" }`.
See `:help sess-agents` and `:help sess-notifications`.

<details>
<summary>Example setup with project paths and sidebar options</summary>

```lua
require("sess").setup({
    paths = {
        "~/code/personal/project",
        "~/code/work/*",
    },
    auto_resume = true,
    auto_save = true,
    integrations = {
        git = { enabled = true },
        tmux = {
            server_name = nil,
            history_limit = 2000,
            interactive_commands = false,
            auto_close_commands = {}, -- e.g. { "codex", "pi", "gitu", "lazygit" }
            custom_shell = {},
            restore_on_reboot = true,
        },
    },
    exclude_filetypes = { "gitcommit" },
    trash_retention_days = false, -- keep trash indefinitely, or set a number of days
    worktree = { root = false }, -- false uses the sibling <repo>.worktrees directory
    marks = { enabled = true, keymaps = { prefix = "<C-q>", set_prefix = "<C-q><C-b>" } },
    terminal_icons = true,
    terminal_follow_cwd = false,
    tabline = { enabled = true, show_agent_status = false, status_style = "full" },
    notifications = {
        enabled = true,
        done = true,
        blocked = false, -- set true for input requests
        refresh_interval = 1000, -- milliseconds
    },
    sidebar = {
        enabled = true,
        position = "left", -- left | right
        width = 32, -- initial width in columns
        mode = "tabs", -- tabs | agents
        active_expand = "all", -- all | current | none
        cursor_follow = "tab", -- tab | session | none
        refresh_interval = 1000, -- positive integer milliseconds
        keymaps = {}, -- override any of the Sidebar shortcuts below
    },
})
```

</details>

See [`:help sess-api.opts`](doc/sessionizer.txt) for all options and
`:help sess-resume` for startup rules and failure behavior.

## Commands

| Command | What it does |
| --- | --- |
| `:Sess create [path]` | Create or open a session for a directory. |
| `:Sess load [name/id/path/@mark]` | Open a saved session, or create one for an existing directory. |
| `:Sess save` | Save the current session snapshot. |
| `:Sess status` | Show the current workspace binding and session state without changing either. |
| `:Sess last` | Return to the previous session or, if none is recorded, the most recently used usable saved session. |
| `:Sess unload [target]` | Close resources owned only by that session. |
| `:Sess delete [target]` | Move a saved session to trash. |
| `:Sess delete-all` | Confirm and move all saved sessions, including pinned ones, to trash. |
| `:Sess restore {target}` | Recover a saved snapshot from trash without loading it. |
| `:Sess cleanup` | Permanently remove expired sessions from trash. |
| `:Sess sidebar [toggle]` | Toggle the sidebar without focusing it. |
| `:Sess sidebar open` | Open the sidebar without moving focus. |
| `:Sess sidebar close` | Close the sidebar if it is open. |
| `:Sess sidebar focus` | Move focus to the sidebar, opening it if needed. |
| `:Sess attention` | Open the Telescope picker for blockers and unseen finishes. |
| `:Sess diagnostics` | Show recent warnings and background diagnostics from this Neovim instance. |
| `:Sess next-blocked` / `:Sess next-done` | Focus the next blocker or unseen finish, wrapping at the end. |
| `:Sess acknowledge` | Acknowledge the completion in the currently focused live agent terminal. |
| `:Sess [context:] [query]` | Open the Telescope picker, starting in Sessions unless a prefix selects another context. |
| `:SessPickerResume` | Reopen a search offered after a failed picker action. |
| `:Sess workspace [directory]` | Open the Workspaces picker (`ws:`), or switch directly to a directory's workspace or session. |
| `:Sess worktree [target]` | Open the Worktrees picker (`wt:`), or open an exact Git target. Offers to create a worktree for an available or new branch. |
| `:Sess worktree remove` | Choose a clean, inactive linked worktree to remove. Keeps its branch and saved session. |
| `:Sess term [command]` | Start a tmux-backed terminal. |
| `:Sess recover-terminals` | Review and adopt eligible older reboot records for the current session. |

Use `:Sess pin [target]` and `:Sess rename [target] [name]` to organize sessions.
Before deleting a session, Sess shows its directory and, if known, its state:
current, active in the background, or saved only.
`:Sess delete-all` stops at the first cancellation or error and reports how
many snapshots it already moved to trash.

On Linux, Sess can restore persistent terminals after reboot. A clean Neovim
exit records which tmux panes were still running, including detached panes.
Recognized agents start fresh in their recorded directory. Sess does not
reuse saved arguments or resume conversations. If recovery skips older
records because the session device changed, use `:Sess recover-terminals`
to review and confirm eligible records. See `:help sess-agent-resume`.

Stopping a persistent terminal, on its own or during unload, keeps its history.
Deleting its session removes that history permanently, even if you restore the
snapshot later. Unload and terminal prompts show counts and offer **Review all**
when the full list does not fit. Closing the review returns to the prompt,
where Cancel is still the default.

To recover a snapshot without loading it, use `:Sess restore {target}`. Press
Tab after typing `:Sess restore` and a space to complete a name, ID, or trash
key. Use the trash key if a name or ID is ambiguous. With Telescope, you can
also browse and restore snapshots in `:Sess trash:`. See `:help sess-commands`
for details.

By default, Sess keeps trash indefinitely. Set `trash_retention_days = 30` to
permanently remove trash at least 30 days old, including existing trash. Sess
checks when you call setup or run `:Sess cleanup`.

<details>
<summary>Example keymaps for saving, picking, and switching back</summary>

```lua
vim.keymap.set("n", "<C-s>", "<cmd>Sess<cr>")
vim.keymap.set("n", "<M-s>s", "<cmd>Sess save<cr>")
vim.keymap.set("n", "<M-s>b", "<cmd>Sess sidebar<cr>")
vim.keymap.set("n", "<leader><C-^>", "<cmd>Sess last<cr>")
```

</details>

### Marks

Marks are single lowercase letters or digits. Use `:Sess mark @a [target]`
to assign one, `:Sess load @a` to jump to it, and `:Sess unmark @a` to clear it.
In the Sessions picker, `<C-b>` assigns a mark to the selected session.
Open `:Sess mark:` to browse your marks, then press `<Enter>` to jump or
`<C-d>` to clear the selected mark after confirmation.

In Normal mode, `<C-q>a` jumps to the session linked to `@a`, or assigns `@a`
to the current session if the mark is unset. To set `@a` without jumping,
press `<C-q><C-b>a`. It asks before replacing an assignment. A mark whose
session is missing still counts as assigned, so the jump shortcut won't
replace it. `:Sess load @a` only jumps; it never sets a mark.

`marks.keymaps.prefix` controls the jump shortcut; `marks.keymaps.set_prefix`
controls the set shortcut. Existing mappings for the same chord are kept.
Set `marks.enabled = false` to disable the shortcuts without disabling marks.

## Persistent terminals

Use `:Sess term` inside a session to start a shell backed by tmux, or pass a
command to run. The terminal starts in your window's working directory and
opens in a tab. Use `:vert Sess term` or `:hor Sess term` for a split instead.

By default, `:Sess term <command>` uses Neovim's `shell` and `shellcmdflag`.
Set `integrations.tmux.interactive_commands = true` to run commands in an
interactive Bash, Zsh, or Fish shell. The shell reads its usual startup files
unless you configure `custom_shell`. Startup scripts can print output or ask
for input before the command runs.

### Custom shell startup

Set `integrations.tmux.custom_shell.shell` to `bash`, `zsh`, `fish`, or the
path to one of those executables. Sess skips the normal user startup files.
It sources `script_file` first, then runs `script` in the same shell, so
functions and environment changes remain available. Both fields are optional.

```lua
integrations = {
    tmux = {
        interactive_commands = true, -- also use this setup for :Sess term <command>
        custom_shell = {
            shell = "bash",
            script_file = vim.fn.expand("~/.bashrc"), -- opt in to .bashrc
            script = [[
                gs() { git status "$@"; }
            ]],
        },
    },
}
```

If `shell` is unset, Sess ignores both scripts. These settings apply only to
new panes.

The Terminals picker (`:Sess term:`) shows the terminal icon, foreground
process (the shell when idle), status icon, and a dimmed reported path when
it fits. The preview and picker help
(`?` by default) show the full reported path separately from the session root.
Press `<C-r>` to refresh the selected terminal's path. The sidebar's tab view
shows the path when it fits, even alongside a foreground program label.
Sess dims paths so the foreground program label stays easy to scan.

For persistent terminals, tmux reports the pane's local working directory,
which may belong to a foreground program. Built-in `:terminal` buffers show
the last valid `OSC 7` report if the shell or another program emits one.
Refreshing a built-in terminal reads that last report; it does not ask the
shell for a new one. The report is a hint, not proof of the shell's current
location, even if it looks local.

In the tabline and sidebar, a persistent terminal's automatic tab label uses
the program tmux reports in the foreground (for example, `btop`). The path
is the fallback when no program name is available or tmux reports a common
shell. Manual names and agent labels still take precedence.

These details do not change editor directories, session ownership, or the
workspace. A program name is not a shell command status.

Set `terminal_follow_cwd = true` in `require("sess").setup()` to use the tmux
pane's directory in windows showing a live persistent terminal. After
`cd ~/.config` in the shell, `:e <Tab>` in those windows completes from
`~/.config`. Sess checks tmux about every half second and leaves the session
root unchanged. No OSC 7 setup is needed. tmux may report a foreground
program's directory instead of the shell's and cannot report remote paths.

| Task | How |
| --- | --- |
| Reconnect to a running terminal | Run `:Sess term:` for running terminals across saved sessions. Select a terminal and press `<Enter>`. |
| Browse output without sending input | Press `Ctrl-\ Ctrl-N` in the running terminal. Press `i` in the live scrollback to return to input. |

Terminals starts with running persistent panes and this Neovim's running
built-in terminal jobs across saved sessions. **Show completed** adds a separate
list of verified retained persistent terminals, not ended built-in jobs. It
honors the picker's command, session and path filters. In the sidebar, `<C-g>`
shows or hides completed results for the selected session; they are listed
separately from live tabs and agents. A result can be `exit 0`, a nonzero exit, a signal,
or `completed (result unavailable)`. An unavailable result does not mean
success. The Terminals picker uses status icons: `●` running, `○` idle shell,
`◇` successful exit, `!` failure or signal, and `?` unavailable result.
In the sidebar, ordinary terminals have no inline status. Inspect and the
picker preview distinguish a local Neovim job, a verified persistent tmux
workload, retained tmux history, and unavailable status. A local job does
not survive editor exit. A persistent workload survives while its tmux server
stays up. An idle shell is still live, and a finished agent turn does not
mean its process exited.

In Telescope's Terminals picker, `<C-e>` shows or hides completed results
without clearing the query, `<C-]>` opens contextual actions, and `<C-o>` shows
metadata without reading output. A selected live persistent terminal has a
cancellable asynchronous output preview. If that preview fails, refresh and
reselect the terminal to retry. For completed workloads, the preview shows only
metadata from the last listing. **Inspect** rechecks availability. Press
`<Enter>` on a completed result to open its retained output read-only without
loading its session, attaching a client, or restarting the command. A result
can still be listed if its output is unavailable.

Use contextual help for **Inspect**, **Browse output**, **Stop** and **Remove**.
Browse output opens a read-only snapshot for a running persistent terminal.
**Stop** asks for confirmation and defaults to Cancel. Both **Stop** and
**Stop and unload** keep retained history. **Remove** permanently removes
retained history and stops the workload if it is still running. Standalone
Remove is unavailable when tmux cannot prove the exact workload identity;
contextual help explains why. The existing `<C-d>` Remove shortcut, where
configured, does not bypass this check: a rejected Remove neither prompts nor
stops the workload. Separately confirmed whole-session deletion and terminal
cleanup are unchanged.

When browsing from the live terminal with `Ctrl-\ Ctrl-N` or wheel-up, Sess
starts at the captured cursor and keeps its screen row where possible.
Wheel-up also scrolls; mouse-aware applications and tmux copy mode keep
receiving wheel input.

Closing a terminal view, switching sessions, or quitting Neovim leaves the
workload running. `:Sess term` closes its view when the shell exits.
`:Sess term <command>` keeps the output visible until you press `<Enter>` in
Terminal mode. To close the view automatically for specific programs, set
`integrations.tmux.auto_close_commands = { "codex", "pi", "gitu" }`.
Sess matches the basename of the unquoted executable at the start of the
command, and only for newly created panes. Explicit commands and confirmed
stops still retain completed output in tmux.

When you reload a session, Sess reconnects running persistent terminals in
their saved tabs and splits, including unfocused splits. Splits that showed
the same terminal share one live buffer. If reconnecting fails, Sess leaves
the slot empty and reports the terminal and cause in `:Sess diagnostics`.
Once tmux is reachable again, load the same session to retry. Sess checks
ownership again; a failed probe does not prove that the workload exited
and does not trigger a replacement. Standalone history views restore as empty
slots; snapshots do not save output or scrollback position.

On Linux, reopening the same workspace after a reboot restores the last
checkpointed tabs, splits, sizes, focus, and terminal directories. Sess
reconnects surviving tmux panes. If a pane is gone and the last observed
foreground process was Pi, Claude Code, Codex, or a custom agent listed in
`agent_programs`, Sess starts a fresh instance. Otherwise, or if the agent
is unavailable or exits with a startup error, Sess opens a shell.

While a view is attached, Sess records the agent's name, not its arguments,
conversation, commands, or output. Changes after the last observation may
be missed. A normal pane exit or confirmed Stop prevents restart. Set
`integrations.tmux.restore_on_reboot = false` to disable checkpoints and
replacement launches without disabling reconnection to live panes.
**Delete and stop** (or **Delete** when no workload is running) removes
terminal history. Restoring the session snapshot does not bring it back.

Persistent terminals require the options used by tmux 3.8. Keep tmux's global
`exit-unattached` option off. Safe Stop requires Linux with pidfd support.
See `:help sess-terminals` for server selection, history limits, and platform
requirements.

<details>
<summary>Map a shortcut for live scrollback</summary>

Set `remap = true` so the shortcut calls Sess's buffer-local mapping:

```lua
vim.keymap.set("t", "<M-[>", "<C-\\><C-N>", { remap = true, silent = true })
```

</details>

### Agents in persistent terminals

Sess runs agent commands without adding flags, settings, hooks, or extensions.
Sess can detect agent status, but to resume a conversation, use your agent's
own session history or resume command in a fresh terminal.

## Telescope picker

Install Telescope and plenary.nvim, then run `:Sess`. Direct operations and the
native sidebar work without Telescope. To apply custom picker settings from
`telescope.setup({ extensions = { sess = ... } })`, load the extension with
`require("telescope").load_extension("sess")`.

| Prefix | Results | `<Enter>` |
| --- | --- | --- |
| `ss:` (default) | Sessions | Load the session or open the selected directory |
| `term:` | Running terminals across saved sessions by default | Focus or attach to a live terminal; open read-only history for an opted-in completed result |
| `ws:` | Saved directory workspaces or matching directories | Switch to the selected workspace |
| `trash:` | Deleted snapshots | Restore the snapshot without loading it |
| `agent:` | Live terminal agents | Focus the agent's terminal |
| `mark:` | Assigned session marks | Load the marked session |
| `wt:` | Git worktrees and locally known branches | Open the selected worktree or confirm creation |

Type a prefix in the picker or pass it to the command: `:Sess agent:pi` and
`:Sess agent: pi` are equivalent. Use `field=value` filters, for example
`:Sess ss: agent=pi status=working`, `:Sess ss: path=personal @a`, or
`:Sess term: npm session=frontend`. Extra text is fuzzy-matched. Prefixes and
direct subcommands complete on the command line. Unrecognized words are search
text. Exact subcommands take precedence: `:Sess status` reports state,
`:Sess ss: status` searches, and `:Sess load status` loads that named session.
With an empty query and the default sort, pinned sessions appear first. The
current session appears only if pinned. A `+` row is a directory without a
saved session. Press `<Enter>` to create and load its session, including for
directories matched by the `paths` setting.

The prompt identifies the mode and what `<Enter>` will do for the selected
row. With no matches, it suggests a next step for that mode. If an action
fails after closing the picker and Sess offers `:SessPickerResume`, run it to
reopen the same search. Sess rebuilds the results and reselects the original
item only if it still matches. It never runs the action again for you, and it
doesn't reopen on cancellation or after a completed action with warnings.

In `term:` and `agent:`, results are grouped under non-selectable workspace
headings. The current workspace appears first and is marked with `●`. Sessions
shared by multiple other workspaces appear once under **Shared workspaces**;
sessions without workspace membership appear under **No workspace**.

`:Sess workspace` opens a list-only switcher. Rows show the directory name,
parent path, and saved session count in separate columns. Detailed rows show
last use and age at the right edge when space permits. The current workspace
uses the same `●` marker as the current session (`*` with ASCII symbols).
Workspaces sort pinned-first, then by last use and name by default; they also
support the Sessions sort modes.

On a saved workspace row, `<M-p>` toggles its pin, and `<C-d>` (Insert mode) or
`dd` (Normal mode) deletes the saved workspace after confirmation. Deleting a
workspace leaves its sessions, files, and live editor state alone. If you delete
the current workspace, Sess won't automatically re-save it from the current
binding.

The other contexts use the same compact columns for names, paths, and details such as terminal
type, agent status, deletion time, or a session's mark.

Use `<Tab>` and `<S-Tab>` to cycle contexts without changing the query. In
Sessions and Workspaces, start the query with `/`, `./`, `../`, or `~/` to
browse directories. `<Tab>` or `<C-l>` completes the selected directory.
In Workspaces, `<Enter>` switches to that directory's workspace, even if it
isn't saved yet. By default, `<C-n>` and `<C-p>` select the next and previous
items in both Insert and Normal mode. Use `<C-u>` to clear the query and `<BS>`
on an empty query to return to Sessions. In Sessions, `<M-p>` (Alt+p) toggles
the selected session's pin. In Marks, `<C-d>` clears the selected mark after confirmation.
Press `?` for actions, search filters, context shortcuts, and picker keys.
Where Insert and Normal bindings differ, help lists them separately. Scroll
with `j` and `k`; press `q` or `<Esc>` to return to your previous picker mode.

`:Sess list`, `:Sess terms`, `:Sess terms all`, and the targetless
`:Sess restore` picker shortcut are gone. Use `:Sess`, `:Sess term:`, and
`:Sess trash:` instead. Colon-style search filters such as `status:working`
are now ordinary search text. See [`:help sess-telescope`](doc/sessionizer.txt)
for picker options and `:help sess-resume` for workspace switching behavior.

### Git worktrees

Run `:Sess wt:` or `:Sess worktree` from a Git repository or linked worktree
to open the Worktrees picker.
Sess looks in the current session's directory, or the editor's working
directory if there is no session. A worktree opens as a directory session
in the current workspace, not as a new workspace.

Type a branch or path to search. As in `:Sess ss:`, `●` marks the current
worktree, `○` an active one, and `·` another existing checkout. `+` marks a
branch that needs a worktree. If a valid name has no exact match, its `+` row
appears last, even if other branches match the search. The prompt shows what
`<Enter>` will do for the selected row. In narrow windows, the markers stay
visible even when the status column is hidden.

`<C-n>` and `<C-p>` move selection; `<C-r>` refreshes without clearing the
query. Git is not needed for the other picker contexts.

New worktrees default to `../<repo>.worktrees/<branch>` relative to the main
worktree. Branch names like `feat/auth` keep their subdirectories. Set
`worktree.root` to an absolute path to change the default parent, or edit the
destination when confirming. For a new branch, Sess shows the default branch
if it can determine it from local remote HEAD refs. Otherwise it asks for a
starting ref. Sess never fetches.

Without Telescope, specify a target such as `:Sess worktree feat/auth`.
In the picker, `<C-d>` requests removal. Known restrictions are shown before
removal, and Sess checks again before acting. You can also use
`:Sess worktree remove` without Telescope. Confirmations default to Cancel.
If unmodified file buffers still refer to the checkout, Sess asks a second
time and leaves those buffers open. Scratch buffers do not block removal.
Sess refuses dirty or locked worktrees, as well as worktrees used by modified
file buffers, live sessions, or running jobs. The branch and any saved Sess
snapshot are kept. See `:help sess-worktrees` for all checks.

## Lua API

See [`:help sess-api`](doc/sessionizer.txt) for return values, diagnostics,
confirmation callbacks, and agent integration. See `:help sess-hooks` and
`:help sess-events` for lifecycle callbacks.

<details>
<summary>Lua API, hooks, and event examples</summary>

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

### Hooks and events

A failing `before_transition` hook aborts the operation. Sess commits state
before running post-operation hooks and events; their failures are diagnostics,
not rollbacks.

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

Listen for lifecycle events with a `User` autocommand. Use your own augroup
rather than `SessNvimInternal`.

```lua
vim.api.nvim_create_autocmd("User", {
    pattern = { "SessLoaded", "SessCreated", "SessUnloaded" },
    callback = function(event)
        local current = event.data.current
    end,
})
```

</details>

## Development

Run the tests in isolated Neovim environments. Telescope is not required.

```sh
sh tests/run.sh
NVIM_BIN=/path/to/latest-stable/nvim sh tests/run.sh
```

Format and check Lua files with `stylua`:

```sh
stylua path/to/file.lua
stylua --check path/to/file.lua
```
