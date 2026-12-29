# Sess performance benchmarks

This opt-in harness runs Neovim against disposable fixtures in a temporary directory. It does not read the user's Neovim config or session store. `run.py` uses Python 3's standard library and a Neovim version supported by Sess; it does not install plugins or fetch dependencies. Use trusted Sess and dependency checkouts: their Lua code runs in Neovim, not in a security sandbox. See the [foundations results](RESULTS.md) and [runtime results](RUNTIME.md) for matched baselines and comparisons.

## Run and compare

Quick smoke (one sample is useful only for checking the harness, not for estimating performance):

```sh
python3 -B -m unittest discover -s benchmarks
python3 benchmarks/run.py --samples 1 > /tmp/sess-bench-smoke.json
python3 benchmarks/run.py --samples 1 --suite switch --suite idle --idle-ms 1100 > /tmp/sess-bench-extra-smoke.json
python3 benchmarks/run.py --samples 1 --suite ui-agents --suite work-cases --idle-ms 1000 > /tmp/sess-bench-agent-smoke.json
```

A full run defaults to 30 samples per metric. On the shared benchmark host, use its single-slot queue for full runs:

```sh
heavy --dir /home/nnofly/.local/state/heavy --pool checks --slots 1 --no-skip-ci --on-timeout fail -- \
  python3 benchmarks/run.py --suite startup --suite catalog --suite switch --suite idle > /tmp/sess-current.json

heavy --dir /home/nnofly/.local/state/heavy --pool checks --slots 1 --no-skip-ci --on-timeout fail -- \
  python3 benchmarks/run.py --suite ui-agents --suite work-cases > /tmp/sess-current-agents.json

heavy --dir /home/nnofly/.local/state/heavy --pool checks --slots 1 --no-skip-ci --on-timeout fail -- \
  python3 benchmarks/run.py --suite tools --suite switch-work --suite allocations > /tmp/sess-current-profile.json
```

For a baseline, use the **same harness** and options with `--repo /path/to/baseline-checkout`. A Git archive also works: extract it outside the checkout and pass `--repo /path/to/extracted-archive --revision FULL_COMMIT_ID`. The report records whether Git identified the source and whether the benchmarked `lua/` or `plugin/` tree was dirty. The archive's revision is caller-supplied. Keep the same Neovim binary (`--nvim` or `NVIM_BIN`), machine, scratch filesystem (`TMPDIR`), suites, and dependencies for both runs; don't compare a quiet baseline with a run contending for the CPU or disk. Run results are not portable CI time limits. The harness sets `TMUX_TMPDIR` to a short, private directory for each fixture process (shared with its embedded child). Earlier reports without `environment.tmux_socket_root` could probe the host's default tmux socket; rerun those baselines with this harness. If choosing a custom `TMPDIR`, keep its path short enough for Unix sockets.

`--suite` is repeatable and defaults to `startup` plus `catalog`. `--loader off|warm-cache|both` applies to `startup` only (`both` by default). For actual Telescope results, provide local `--telescope /path/to/telescope.nvim --plenary /path/to/plenary.nvim` checkouts. Missing dependencies produce an `unavailable` entry, never a zero-duration sample. If configured plugins fail to render the known fixture, the run fails with Neovim diagnostics. No user-installed packages are discovered implicitly. Longer `--idle-ms` settings or more samples may require increasing the per-process `--timeout` (seconds). `ui-agents` uses the same observation duration and requires at least 1,000 ms; its five variants at default settings take several minutes.

## Runtime profiles

```sh
heavy --dir /home/nnofly/.local/state/heavy --pool checks --slots 1 --no-skip-ci --on-timeout fail -- \
  python3 benchmarks/run.py --suite runtime --suite runtime-busy --suite runtime-save --timeout 180
```

`runtime` replays the same typing, scrolling, buffer, and tab inputs with Sess absent, with default settings, and with the sidebar also open. It uses five active projects with two tabs, two windows per tab, and ten file buffers per project. It also measures same-session selection, tab selection, alternating and cycling active switches, return to the previous session, and first activation of a saved inactive session. Each inactive sample uses a separate process and cloned store after the active set is loaded; it is not cold startup or cold disk. Switches run under both exit `auto_save` settings. They **save outgoing state in both modes**.

`runtime-busy` uses ten active sessions across six repositories (four linked worktrees), 15 shell jobs, and eight registered agents. It includes two views of the same terminal and a four-action rapid switch packet. The jobs and agents are fixtures, not real external agent programs. This suite needs Git and a POSIX shell.

Both suites attach a 120×40 RPC UI, replay through `nvim_input`, and validate the action and a follow-up normal-mode cursor key. `action_completion_ms` measures through the first input acknowledgment; `first_usable_ms` measures through the verified follow-up key, and `next_key_ms` measures that key alone. These include the RPC driver overhead. `first_flush_ms` is the first **observed** RPC flush, which can include unrelated work; the driver does not render pixels or verify grid content in that frame. Work counts and the 5 ms event-loop heartbeat cover a short window through 25 ms after the follow-up key, not eventual quiescence. Lua wrappers count selected entry points, not all editor or OS work. Cycle rows have multiple samples per replay.

`runtime-save` profiles manual saves after no change, cursor movement, split resize, tab creation, a local CWD change, and opening a terminal. It also counts work during an outgoing switch and the managed exit dispatch with auto-save on/off. Separate timers measure live layout capture, projection to a data-only snapshot, and snapshot replacement. Replacement includes JSON encoding, validation, and the atomic write. The exit cases do not quit Neovim or publish a workspace record.

`runtime-picker` uses real Telescope in headless Neovim with both optional dependencies. It times opening a 30-session picker, filtering the prompt to 25 matches, and 20 sequential selection moves, each through the matching preview buffer. It counts session-directory scans and metadata listings in each stage. These are Telescope actions, not UI key or client-rendering measurements.

`runtime-soak` runs two consecutive headless batches: 20 active sessions, 500 switches, 100 sidebar open/close cycles, 20 shell jobs started and stopped, then all sessions unloaded. Providing `--telescope` and `--plenary` adds 100 real picker open/close cycles per batch; otherwise the picker count is zero and marked unavailable in that batch. Use `--timeout 180` or higher; `--samples` does not change the fixed batch sizes. The report includes each batch's median and p95 action time, Lua-visible libuv handles/timers, autocmds, and heap after a settling window and collection. This detects growth over these batches, not production GC pauses, private cache sizes, or pending-request counts.

## What the report measures

The JSON records the checkout, Neovim/OS/tool versions, scratch filesystem, and options. Each metric records its sample count, median, and nearest-rank p95. Timings are in milliseconds. Review counts as well as time when comparing revisions.

| Suite | Boundary and fixture |
| --- | --- |
| `startup` | Fresh headless Neovim per sample; timers exclude Neovim process startup. Separately time sourcing `plugin/sess.lua`, `require("sess").setup()` with restoration disabled, and the sum of those two stages. First completion (`:Sess lo`), first executed command (`:Sess sidebar`, through command return), and first picker open each get an independent process with registration and setup performed first. Picker samples end when the first known Sess row exists in a visible results buffer, with 1 ms polling; reopen is measured in the same process after closing. The first-use scenarios also time the whole path from sourcing the plugin to the first result. The warm-cache mode primes each case in a discarded process, verifies cache files exist, then shares just that case's bytecode cache across fresh processes. Host disk/page caches are not flushed. |
| `catalog` | One process per size (0, 100, 1,000 valid metadata records) with a priming list discarded, followed by repeated `api.session.list()`. A separate counted pass wraps selected Lua `vim.uv` filesystem entry points; counts are not all OS syscalls. Fixtures add external metadata using the target revision's record schema; only the first entry is created via the API, and listing validates every row. |
| `switch` | Small (1 tab/window/file) and large (2 tabs × 2 windows and 10 listed file buffers) layouts for two projects. Warm samples alternate between both previously loaded sessions. Inactive samples restore a saved session from a clean editor in a fresh process with a cloned store. Both report synchronous load return and a separate forced headless redraw. An additional instrumented warm pass measures inclusive time and call counts at selected exported seams (target validation, outgoing save, capture/restore, metadata touch, terminal reconcile, observer finish). Stage times can overlap, do not sum to load time, and do not itemize internal work bypassing the seams. |
| `switch-work` | Compare warm `switch` layouts with and without a built-in terminal in one session, running a disposable `sh` job. Validate that the terminal window returns and the same job stays alive. This measures a terminal-backed layout, not tmux reconnects. |
| `idle` | Optional no-agent headless fixture with the sidebar closed or open. Each sample is a fixed observation window (2.2 s by default), after a 200 ms startup settling period, with notifications disabled. Report snapshot requests, selected Lua filesystem/process/UI entry points, and the largest lateness observed by a scheduled 10 ms heartbeat (an event-loop delay proxy, not CPU time). Counts are per API entry point and can overlap; in particular a `vim.system` call can also reach `uv.spawn`. Idle probes and buffer writes are real, not mocked. |
| `ui-agents` | Fresh embedded Neovim per sample with an actual 80×24 RPC UI attached by the headless driver; no external UI or Python dependencies beyond the standard library. Two active sessions and an explicitly registered agent backed by a disposable scratch buffer in the background session. Compare sidebar-only, notifications-only, and both with the agent steady, then both with no agent or with a `working` → `done` update through `api.agent.update()` one-third into the observation. Both poll every 250 ms; discard the first 500 ms. Tabline and sidebar Git integration are disabled. Count consumer snapshot requests, underlying per-session `api.agent.snapshot_active()` calls, `rows.build_active()` calls, selected Lua buffer writes, and Sess notifications. Report the longest 10 ms heartbeat lateness as in `idle`. The timed window includes the scheduled status update where present. |
| `work-cases` | Headless work counts. The active fixture submits a picker-style snapshot and a fresh notifications-style snapshot either together or sequentially. The sidebar fixture delivers a stable 60-session snapshot synchronously to isolate refresh work from scheduling and probes. The catalog fixture atomically replaces one metadata file in a 1,000-entry store before each list and verifies the result. List timing excludes the replacement. Separate passes count underlying agent queries, row builds and buffer writes, and catalog enumerations and selected Lua filesystem calls. |
| `tools` | Synchronous Git worktree discovery in a disposable repository and capture of a running pane on a private tmux server. Time completion and count `vim.system` calls in separate passes; time async tmux dispatch when available. The tmux measurement is the capture seam, not a Telescope render. |
| `allocations` | Warm storage metadata reads at 100 and 1,000 entries and an async active snapshot for two sessions and one registered agent. Measure Lua heap growth with GC paused for one request and the duration of a forced full collection immediately afterward. These are allocation and collection proxies, not retained memory or production pause times. Time uninstrumented requests and measure inclusive `vim.deepcopy` calls and duration in separate passes. |

Loaded module counts cover `sess`, `sess.*`, and `telescope._extensions.sess*` entries in `package.loaded`. `ui-agents`, `runtime`, and `runtime-busy` attach a UI. The parent drains redraw messages without rendering them; none of those timings measure client rendering or end-to-end frame latency. The runtime suites do measure a follow-up editor key.

## Coverage limits

The registered-agent fixture exercises supported status updates, not terminal discovery, SSH/tmux or real agent processes. Poll timers can run in different turns: the combined UI variant does not guarantee overlapping probes; use `work-cases` for the controlled same-turn comparison. Lua buffer call counts do not measure RPC redraw traffic, and heartbeat lateness is a scheduling proxy, not attribution to a specific function. The runtime replay does not itemize inactive restoration stages or measure interactive Telescope filtering. The current switch implementation saves an outgoing session independently of the exit-only `auto_save` option, so the harness does not present that toggle as a switch workload. No OS page-cache controls are applied, even to fresh-process samples.
