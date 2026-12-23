# Runtime performance results

These are comparisons against `e850674da024d08b00b646be37d797d143fa4deb`, the revision that finished the foundations work. [Run the same harness against both revisions](README.md#run-and-compare). Budgets in the [runtime plan](../plans/performance-runtime.md) are investigation targets, not CI assertions.

Host: x86-64 Linux 7.3.9 (Arch), tmpfs fixtures, Neovim `v0.14.0-dev-26+gf6ee388dae`, Git 2.98.0, tmux 3.8a. The attached replay and save profiles used 30 samples per timed case; cycling and preview moves contribute multiple actions per sample. Timings are **median / p95 in ms**. Both versions ran with the loader off and isolated stores and tmux socket roots. The attached replay includes the CWD fix and delayed-result identity guard. It predates the final managed-workload and late-subscriber edge-case corrections; the final checkout was smoke-tested separately.

## Attached editing

Time through the next verified key, baseline → runtime changes. The no-Sess rows are controls, not plugin improvements.

| Five projects | No Sess | Default | Sidebar open |
| --- | ---: | ---: | ---: |
| Type | 1.6 / 2.1 → 2.2 / 3.7 | 2.1 / 3.3 → 2.6 / 3.7 | 5.3 / 8.2 → 5.8 / 10.4 |
| Scroll | 1.0 / 1.5 → 1.2 / 1.6 | 1.0 / 1.4 → 1.0 / 1.6 | 1.1 / 1.5 → 1.1 / 1.3 |
| Change buffer | 1.9 / 2.4 → 2.5 / 3.6 | 2.3 / 3.4 → 2.6 / 3.9 | 2.6 / 4.2 → 2.8 / 5.7 |
| Select tab | 1.5 / 1.8 → 1.9 / 2.1 | 2.2 / 3.0 → 2.3 / 3.0 | 5.4 / 10.0 → 5.9 / 10.1 |

With ten projects, 15 jobs, and eight agents, a buffer change was **2.8 / 47.4 → 3.5 / 52.4**, and switching between two views of one terminal was **10.2 / 15.3 → 14.3 / 60.0**. Terminal-tab calls through `terminal_probe.workload` during rendering dropped from eight to zero per action; cached workload identity lookups remained and were not counted in this timed run. Eight cached job-exit checks remained via the open sidebar, with four tabline evaluations and three observed flushes on both versions. Total tabline provider work for that action was **0.4 / 1.1 → 0.7 / 1.6**, so the measured change did not improve end-to-end busy editing. The no-Sess control shifted too; these timing comparisons identify slow cases, not a causal attribution to individual changes.

## Attached switching

The table uses exit auto-save enabled; outgoing switches performed one save in both settings. An inactive destination was opened in a fresh process after preloading the fixture's active set; this is not a cold-disk measurement. The rapid packet is four accepted operations, not one switch. Heartbeat delay is a stall proxy, not a profile of individual calls. The first observed RPC flush can precede action completion, so it is not used as the completion timestamp.

| Fixture and action | Action completion | Through next key | Longest 5 ms heartbeat delay |
| --- | ---: | ---: | ---: |
| Five: already current | 0.8 / 1.4 → 0.9 / 1.1 | 1.3 / 2.0 → 1.3 / 1.6 | 0.2 / 0.7 → 0.2 / 0.7 |
| Five: same-session tab | 6.8 / 10.0 → 6.8 / 9.2 | 7.5 / 10.5 → 7.6 / 10.4 | 1.1 / 5.8 → 1.2 / 5.5 |
| Five: alternate active | 24.2 / 29.2 → 26.4 / 37.5 | 26.3 / 33.4 → 28.7 / 42.7 | 21.3 / 25.4 → 21.6 / 30.6 |
| Five: previous session | 27.4 / 32.2 → 28.1 / 39.4 | 30.0 / 35.4 → 30.7 / 47.2 | 20.8 / 24.9 → 21.8 / 30.9 |
| Five: cycle active | 24.4 / 31.2 → 26.1 / 36.1 | 26.3 / 33.3 → 27.9 / 39.5 | 20.6 / 25.4 → 21.8 / 29.8 |
| Five: first inactive | 31.8 / 38.5 → 22.8 / 34.1 | 32.2 / 38.9 → 23.3 / 34.6 | 26.1 / 30.7 → 17.4 / 30.1 |
| Busy: alternate active | 41.3 / 401.1 → 49.5 / 420.9 | 42.2 / 402.2 → 51.3 / 422.1 | 41.3 / 53.4 → 43.7 / 59.7 |
| Busy: cycle active | 81.1 / 319.8 → 87.9 / 401.7 | 81.6 / 321.5 → 89.6 / 402.2 | 43.5 / 66.1 → 47.2 / 71.2 |
| Busy: rapid packet | 216.9 / 427.2 → 252.2 / 587.0 | 222.6 / 437.0 → 252.8 / 588.4 | 48.3 / 67.5 → 55.2 / 73.3 |
| Busy: first inactive | 48.0 / 54.9 → 33.8 / 53.8 | 54.2 / 63.6 → 35.9 / 54.7 | 40.7 / 46.1 → 26.1 / 43.3 |

A warm round trip previously lost four local CWDs in the five-project fixture. Explicit tab and window selectors in live capture reduced that to zero, also eliminating the mismatches in the busy fixture. Inactive snapshot restoration had no observed mismatches. The already-current selection did not capture or save a layout; cycling used two captures, one live restore, and one outgoing save per switch. At median, five-project cycling made one `vim.system` call and five agent queries through the observation window; busy cycling made nine and six (p95: 33 and 12 on the runtime version). These counts overlap with UI background work and do not attribute switch stalls to individual commands. No lifecycle shortcut was justified by these data. Most five-project medians were within the proposed budgets; previous-session navigation was just over 30 ms, and switching p95 and the busy workload were well over budget.

With exit auto-save off, the five-project cycle was **19.3 / 31.0 → 22.6 / 37.4 ms** through the next key, and the busy cycle was **85.7 / 387.5 → 94.4 / 406.8 ms**. Both still saved the outgoing session once per switch. The two settings are separate workload runs, not evidence that disabling exit auto-save speeds up switching.

## Save profile

The headless profile found one snapshot replacement across all manual save cases, including no change. The outgoing switch also replaced one snapshot. Managed exit made one replacement with auto-save enabled and zero with it disabled. Current code did not introduce a persistence shortcut.

| State before save | Baseline elapsed | Runtime elapsed |
| --- | ---: | ---: |
| Unchanged | 1.82 / 5.41 | 1.17 / 3.51 |
| Cursor moved | 1.77 / 6.08 | 1.04 / 4.41 |
| Split resized | 1.42 / 4.96 | 1.02 / 4.00 |
| Tab created | 1.67 / 2.74 | 1.01 / 4.43 |
| Window-local directory changed | 1.47 / 5.30 | 1.05 / 3.25 |
| Terminal opened | 2.47 / 3.59 | 2.08 / 8.02 |
| Outgoing switch | 6.48 / 10.39 | 5.16 / 9.55 |
| Exit auto-save on (save dispatch only) | 1.32 / 2.09 | 1.01 / 2.52 |
| Exit auto-save off (save dispatch only) | 0.02 / 0.08 | 0.02 / 0.06 |

For an unchanged baseline save, median capture was 0.31 ms, snapshot serialization 0.19 ms (inside 0.36 ms replacement), and metadata update 0.76 ms. Three file renames accounted for 0.10 ms within those operations. The outgoing switch made two captures, two metadata updates and six renames. No workspace publication was called in these cases. As the work counts are unchanged, the lower save medians are not evidence of a persistence optimization. A save-elision scheme would need to account for every relevant layout and snapshot change; this profile does not justify one.

## Telescope

`runtime-picker` profiled real Telescope headlessly with 30 saved sessions and the two optional local dependencies. Each timed selection waited for the matching preview buffer. Opening used two session-directory scans on both versions. Prompt filtering from 30 saved sessions to 25 matches and 20 sequential moves caused no rescans on either version.

| Stage | Baseline elapsed | Runtime elapsed |
| --- | ---: | ---: |
| Open through first preview | 35.5 / 47.1 | 35.4 / 52.4 |
| Filter and verify preview | 7.7 / 21.0 | 8.8 / 22.5 |
| One selection and preview | 1.30 / 3.34 | 1.26 / 2.89 |
| Twenty selections and previews | 26.4 / 48.9 | 27.1 / 43.3 |

The median selection move is below 5 ms, but opening and filtering exceed the respective 20 ms and 5 ms targets even without a UI client. These are saved-session previews. They complement, but do not time, a cached preview in isolation, the cancellation of obsolete Git discovery, or delayed tmux preview work.

## Deterministic work counts

| Workflow and fixture | Baseline → current | What changed |
| --- | --- | --- |
| 10 tabline renders, sidebar closed, one file tab and two views of one terminal | 30 → 30 editing-window lookups; 20 → 0 job-exit checks; 20 → 0 `terminal_probe.workload` calls; 0 → 0 discovery calls | Rendering reads cached observations. The scheduled sweep shares one observation across both views and skips exited jobs. Same counts with status text enabled or disabled. |
| 10 pairs of file and terminal `label()` calls | 20 → 20 editing-window lookups; 10 → 0 job-exit checks; 10 → 0 `terminal_probe.workload` calls | The custom label adapter does not poll either. |
| Sidebar next-header on 150 sessions, including wrap | 150 → 0 rows formatted and 303 → 0 rendered lines compared per move; 0 → 0 buffer text writes | Reuse committed row positions while the view is intact. Ordinary cursor motion already does no render work; collapse still rebuilds rows once and writes once. Retains one line position per rendered row. Attached latency was not measured. |
| Invalidated Telescope worktree discovery with a held Git response | 3 → 0 obsolete follow-on Git commands | Requests cancellation of the current informational command and prevents its continuation. Lifecycle safety checks and synchronous discovery are unchanged. |
| Telescope preview burst over 20 entries | 19 obsolete captures cancelled | Regression coverage of existing cancellation; late responses cannot replace the selected preview. Hydration tests protect the query, selection, and last good rows on error. |

## Repeated-use soak

Two batches in the same Neovim process each opened 20 sessions, switched 500 times, cycled sidebar and real Telescope 100 times each, started and stopped 20 jobs, and unloaded all sessions. Both batches loaded the same saved sessions from one disposable store. These timings use headless action completion, not the next key in an attached UI.

| After settling and GC | Baseline: before → batch 1 → batch 2 | Runtime: before → batch 1 → batch 2 |
| --- | ---: | ---: |
| Lua-visible libuv handles | 2 → 102 → 202 | 2 → 102 → 202 |
| Active handles / timers | 0 / 0 → 0 / 0 → 0 / 0 | 0 / 0 → 0 / 0 → 0 / 0 |
| Autocmds | 78 → 79 → 79 | 80 → 81 → 81 |
| Retained Lua heap (KiB) | 1965 → 3776 → 4074 | 1986 → 3793 → 4842 |
| Switch median / p95 | 9.4 / 14.2 → 13.1 / 25.1 (batches 1–2) | 13.1 / 20.2 → 10.8 / 21.8 (batches 1–2) |
| Picker cycle median / p95 | 21.2 / 32.5 → 21.4 / 34.0 (batches 1–2) | 21.0 / 35.1 → 18.8 / 29.3 (batches 1–2) |

No active timer or autocmd continued to accumulate, but inactive handle counts grew by 100 every batch and retained heap rose on both versions. Switch p95 increased on the baseline and stayed roughly flat on the runtime version. The same growth pattern was already present on the baseline. Without Telescope and Plenary, the runtime variant stayed at two handles before and after each batch, and retained heap fell from 2657 KiB after batch one to 2144 KiB after batch two. This isolates the handle growth to the optional picker path in this fixture. The installed Telescope creates a status-throttle timer on each open and does not retain the returned cleanup function; that matches the count, but `uv.walk` alone does not establish ownership. This is not a leak-free result; pending requests and private cache sizes were not measured.

## Final validation

After the last identity fixes, 127 isolated Lua cases, four Python harness tests, StyLua, Ruff, and `git diff --check` passed. Five focused Lua cases also passed on Neovim 0.13. The final one-sample smoke completed 145 foundation and runtime scenarios with real Telescope, including a full two-batch soak. The expected unavailable case was notifications in headless idle; the attached notification cases ran. The final replay smoke still showed zero scoped CWD mismatches and zero `terminal_probe.workload` calls in the repeated terminal-tab render. A separate one-sample attached busy replay counted the underlying cached workload lookups: 10 → 5 during the terminal-tab action's tabline evaluations, and 11 → 7 across the whole observation window. These work counts are not part of the paired timing tables and do not establish an input-latency improvement. One-sample smoke timings are not included in the paired tables.

## Unfinished measurements and trade-offs

- The runtime UI driver measures input and a verified next key, not client-side rendering. The real Telescope filtering profile is headless; it does not time the next key in an attached picker or isolate cached preview latency.
- No adaptive polling defaults changed. The final fixed-interval `ui-agents` smoke observed eight agent queries for sidebar-only and eight for notifications-only, 16 with both, and one notification on the registered agent completion case. That fixture does not test adaptive intervals or real tmux workloads. Adaptive CPU/freshness trials, coverage of short status transitions at different intervals, and costs with slow or unavailable tools remain open.
- Persistent tmux status can still require a synchronous pane sample outside redraw. A delayed or failed read must not be interpreted as clean/idle or as permission to discard a job. No cross-worktree cache was introduced without evidence on sharing and invalidation. The picker cancellation regression covers delayed Git work, not general delayed tmux status or its input latency.
- No save was skipped. In particular, cursor/layout/CWD/terminal changes are meaningful even without modified file contents. A warm switch's additional capture is for rollback after outgoing observers can change the editor; do not reuse the earlier save capture across that boundary.
