# Recover agent conversations without changing agent launches

## Goal

When a Sess terminal disappears, help the user return to the conversation that was running there. Keep a surviving tmux pane whenever possible. After a verified reboot, restore an eligible shell in its saved directory as today. Offer the best available conversation through `:Sess terms recover` without replaying the old command.

**Enable passive discovery by default. Require a selection before starting an agent in the first release.** Knowing that a session file exists is different from knowing that it was the last conversation in a pane. None of the tested paths proves that across an unobserved interval on stock tmux. Keep [live status](agent-status.md) independent: `done` does not mean the user closed the conversation.

## Recovery decisions

| What Sess can establish | Action |
| --- | --- |
| The original pane and workload are still alive | Open the existing pane. Never start a second copy. |
| The original workload may still exist, or ownership changed | Block launch and explain what could not be verified. |
| The workload is gone and there is a validated, last-observed reference | Show the provider, directory, short identifier, observation time, and source. Offer **Resume** after explicit selection. |
| Several conversations fit, or only the provider and directory are known | Offer **Choose in provider**. Do not select the newest conversation or assign one candidate to several panes. |
| The provider, profile, or directory cannot be verified | Keep shell recovery independent. Show why the conversation cannot be opened. |

A same-boot server loss never starts a replacement on session load. A missing pane alone does not prove that the workload exited. Reuse the host, boot, PID namespace, tmux server, and process-generation checks in [terminal recovery](../lua/sess/terminal/agent_resume.lua). Check the saved server and workload generations, not just the pane number. A new shell restored under the same logical ID is not the old workload. Never replace a live shell, send it commands, or steal focus on load.

## Provider evidence

### Pi

- Pi 1.10.0's [session manager](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/core/session-manager.ts) writes a JSONL header with `type`, `version`, `id`, `timestamp`, and `cwd`. An isolated local probe confirmed that no file existed before the first message. Starting a new session changed the ID but left the old file intact. Pi opens and closes files as it writes, so a descriptor scan is not a reliable tracker.
- Read a bounded first line only. Validate the session type, supported format, full ID, and directory. Treat a full `--session` ID or absolute file path as evidence of the launch, not of later switches. The encoded directory name can collide; match the header's directory. Resolve custom stores only when known. Do not create a directory while probing or assume an ephemeral run has a transcript.
- Use `pi --session <validated-absolute-path>` for a selected file, or `pi --resume` to let the user choose. Recheck that the file exists and still matches immediately before launch. Do not silently drop restrictions or guess the original profile.

### Claude Code

- [The supported live listing](https://code.claude.com/docs/en/agent-view#list-sessions-as-json) is `claude agents --json`. A live interactive row can include `pid`, `startedAt`, `cwd`, and `sessionId`. Match exactly one row to a verified process generation and profile. Use the full `sessionId`, not a background job's short `id`. Recheck after the query. Do not poll private PID files: [stale IDs after `/clear` have been reported](https://github.com/anthropics/claude-code/issues/95439).
- Claude was not installed locally. Before enabling the lookup, verify the CLI's cost, trust behavior, PID semantics, and updates after `/clear`, resume, and fork. Reuse the bounded live listing from the status plan when available; the picker must work without polling.
- Offer `claude --resume <uuid>` for a user-selected reference, otherwise `claude --resume`. A missing or ambiguous row is not permission to reuse a previous ID.

### Codex

- The [app server](https://developers.openai.com/codex/app-server/) lists loaded threads, not a verified mapping from a foreground TUI process to its selected thread. The server may be shared. Do not equate an open rollout, a single loaded thread, or a child process with the current conversation. Do not start or reconfigure a server for discovery.
- Codex 0.177.4 accepts a full UUID in `codex resume <uuid>`. A UUID passed at launch is only a candidate. The [optional TUI thread ID](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/tui/src/bottom_pane/status_line_setup.rs) is display text, not authorization. Do not scrape arbitrary UUIDs from the screen. Default to `codex resume` when the mapping is unclear; never use `--last`.

### Why not rely on terminal resume reports?

[OSC 7577](https://www.superlogical.com/rex/docs/build/program-resume) carries a signed resume command. [Pi](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/modes/interactive/program-resume-reporter.ts) needs a terminal-issued token. [Codex](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/tui/src/terminal_capabilities.rs) requires a direct local terminal and excludes multiplexed sessions. Do not forward an outer terminal's token, spoof terminal capabilities, or execute a command taken from terminal output. A local Linux spot check of three Pi processes and one Codex TUI found no open session JSONL files. Neither raw terminal output nor descriptor scanning is a universal solution.

## Implementation order

1. **Ship the provider picker first.** On Linux, reuse `agent/process_probe.lua` and the verified foreground run already identified by Sess. Record only the provider, verified working directory, logical terminal ID, physical pane generation, host/boot, process identity, and last observation time. No command text, prompts, transcript bodies, environment dumps, or secrets. Start with recognized local interactive runs; exclude update, help, batch, remote, and ephemeral invocations. If launch mode is ambiguous, skip capture. Do not change `PATH`, agent arguments, configuration, or shell startup.
2. **Checkpoint independently of the UI.** Observe managed panes even with the sidebar closed or notifications disabled. Piggyback on existing discovery when possible; coalesce work across views, cap I/O, and write only meaningful changes. Sample on run changes and before detaching when safe. Do not launch an observer that outlives Neovim. On reattach, revalidate the foreground run; an observation gap makes the old reference historical. If the run changes, the user switches conversations, or a confirmed normal exit returns to the shell, retire the outdated association. A failed sample is not an exit.
3. **Keep recovery hints separate from shell eligibility.** `terminal/agent_resume.lua` currently skips entries with `entry.agent` and clears legacy fields during shell restoration. Do not put new hints there. Use a separate, versioned store keyed by session identity and logical terminal ID, bound to the observed physical generation. Preserve the existing ledger and old records unchanged. Use the catalog lock, atomic writes, and generation checks to prevent delayed samples from reviving a stopped terminal. A corrupt or unwritable hint store must not block shell restore; report the diagnostic and leave the data intact. Require a matching live or previously eligible terminal record before offering a hint. Invalidate the hint when that record is retired, and carry a prior generation forward only across a confirmed shell restore.
4. **Open a selected conversation safely.** Put eligibility and launch checks in terminal operations; keep `:Sess terms recover` thin. Recheck the selected session, host, socket, old workload, trusted executable, profile, cwd, and candidate under the lock. Refuse competing claims. Reserve before launch, then create a new managed pane using a fixed provider-specific argument vector, never a shell command string. Do not restore arbitrary flags, weaken permissions, or switch accounts. If the context cannot be reproduced safely, show instructions instead. Confirm the new pane, not an unverified conversation. A failed or uncertain launch must not retry automatically.
5. **Add exact candidates one provider at a time.** Start with Pi headers, then validated Claude live rows and explicit Codex UUIDs. Bound checks to the known project and provider store. Do not index the user's entire history. Reject traversal, symlink escapes, changed files, invalid IDs, and oversized records. Keep timestamps for display only. Provide a separate off switch for passive capture and document what is stored. Honor the existing reboot setting; never start recording terminals solely to work around an explicit opt-out. Stop, Remove, and session deletion must invalidate matching hints before a late writer can restore them.

## Gate for automatic resume

Consider it separately, per provider, only after demonstrating a current, unique reference tied to the exact run, reliable updates and clears through in-process switches and editor absence, equivalent launch restrictions, and proof the old workload is gone. Require an explicit setting before enabling unattended launches. Until then, a verified reboot restores a shell; the user chooses whether to resume an agent.

## Acceptance checks

- Run two same-provider panes in the same directory. Switch, fork, clear, and start an unsaved conversation. Repeat while Neovim is closed. No transcript may be silently substituted for another.
- Cover original-pane reattachment, observed exit, stop, remove, session deletion, same-boot server loss, verified reboot, unrelated host, PID reuse, and two editors racing to resume. Never interrupt a running workload or duplicate a launch.
- Test missing and corrupt files, a swapped path, an unsupported store, a shared Codex server, stale Claude rows, expired references, restricted launch modes, and failure before and after a reservation. Preserve shell recovery and return useful diagnostics.
- Test literal argument handling with fake executables, then verify the picker and exact resume commands against each available CLI. Record versions and leave unsupported cases open. Update README, help, and architecture docs; run the full suite and StyLua checks on changed Lua files.
