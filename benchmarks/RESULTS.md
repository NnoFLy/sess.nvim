# Performance foundations results

Baseline: `4fdf32ed817f7e83b7dc60874ae92949f442c05e`. Compared with the performance-foundations working tree, using the same harness and fixtures on both sides. Host: x86-64 Linux 7.3.9 (Arch), tmpfs fixtures, Neovim `v0.14.0-dev-26+gf6ee388dae`, Git 2.56.1, tmux 3.8a. Runs used a private session store and an isolated tmux socket root per process. Each timed scenario used 30 samples; `median / p95` is in milliseconds unless noted. Work counts below were identical at median and p95. See the [harness instructions](README.md) to reproduce; the paired idle runs used `--idle-ms 1000`.

## Startup and first use

| Stage | Loader off: before → after | Warm bytecode cache: before → after |
| --- | ---: | ---: |
| Source `plugin/sess.lua` | 35.83 / 36.99 → 1.06 / 1.15 | 14.59 / 15.40 → 0.93 / 1.03 |
| Registration + setup, no restore | 39.17 / 40.20 → 27.27 / 28.27 | 16.90 / 17.71 → 10.97 / 11.49 |
| First completion after setup | 0.57 / 0.77 → 0.62 / 0.78 | 0.28 / 0.49 → 0.35 / 0.54 |
| Registration through first completion | 40.32 / 41.42 → 28.04 / 28.66 | 17.29 / 18.29 → 11.51 / 12.13 |
| First `:Sess sidebar` after setup | 4.41 / 4.80 → 11.97 / 12.37 | 2.45 / 2.60 → 6.94 / 7.48 |
| Registration through first `:Sess sidebar` | 44.30 / 45.68 → 39.26 / 40.32 | 19.44 / 20.31 → 18.01 / 18.97 |

Registration loads 1 Sess module instead of 84, meeting the <2 ms and 1–3 module targets. After setup the count is 36 instead of 88; after first completion and first sidebar it is 37 and 66, respectively, instead of 88. The first sidebar call is slower in isolation, though the cumulative path is faster. Registration plus setup still misses 10 ms in both modes. Keep focus and terminal event collection synchronous at setup rather than losing startup observations. No local Telescope/Plenary checkouts were available, so picker open/reopen timing is unavailable.

## Everyday work

| Scenario | Before → after | Work per sample |
| --- | ---: | --- |
| Unchanged sidebar, 60 stable rows (headless, probes excluded) | 13.06 / 16.83 → 0.18 / 0.32 | Row builds and buffer writes each 1 → 0 |
| Overlapping active snapshots (two sessions) | 0.37 / 0.55 → 0.26 / 0.36 | Same two requests, underlying queries 4 → 2 |
| Sequential active snapshots | 0.73 / 1.84 → 0.61 / 1.09 | Queries remain 4; completed results are not reused |
| Warm catalog, 100 sessions | 3.50 / 5.82 → 3.64 / 5.33 | Already under 10 ms; no clear timing improvement |
| Warm catalog, 1,000 sessions | 42.36 / 43.05 → 42.23 / 43.99 | No clear timing improvement |
| Catalog after one external edit, 1,000 sessions | 183.31 / 187.49 → 155.51 / 158.38 | Enumerations 3 → 1; `lstat` calls 4,007 → 1,004 |
| Synchronous Git worktree discovery | 32.74 / 35.09 → 26.16 / 27.74 | Subprocesses 5 → 4 for a standard checkout |
| Persistent terminal capture, sync → guarded async | 18.81 / 19.81 → 9.47 / 10.31 | Subprocesses 2 → 1 at the capture seam; async dispatch 4.91 / 5.52 ms |

An 80×24 RPC UI was attached for the agent cases. The client drained redraw messages without rendering them. In the **sidebar-only**, **both consumers/steady**, and **both/no-agent** cases, row builds and text writes fell from 4 to 0 per one-second window. With one status change, they fell from 4 to 1, with exactly one completion notification in both versions. Notifications alone wrote no sidebar rows. Combined steady polling still made 16 agent queries for 8 snapshot requests because its timers did not overlap; this is not the controlled same-turn case above. The open-sidebar headless idle case went from one write per window to none; the closed sidebar made no snapshot requests. Median / p95 for the longest 10 ms heartbeat delay with both consumers steady was 2.17 / 4.43 → 1.76 / 2.35 ms. This is an event-loop proxy, not next-keystroke or render latency.

## Switch and allocation profiles

| Headless switch, load return | Before → after |
| --- | ---: |
| Warm small | 6.43 / 9.62 → 5.98 / 9.16 |
| Warm large | 10.13 / 13.28 → 9.74 / 12.59 |
| Fresh inactive small | 14.79 / 15.32 → 14.47 / 14.94 |
| Fresh inactive large | 18.45 / 19.45 → 17.99 / 18.67 |
| Warm small, with live built-in terminal | 6.61 / 9.78 → 6.31 / 9.86 |
| Warm large, with live built-in terminal | 10.03 / 16.41 → 9.64 / 12.97 |

For the current large live-terminal case, inclusive layout restore was 3.51 / 3.99 ms, metadata touch 2.18 / 3.77 ms, outgoing save 1.90 / 5.21 ms, and terminal reconciliation 0.09 / 0.15 ms. These timings can overlap. An early profile that could reach the host tmux socket was discarded. The `auto_save` option controls exit, not the outgoing save on a switch; varying it would not test a different switch path. No lifecycle shortcut was justified by these profiles, and a switch budget for the busy UI-attached fixture remains open.

| Current warm request | Lua heap growth, KiB | Forced full GC after request | Measured `vim.deepcopy` time |
| --- | ---: | ---: | ---: |
| Two-session active snapshot with one agent | 38 / 50 | 1.26 / 1.34 | 0.06 / 0.08 |
| Storage metadata read, 100 sessions | 581 / 629 | 1.41 / 1.63 | 0.14 / 0.35 |
| Storage metadata read, 1,000 sessions | 5,755 / 5,762 | 7.59 / 7.91 | 1.44 / 3.54 |

Heap growth is measured with GC paused for one request; a forced full GC includes the rest of the Lua heap. Neither is a production GC pause or retained-memory measurement. At 1,000 sessions the median metadata request took 38.68 ms, versus 1.44 ms in measured deep copies. Keep defensive copies at public and per-consumer boundaries.

## Deferred

- No catalog TTL, watcher, or partial refresh across requests. Warm listing at 100 already meets its target; cross-request reuse would need a stronger freshness design.
- No polling interval changes, focus/terminal collector deferrals, or weakened Git/tmux identity checks. Native tabline probes remain independent of the shared active snapshots. Sidebar status and Git changes can still rebuild candidate rows even when the resulting buffer writes are line-local. The async preview does not change synchronous terminal APIs or open/remove safety checks.
- No real Telescope timings, client-rendered input replay, multi-repo busy fixture, persistent-tmux switch profile, or long-run retained-heap measurements. Those remain follow-up measurements under the [runtime plan](../plans/performance-runtime.md).
