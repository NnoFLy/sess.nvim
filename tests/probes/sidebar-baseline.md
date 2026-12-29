# Persistent sidebar: pre-change baseline

Production revision: `98ecf32`, extracted with `git archive HEAD` before any production edits. The probes ran against that extracted tree, not the live worktree. Tested `/usr/bin/nvim` v0.13.0 and `/usr/local/bin/nvim` v0.14.0-dev-26+gf6ee388dae. No builds were installed.

## Reproduce

From the repository root, with the intended production tree selected:

```sh
export SIDEBAR_PROBE_REPO=/path/to/production/tree
for nvim in /usr/bin/nvim /usr/local/bin/nvim; do
  env -u VIMRUNTIME "$nvim" --headless -u NONE -i NONE -n -l tests/probes/sidebar_native.lua
  env -u VIMRUNTIME "$nvim" --headless -u NONE -i NONE -n -l tests/probes/sidebar_ui.lua
done
```

The UI probe emits JSONL (redirect stdout to keep individual traces). `SIDEBAR_PROBE_SAMPLES` changes the per-cohort trial count (default 10); `SIDEBAR_PROBE_NVIM` can select a different child executable. On the persistent implementation, set `SIDEBAR_PROBE_REQUIRE_PERSISTENT=1` to run the extra action and failure cohorts and fail on any reattachment, close, changed identity, or bad frame. Set `SIDEBAR_PROBE_TELESCOPE` and `SIDEBAR_PROBE_PLENARY` to local plugin directories to include the real Telescope select action. The explicit negative control is exempt from the identity gate but must still produce a detected bad frame.

## Attached UI baseline

Each trial seeds a separate on-disk store in a first process. A new measured process attaches a single 100×26 RGB line-grid UI and loads the origin session. The warm case primes a destination live view in the measured process; the restart-backed case checks that no destination live view exists and verifies the native source call on this revision. This is a fresh-process disk load, not a test of the `:restart` command. The source and target use distinct `EDITOR_A/B` lines and `SIDEBAR_A/B` labels. The trace starts with the completed frame immediately before an actual `<F6>` input and retains every subsequent flush through refresh settlement and a following `l` key. The probe replays line edits, repeat cells, scroll regions, clear, resize, and cursor positioning; it does not count unflushed intermediate screen edits.

**No naturally occurring missing, blank, or displaced sidebar frame was observed in the measured fixture.** On each build, the open warm and restart-backed cohorts recreated the sidebar window twice per trial, once inside outgoing disk save and once around editor replacement. They retained the sidebar buffer, final width (32) and position, and final editor focus. Example stable warm trace: sidebar window `1002 → 1003 → 1004`, buffer `7` throughout, editor focus `1000` before and after. `SessSaved` follows the first reattachment; the editor-change boundary contains the second; commit precedes `SessLoaded`, then the scheduled sidebar initial snapshot and async snapshot/render complete. A forced post-apply failure restored the origin without committing the destination, closing the sidebar three times, with zero bad flushes on either build. The separate negative control intentionally closed the pane, forced `:redraw`, then reopened: both builds showed one completed frame with no sidebar and editor text in its place, followed by a correct final frame and working key. The detector flags that intermediate frame independently of final state.

Usable-editor latency is elapsed host time from enqueueing `<F6>` until both the first valid destination display and receipt of the foreground return signal (taking the currently visible frame at that point). The longest stall is the maximum interval without a new completed frame before usability; the intentional refresh/keystroke observation window is excluded. Foreground, foreground usage-metadata I/O, and async sidebar snapshot/render spans are reported separately; async wall time is not CPU time and is not added to or subtracted from foreground time. The frame counts exclude the pre-input frame and include the following key. Timings are local observations with small samples, not a regression threshold; p95 is nearest rank (the maximum with 10 trials). These measurements do not cover terminal-heavy sessions, larger layouts, right-side UI rendering, other UI clients, or intentionally redraw-heavy user autocmds. Window identity fails independently of any visible blink; inability to reproduce a blink here is not evidence that no user can see one.

| Build | Load | Sidebar | n | Flushes | Sidebar closes | Bad flushes | Usable median / p95 (ms) | Max stall (ms) | FG median (ms) | FG usage metadata median (ms) | Async refresh median (ms) |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0.13.0 | Warm | Closed | 10 | 30 | 0 | 0 | 11.65 / 14.43 | 11.95 | 11.28 | 2.41 | — |
| 0.13.0 | Warm | Open | 10 | 40 | 20 | 0 | 10.68 / 14.74 | 11.55 | 10.18 | 1.43 | 5.93 |
| 0.13.0 | Restart-backed | Closed | 10 | 30 | 0 | 0 | 12.79 / 17.20 | 13.19 | 12.36 | 2.24 | — |
| 0.13.0 | Restart-backed | Open | 10 | 40 | 20 | 0 | 16.59 / 20.67 | 17.71 | 15.61 | 2.76 | 6.42 |
| 0.14.0-dev | Warm | Closed | 10 | 30 | 0 | 0 | 11.20 / 14.16 | 11.26 | 10.87 | 2.20 | — |
| 0.14.0-dev | Warm | Open | 10 | 40 | 20 | 0 | 11.46 / 15.53 | 11.86 | 10.96 | 1.61 | 6.75 |
| 0.14.0-dev | Restart-backed | Closed | 10 | 30 | 0 | 0 | 12.73 / 16.73 | 13.78 | 12.30 | 2.18 | — |
| 0.14.0-dev | Restart-backed | Open | 10 | 40 | 20 | 0 | 16.59 / 18.29 | 14.70 | 15.72 | 2.81 | 6.52 |

Each build also ran one negative (4 flushes, 1 bad) and one forced rollback (3 flushes, 0 bad). Async refresh completed in every successful open-sidebar trial. The local raw traces are `/tmp/sidebar-ui-{stable,dev}.jsonl` and `/tmp/sidebar-native-{stable,dev}.jsonl`.

## Native split feasibility

On **both** builds, all four split directions passed 20 alternating cross-tab moves per case (160 moves per build), over nested `vsplit` + `split` layouts. The requested outer split kept its window ID, buffer ID, dimension, destination editing focus, and nested editing topology, without `WinClosed` for the moving pane. The runs covered normal (100×30, 22-column lateral pane) and narrow (26×30, 7-column lateral pane) screens, with the source sidebar focused before each narrow move; above/below measured 6 rows. Same-tab reconfiguration retained focus and identity. The tested outer move selects the destination editing tab/window first, then calls `nvim_win_set_config(pane, { win = -1, split = side, ... })`; it does not assume that `win = -1` can name a non-current tab.

Moving the last non-floating source window into another tab refused with `Cannot move last non-floating window`, leaving state intact. User `:close` emitted `WinClosed` and invalidated the pane. External `:tabclose` also destroyed the pane: on both builds sidebar `WinClosed` came **before `TabLeave` when the editor was focused**, and **after `TabLeave` when the sidebar was focused**. Do not rely on one ordering to rescue the split from arbitrary tab destruction. This is a native capability probe, not proof of Sess persistence.

## Persistent implementation

Strict runs on both builds completed 51 operation trials each, plus one negative control per build. Each open-sidebar trial started with one attachment. Across the 31 open-sidebar operation trials and 129 completed frames per build, there were **zero sidebar closes, reattachments, changes to window or buffer identity, or detected missing, blank, or displaced sidebar frames**. Both negative controls caught the deliberately missing frame. The additional cohorts covered a failed outgoing snapshot write, a restore failure after the destination was applied, a three-command next/prev/next burst switching to a multi-tab layout with a split, the sidebar Enter action, and a real Telescope selection. Each trial checked editor focus and the following key; the disk-backed cases checked snapshot materialization.

The first release run was slower than the original baseline in several cohorts, including sidebar-closed cases. To distinguish changes in the plugin from differences between runs, the original revision and the final implementation were measured again back-to-back with the same probe and matching Neovim runtimes. Six trials per cohort (milliseconds):

| Build | Load | Sidebar | Baseline usable median / p95 | Persistent usable median / p95 | Max stall, baseline → persistent |
| --- | --- | --- | ---: | ---: | ---: |
| 0.13.0 | Warm | Closed | 14.92 / 15.53 | 14.95 / 16.50 | 11.65 → 12.71 |
| 0.13.0 | Warm | Open | 15.20 / 16.83 | 13.89 / 14.49 | 12.49 → 10.29 |
| 0.13.0 | Restart-backed | Closed | 17.39 / 17.87 | 17.87 / 18.23 | 14.86 → 15.53 |
| 0.13.0 | Restart-backed | Open | 20.55 / 20.87 | 18.96 / 19.76 | 17.76 → 16.63 |
| 0.14.0-dev | Warm | Closed | 15.34 / 15.67 | 14.16 / 16.78 | 11.83 → 12.56 |
| 0.14.0-dev | Warm | Open | 15.62 / 16.26 | 13.91 / 14.39 | 11.83 → 10.93 |
| 0.14.0-dev | Restart-backed | Closed | 17.13 / 18.98 | 17.23 / 19.66 | 15.36 → 16.29 |
| 0.14.0-dev | Restart-backed | Open | 19.95 / 22.60 | 19.21 / 20.96 | 19.46 → 17.50 |

With the sidebar open, all paired medians and longest stalls improved. With it closed, p95 and longest stalls increased by up to 1.1 ms in this sample. In the closed restart-backed trials, median snapshot I/O and validation grew by 0.55–0.66 ms, while median editor replacement fell by 0.56–0.67 ms and usage metadata changed by at most 0.12 ms. These are small local samples, not performance guarantees. Raw traces are in `/tmp/sess-release.9Uemhj/ui-*.jsonl` (strict) and `/tmp/sess-paired.mUmOC6/*.jsonl` (paired). The strict UI fixture is left-sided and 100×26; it is not a measurement of other clients, terminal-heavy layouts, or user autocmds.

## Per-tab terminal views

Run `sidebar_ui.lua` with `SIDEBAR_PROBE_TERMINAL=1` to exercise terminal creation,
tab switching, hidden-buffer reuse, and failed creation. This uses real PTYs with
an isolated tmux handshake. It forces redraws during terminal events and checks
completed frames, sidebar window identity, focus, and editing-window width.

Use `SIDEBAR_PROBE_TERMINAL_POSITION=right` for a right split and
`SIDEBAR_PROBE_TERMINAL_RESIZE=0` to isolate fixed-size switching. On the tested
0.13.0 and 0.14.0-dev builds, left-side runs including a UI width change and
fixed-size right-side runs had no missing or displaced sidebar frames.
Shrinking the UI and then forcing a `WinEnter` redraw with a right split can
hit a grid assertion on 0.13.0 or draw stale geometry on 0.14.0-dev. Native
right splits without Sess reproduce this; the resize probe keeps testing it
unless explicitly disabled.
