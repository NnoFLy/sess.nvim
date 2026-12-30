# Persistent sidebar follow-up measurements

The baseline is `e68282a` with the sidebar fitting, crowded-open, resume readiness,
and rollback fixes applied, before any performance candidates. Each candidate
was measured separately against a copy of that production tree. The timing
pairs below used `/usr/local/bin/nvim` `v0.14.0-dev-26+gf6ee388dae`, a 100×26 RGB
line-grid UI, isolated stores, and 10 trials per cohort. Restart-backed means a
new process materialized the destination snapshot; it does not mean cold disk
caches. These are local observations, not CI thresholds. At 10 trials the
nearest-rank p95 is the maximum.

## Reproduce

Run the same harness on each tree, with the same executable and fixture:

```sh
export SIDEBAR_PROBE_REPO=/path/to/production/tree
export SIDEBAR_PROBE_FIXTURES=all SIDEBAR_PROBE_SAMPLES=10
queue=/home/nnofly/.local/state/heavy  # use your verified absolute queue path
heavy --dir "$queue" --pool checks --slots 1 --no-skip-ci --on-timeout fail -- \
  env -u VIMRUNTIME /usr/local/bin/nvim --headless -u NONE -i NONE -n \
  -l tests/probes/sidebar_ui.lua > /tmp/sidebar-ui.jsonl
```

Use `SIDEBAR_PROBE_FIXTURES=small,buffers100,buffers1000,tabs5,tabs20,nested,terminals`
to select fixtures. `SIDEBAR_PROBE_LOADS=warm,restart` and
`SIDEBAR_PROBE_SIDEBARS=closed,open` can narrow the comparison. Omit both filters
for the small fixture's negative controls and strict cohorts. Repeat with
`SIDEBAR_PROBE_COUNTS=1` for work counts and instrumented stage timings, not for
latency comparisons. The Lua buffer-list entry count measures what the API
returns to the caller, not whether each caller inspects each entry. Foreground
and scheduled refresh observations are separate; scanner, schema, decode,
read and render spans are not an additive CPU profile.

Run `tests/probes/editor_protection.lua` with the same headless flags; it
reproduces seven split closes with 201 buffers by default. For save costs, use
`python3 benchmarks/run.py --nvim /usr/local/bin/nvim --repo "$SIDEBAR_PROBE_REPO" --suite runtime-save --samples 10`
through the same queue. Set `SESS_BENCH_SAVE_BUFFERS=100` or `1000` to grow only
the listed fixture files per session (default 10); both sessions' buffers can
exist in the process. Use `--revision` when benchmarking an extracted tree.

## Corrected scaling baseline

Usable-editor median / p95 (longest pre-usable stall), in ms. The original small
fixture is unchanged. The nested layout has eight editing windows. The terminal
fixture uses the same layout with seven direct jobs per live view; a disk load
restores their slots, not the jobs. The 280 regular trials (140 open) had no bad
frames, visible host-pane reattachments, or changes in host pane window/buffer
identity. Tab retirement can close panes in tabs that are replaced.

| Fixture | Warm closed | Warm open | Restart-backed closed | Restart-backed open |
| --- | ---: | ---: | ---: | ---: |
| Small | 14.58 / 15.84 (11.89) | 10.62 / 15.03 (11.56) | 17.47 / 18.99 (16.04) | 17.54 / 20.38 (16.75) |
| 100 files | 23.39 / 27.82 (25.32) | 19.17 / 23.93 (20.82) | 27.02 / 35.36 (31.99) | 29.20 / 32.98 (30.03) |
| 1,000 files | 104.84 / 107.44 (104.85) | 101.84 / 104.14 (101.39) | 217.53 / 225.34 (221.54) | 218.87 / 234.61 (232.15) |
| 5 tabs | 15.83 / 17.47 (13.80) | 17.51 / 18.33 (15.36) | 20.43 / 23.79 (20.27) | 18.60 / 21.83 (18.86) |
| 20 tabs | 20.83 / 22.87 (19.35) | 29.16 / 33.42 (29.64) | 24.86 / 26.66 (24.09) | 33.57 / 36.67 (32.93) |
| Nested | 15.90 / 16.75 (13.43) | 13.38 / 18.25 (14.62) | 20.60 / 25.07 (20.70) | 17.51 / 22.90 (19.55) |
| Direct terminals | 13.72 / 19.82 (15.41) | 18.01 / 21.88 (17.86) | 22.95 / 25.17 (20.85) | 17.29 / 21.62 (17.77) |

Headless `runtime-save` baseline, 10 trials per action. Spans include Lua-side
measurement overhead. The 1,000-file unchanged save spent median 7.12 ms in the
new and existing byte scans together, 6.14 ms in schema checks, 0.83 ms decoding,
and 0.52 ms reading existing bytes. These spans alone do not establish that
narrowing the new-byte scan would be safe or beneficial.

| Files per session | Unchanged median / p95 (ms) | Outgoing switch median / p95 (ms) | Outgoing full lists / entries |
| ---: | ---: | ---: | ---: |
| 10 | 1.57 / 2.92 | 3.54 / 6.03 | 7 / 154 |
| 100 | 4.35 / 6.46 | 9.85 / 12.29 | 7 / 1,414 |
| 1,000 | 36.13 / 37.59 | 88.64 / 100.34 | 7 / 14,014 |

## Independent changes

All rows report before → candidate for **usable median / p95 (longest stall)**,
ms, 10 trials per side. There were zero bad frames, host-pane reattachments or
host pane identity changes across these regular pairs. Separate counts used
three trials per cohort.

| Change | Fixture and load | Usable median / p95 (stall), ms |
| --- | --- | ---: |
| Geometry | Nested, warm closed | 12.18 / 14.88 (11.87) → 12.91 / 15.39 (12.17) |
| Geometry | Nested, warm open | 13.88 / 19.38 (15.23) → 13.12 / 16.55 (12.90) |
| Geometry | Nested, restart closed | 19.79 / 25.00 (21.51) → 18.33 / 22.24 (18.70) |
| Geometry | Nested, restart open | 18.30 / 24.04 (20.18) → 18.53 / 24.36 (19.49) |
| Tab summaries | 20 tabs, warm open | 29.68 / 60.58 (57.58) → 30.04 / 35.19 (31.36) |
| Tab summaries | 1,000 files, warm open | 109.47 / 120.52 (117.32) → 101.98 / 116.54 (113.74) |
| Snapshot parse reuse | 1,000 files, warm closed | 111.34 / 121.76 (118.87) → 97.59 / 100.36 (97.59) |
| Snapshot parse reuse | 1,000 files, warm open | 107.60 / 112.05 (109.56) → 104.05 / 162.99 (158.48) |
| Snapshot parse reuse | 1,000 files, restart closed | 224.57 / 238.39 (235.41) → 214.17 / 218.21 (215.77) |
| Snapshot parse reuse | 1,000 files, restart open | 229.50 / 234.53 (231.62) → 215.00 / 228.93 (226.21) |

- **Geometry capture:** the warm nested open cohort went from 82 / 56 / 94 to
  54 / 32 / 58 foreground width / height / position reads per switch. Unchanged
  save went from 12 to 8 size reads; capture median was 0.22 → 0.16 ms, and save
  median / p95 was 1.80 / 3.26 → 1.49 / 2.95 ms. Keep for the deterministic
  work reduction, not for the small and mixed UI timing differences.
- **Inactive tab summaries:** warm open refresh copied two full inactive views
  per switch after foreground completion on both fixtures; now it copies none.
  The full copy needed for foreground restore is unchanged. Scheduled refresh
  median / p95 was 8.32 / 9.10 → 8.11 / 8.51 ms for 20 tabs and
  17.86 / 21.90 → 17.36 / 18.24 ms for 1,000 files. Keep for the reduced
  allocation and the smaller state read contract.
- **Snapshot parsing:** at 1,000 files the foreground still attempted three
  snapshot reads (two destination reads and one read-before-replace). Byte
  scans / whole-record decodes / schema validations fell from 4 / 3 / 4 to
  3 / 2 / 3 in each cohort. Cold availability checks stayed at two. With the
  sidebar closed, warm instrumented scan/decode/schema spans were about
  12.5 / 2.8 / 18.9 → 11.0 / 2.4 / 11.0 ms per measured switch; these are
  overlapping stage timings from the counting runs, not p95 controls.

The first 1,000-file warm/open reuse pair had a 163 ms tail sample. We repeated
open runs in reverse order, with the probe waiting for the first scheduled turn
before reading refresh settlement. In this repeat the large layout improved in
both load modes. The small warm repeat regressed by 2.2 ms at the median; the
small restart median was flat, with a higher p95. The small data do not establish
an improvement or isolate the source of the difference. Keep reuse for the large
fixture's repeatable savings and the bounded single-entry scope.

| Open fixture, reuse repeat | Usable median / p95 (stall), ms | Scheduled refresh median, ms |
| --- | ---: | ---: |
| Small warm | 9.49 / 12.18 (9.43) → 11.70 / 14.97 (10.90) | 6.59 → 6.49 |
| Small restart | 16.08 / 20.46 (16.74) → 15.99 / 21.63 (18.64) | 6.43 → 6.65 |
| 1,000 files warm | 107.07 / 113.61 (109.58) → 101.05 / 111.25 (108.37) | 17.73 → 15.73 |
| 1,000 files restart | 225.93 / 232.94 (229.41) → 214.72 / 223.81 (220.98) | 11.88 → 16.31 |

The large restart's longer async refresh did not erase the foreground savings.
The original large restart/open timing runs could read zero pending refreshes
before any refresh had started; they did not measure the completed async span.
The repeat includes ten completed refreshes per side. Usable latency ends at
the correct editor frame and foreground return, not after that scheduled span.

## Deferred

- **Buffer protection scans:** seven closes consistently made eight full scans
  and visited 1,608 entries (10 trials) after the correctness fixes. A close
  callback can repurpose a later window, pick a previously hidden buffer, or
  change its lifetime options. A close may itself display a different buffer
  before it destroys the window. Tracking only newly listed buffers or the
  buffers visible before a close would not preserve the current safety margin.
  No callback-free fast path was added; the plugin itself registers callbacks
  on the relevant paths. Ordinary closes still use native non-forced checks.
- **Sidebar ownership index:** the 20-tab warm open counting run spent about
  0.10 ms total in the sidebar's 38 `WinClosed` callbacks per switch. The
  buffer-exclusion predicate took about 0.18 ms at 20 tabs and 18 ms at 1,000
  files with one tab per session; the latter includes thousands of other
  ownership checks and is not the cost of scanning sidebar attachments.
  Neither result justifies adding an index with invalidation on shared-buffer
  closure and repurposing. No lookup behavior was changed here.
- **Newly encoded records:** keep the strict scanner. Schema validation alone
  does not establish the encoder's output constraints, notably UTF-8. Existing
  records are still validated before replacement. The read-reuse candidate
  does not bypass any atomic write, validation or durability checks.

## Combined run

The combined scaling run repeated all 280 regular switches (140 open, 560
open-sidebar frames and 140 completed refreshes). It observed no bad frames,
host-pane closures, reattachments, or window/buffer identity changes. The
following rows compare it with the corrected baseline; the rollout decision
uses the independent pairs above. The combined run preceded a follow-up that
only changes cancelled discovery when opening without a current pane.

| Fixture and load | Usable median / p95 (stall), ms |
| --- | ---: |
| Small warm closed | 14.58 / 15.84 (11.89) → 13.21 / 16.90 (14.05) |
| Small warm open | 10.62 / 15.03 (11.56) → 12.06 / 15.52 (11.36) |
| Small restart closed | 17.47 / 18.99 (16.04) → 14.09 / 17.25 (14.56) |
| Small restart open | 17.54 / 20.38 (16.75) → 17.99 / 21.32 (18.24) |
| 1,000 files warm closed | 104.84 / 107.44 (104.85) → 99.26 / 108.19 (105.34) |
| 1,000 files warm open | 101.84 / 104.14 (101.39) → 101.49 / 109.87 (107.17) |
| 1,000 files restart closed | 217.53 / 225.34 (221.54) → 216.92 / 223.51 (221.16) |
| 1,000 files restart open | 218.87 / 234.61 (232.15) → 216.17 / 220.58 (217.23) |

Combined headless unchanged saves were 1.80 / 3.00, 4.56 / 6.51 and
35.17 / 38.15 ms for 10, 100 and 1,000 files respectively (10 trials each).
Outgoing switch times were 3.86 / 6.33, 12.09 / 13.58 and 91.97 / 99.43 ms.
The mixed tails and higher outgoing medians do not establish an overall
save or switch speedup. Buffer protection and snapshot replacement still do
full work; the count reductions and the reversed read-reuse pair isolate the
changes more reliably than the combined timing run.

## Final acceptance

The full suite passed all 186 cases on Neovim 0.14.0-dev-26+gf6ee388dae.
StyLua and `git diff --check` passed. On that build and Neovim 0.13.0,
strict attached UI checks with Telescope and Plenary passed: per build,
23 real switches (17 open, including three Telescope switches), 69 open
frames, no bad frames or pane identity changes, and both negative controls
flagged one bad frame each. Eleven native cases, the left terminal resize
cohort, and the fixed-size right terminal cohort passed on both builds.

The right-side resize cohort still fails. On 0.13.0, Neovim aborts on
`grid_line_clear_to <= grid_line_maxcol`; on the dev build the child survives,
but the probe detects a missing or displaced sidebar at a completed frame.
This matches the [previously isolated native redraw issue](sidebar-baseline.md)
and is not counted as a pass.
