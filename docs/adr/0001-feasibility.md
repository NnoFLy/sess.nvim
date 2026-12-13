# ADR 0001 feasibility results

Tested on 2026-12-07 with Neovim 0.12.7, tmux 3.8, and Python 3.14 on Linux x86-64. These probes tested the original requirements for restoring history in the live buffer and cancelling native buffer deletion. The results informed the revised contract in [ADR 0001](0001-tmux-owns-persistent-terminals.md). [Neovim 0.12.7 release](https://github.com/neovim/neovim/releases/tag/v0.12.7)

## Reproduce

From the repository root, run any probe independently with the stable Neovim executable. The probes use real PTYs, private temporary homes, and disposable sockets for both managed tmux and the unrelated outer tmux session. Each probe reports observations, including failed feasibility criteria. A zero exit status means the probe completed.

```sh
NVIM_BIN=/path/to/stable/nvim python3 tests/probes/persistent_terminal.py history
NVIM_BIN=/path/to/stable/nvim python3 tests/probes/persistent_terminal.py deletion
NVIM_BIN=/path/to/stable/nvim python3 tests/probes/persistent_terminal.py stop
NVIM_BIN=/path/to/stable/nvim python3 tests/probes/persistent_terminal.py stop-foreground
NVIM_BIN=/path/to/stable/nvim python3 tests/probes/persistent_terminal.py stop-pipeline
NVIM_BIN=/path/to/stable/nvim python3 tests/probes/persistent_terminal.py plugin
```

## Reconnection and history

The `history` probe sets tmux history to 80 lines and Neovim scrollback to 100. It produces 150 numbered lines with red bold text, underlining, and plain text. Tmux retained 97 numbered lines across the visible pane and history in the recorded run, and `capture-pane -e -S -` included style escapes. Neovim rendered the three styles distinctly on the live screen. A native search and yank for `H100` failed in both the first editor and a fresh attachment, even though tmux still held the line when checked before handoff.

The shell changed to a path containing a space. While it emitted a second wave, the probe killed the first Neovim process with `SIGKILL` and attached from a Neovim instance running inside the unrelated tmux session. The shell's PID and cwd survived, input still worked, and the fresh view's visible lines matched tmux's live pane. Tmux recorded all 45 wave markers. The new Neovim buffer recorded 12 in the observed run, with no duplicates. The count depends on redraw and attachment timing. No styled history replay and live-stream handoff has been demonstrated.

The nested client attached to the explicit private socket with the outer `TMUX` variable still set. The outer session's sentinel window survived. With two editors attached, the managed pane followed the smaller view. Resizing the outside editor from `78x24` to `42x13` made it the smaller client, and quitting it returned the pane to the nested editor's `53x16`. Resizing the nested editor to `49x15` and quitting it let the remaining outside client's `68x20` take over. Each fresh attachment started with the live screen. A shell that exited normally retained status 37 and its final output, which both current views and a fresh view could see.

## Live mouse selection handoff

Run `NVIM_BIN=/path/to/nvim python3 tests/probes/persistent_terminal.py mouse-gesture`
from the repository root. This sends SGR mouse reports through a real PTY to
Neovim attached to a managed tmux pane. The app and mapping traces are
observations, not assertions that Neovim must always lose coordinates.

With Neovim 0.13.0-dev-2257 and tmux 3.8a, a plain click left the live view
unchanged and an ordinary native drag entered tmux copy mode. A mouse-aware
app received press, drag, and release at the expected cells when the TUI
processed each event separately. When those events arrived in one PTY write,
the app instead received only a press and release, both at the final cell.

Test-only terminal mappings then withheld all three events and held a real
capture callback until after release. Presses at `(6,5)` and `(8,5)` followed
by the same drag and release both produced the same mapping trace: press,
drag, and release all reported `(14,6)`. Even with a successful capture, that
trace cannot tell which text cell started the gesture. A held successful
capture also outlived a window change, and a mismatched pane identity was
rejected by the real capture guard. These checks do not demonstrate safe
mouse replay on cancellation or failure. Sess leaves the runtime mouse
routing unchanged: this probe did not establish an exact start or safe
whole-gesture handoff.

## Buffer deletion and confirmation

The `deletion` probe records the original buffer, view, client job state, and workload PID. It attempts to cancel at specific autocmds by throwing `PROBE_CANCEL` synchronously. The managed workload survived each local buffer action. This separates loss of a Neovim view from stopping the workload.

| Route | Observed behavior |
| --- | --- |
| `:bdelete`, `:bunload`, `:bwipeout`, and unforced `nvim_buf_delete()` | A running terminal client triggered the native refusal. The buffer, view, and job survived. |
| `:confirm bdelete` typed in the TUI | The native dialog's Cancel preserved the buffer, view, and client. Yes removed the local buffer and client. The workload survived both choices. |
| Forced Ex commands on the displayed terminal buffer | `BufLeave → BufWinLeave → TermClose → BufUnload → BufDelete → BufWipeout`. A throw in `BufWinLeave` preserved the original buffer, view, and client. Throws from the three deletion events where tested could leave a valid buffer with its client already gone. |
| Forced `nvim_buf_delete()`, including `unload = true` | On a displayed terminal, the same event sequence ran. Throws at the tested events did not retain the original buffer or its client. On an already-hidden terminal, the first observed event was `TermClose`, followed by `BufUnload → BufDelete → BufWipeout`. There was no `BufWinLeave` on that route. |
| `:enew`, including with `bufhidden=wipe` | Both runs hid the terminal and left the client alive. Both emitted the same early events as displayed Ex deletion. A throw in `BufWinLeave` also blocked this ordinary hide. |
| Sess transition and unload paths | The protected editor reset hid the view and unlisted the buffer while keeping the client alive. The existing Sess unload confirmation preserved the original view and client on Cancel, and Stop removed the local buffer and tmux client. The workload in tmux survived both decisions. |
| `:qa!` | `QuitPre → ExitPre → BufWinLeave → BufUnload → VimLeavePre → VimLeave → TermClose`. The client disconnected and the workload survived. |

`BufWinLeave` gives no reliable way to distinguish deletion from hiding or exit, and hidden buffers can be deleted without it. Deletion events after `TermClose` cannot preserve the client on Cancel. No cancellation route covering forced Ex commands and the native deletion API was demonstrated. Neovim's stable source also skips the `bufhidden` unload and wipe settings while a buffer has a terminal. [Neovim 0.12.7 buffer lifecycle](https://github.com/neovim/neovim/blob/v0.12.7/src/nvim/buffer.c#L551-L575)

## Stop with retention

The `stop` probe attaches two editors to a controlled shell, writes more output than fits on the screen, then sends SIGTERM to the pane's shell PID. The shell's trap exits with status 42. Tmux retains the same pane ID, status, and history, both connected editors see the final marker, and a fresh attachment sees it too. A separate `kill-pane` removes the pane and disconnects all three clients. This demonstrates retention for the controlled workload. It leaves termination of arbitrary foreground jobs and subprocesses unverified.

## Revised prerequisites

On Linux with Neovim 0.12.7 and tmux 3.8, the revised `history` probe rendered all 97 retained markers in the original order in a separate `nvim_open_term()` buffer. Native search and yank retrieved `H100` outside the live screen, and screen attributes distinguished bold red text, underlining, and plain text. A second capture included new output while the first stayed unchanged. Opening history left the client list and pane dimensions unchanged. After the shell exited with status 37, a separate history view still contained the earlier output and the completion marker. Live reconnection, nested attachment, resizing, and local buffer deletion also passed on this combination.

The `stop-foreground` and `stop-pipeline` probes used real Neovim prompts and inspected the pane's OS process session. Cancel preserved the initiating buffer, view, client, and all running processes. After confirmation, signaling the workload's descendants before ending the shell left no live process in either test session. Tmux retained pane `%0` and recorded signal 9 in both cases. Both editors saw the pane completion and could open retained history. A separate Remove prompt preserved the pane on Cancel and disconnected both clients and removed the history on confirmation.

The `plugin` probe runs the implemented `:Sess term` and `:Sess terms` commands
on the same stable versions. A second editor inside an unrelated tmux session
discovered the terminal before a Sess save. The workload survived a normal
autosaving exit and a separate editor's `SIGKILL`. A fresh client kept the same
pane, workload, and cwd. The pane followed the smaller nested client's size.
Cancel kept both clients and the pipeline running. Confirmed Stop retained the
pane, signal 9, and output for both editors. Confirmed Remove disconnected
the remaining clients and removed its retained history.

## Local Neovim 0.13 development build

All three probes completed with `NVIM_BIN=/usr/local/bin/nvim` (`v0.13.0-dev-2257+gd6dda69f19`) and tmux 3.8. The fresh editor again matched the live screen, could not yank `H100`, and saw 12 of the 45 handoff markers without duplicates. Forced `nvim_buf_delete()` still removed the original buffer and client after an attempted cancellation. On hidden buffers, `TermClose` still came first. Nested attachment, shared resizing, normal completion with status 37, and stop with retention and status 42 also reproduced. The original history and deletion requirements failed on this build as well.

## Repository checks

- The three probes completed on stable Neovim 0.12.7. StyLua passed for the Lua probe.
- The heavy-queued suite passed all 100 cases on the local Neovim `v0.13.0-dev-2257+gd6dda69f19` build.
- The heavy-queued suite on Neovim 0.12.7 passed 98 cases. `tabline.lua:246` failed its right-sidebar alignment assertion, and `tabline_decorate.lua:52` measured the right edge at column 42 instead of 110. The probes are outside the suite's test-case directory, and the plugin's runtime files were untouched.

## Implementation checks

- All six PTY probes passed on Neovim 0.12.7 with tmux 3.8.
- After implementation, the heavy-queued suite passed all 102 cases on Neovim `v0.13.0-dev-2257+gd6dda69f19`. Neovim 0.12.7 passed 100 cases, including both new terminal cases. The same two baseline tabline assertions failed again.
- StyLua passed for the new Lua files and the changed files with a clean baseline. Its findings in `lua/sess/api/session.lua` and `lua/sess/ui/command.lua` matched the pre-implementation baseline. `git diff --check` passed.
