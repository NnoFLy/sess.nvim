# Improve Pi screen status without an extension

## Goal

Make Sess.nvim more useful when Pi runs in a visible or hidden tmux pane and no native program status reaches Neovim. Improve the zero-configuration screen estimate without sending false completion notices. Start with Pi 1.10.0 on stock tmux 3.8a. Do not change how Pi starts or require users to configure anything.

This is a focused follow-up to [the agent status plan](../agent-status.md). Keep its precedence, safety, and notification contracts. Read `AGENTS.md`, the runtime agents section of `docs/architecture.md`, and `:help sess-agents` before implementing. Inspect the working tree, not just `HEAD`: the existing agent-status work may still be uncommitted. Preserve it.

## Why the current screen is ambiguous

Pi can display its input box throughout a run. Today, if Sess sees work with that box already visible, then sees the same box without the work indicator, it reports `unknown`. A quiet parent waiting for a child and a settled parent can look identical. Restoring the previous “screen changed after working” rule would bring back false `done` notices.

There is a specific reason not to trust spinner disappearance. In [Pi 1.10.0's interactive renderer](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/modes/interactive/interactive-mode.ts), `agent_end` clears the working indicator. The later `agent_settled` handler requests a redraw but does not unconditionally draw a completion marker. Retries, compaction, and queued continuations can occur between these events. [Pi's status reporter](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/modes/interactive/program-status-reporter.ts) knows more than the screen does. Do not assume its state is visible in the grid.

**Decision rule:** ship a new path to screen-derived `done` only if a positive, current Pi UI signal distinguishes a return to ready from the negative cases below. If the observations are identical, keep `unknown`. A documented negative result is preferable to a guessed completion. Improving recognition of ongoing work or explaining ambiguity can still be useful independently.

## 1. Establish what Sess can actually see

Use an isolated test project with synthetic prompts and no sensitive output. Use an existing authorized Pi installation and test environment. Confirm permission before any paid provider runs or interaction with live user sessions. Do not install extensions, change settings, or instrument the user's Pi process. If real runs are unavailable, record that gap and do not claim a marker is validated.

1. Reproduce the issue with a direct terminal as a control and a stock tmux pane as the target. Record Pi and tmux versions, terminal dimensions, visibility, and whether a native source was available. Confirm that the target actually used screen fallback with `api.agent.explain()`.
2. Trace the existing capture path: `lua/sess/terminal/tmux.lua` → `lua/sess/agent/terminal_probe.lua` → `lua/sess/agent/status.lua` → `lua/sess/agent/discovery.lua`. Compare the visible grid with the normalized regions, especially the last 25 bottom lines. A difference lost during normalization is not evidence the classifier can use. Hidden panes must use their verified live grid, not a stale buffer.
3. Collect **ordered sequences**, not just before/after screenshots. Include intermediate frames and deliberately skipped frames. Label each sequence from an independently known test outcome, not the status Sess guessed. For example, hold a test child at a controlled wait, then release it and verify that the parent continues. If settlement cannot be established independently, mark that sample inconclusive.
4. Compare the renderer's code paths with the captures. Look for positive work indicators during quiet waits, queued-input UI, retry and compaction indicators, and any ready-only UI that appears after settlement. Check whether a candidate also appears at `agent_end`, during a redraw, or in old output. Treat these as hypotheses, not rules to implement blindly.
5. Keep only minimal, sanitized fixture lines and a short table of findings in the existing plan or test comments. Preserve meaningful spacing, box characters, and wrapping. Do not commit raw terminal dumps, prompts, paths, or provider responses.

### Required comparisons

| Sequence | What the implementation must demonstrate |
| --- | --- |
| Fresh idle pane; attach to an already finished pane | No inferred completion or initial notice. |
| Work with editor visible → quiet wait → more work | Never `done`. Show `working` only with current positive evidence; otherwise retain the conservative estimate. |
| Work → tool finishes or child exits → parent continues | Neither event settles the parent. |
| Work → approval → spinner-only redraw → same editor | `blocked` while the decision is pending; preserve earlier editor evidence. No completion. |
| Work → `agent_end` gap → queued follow-up, retry, or compaction → more work | No intermediate `done`, even when the next poll misses the continuation frames. |
| Work → successful settlement, editor visible throughout | `done` only if a validated new ready signal survives normalization. Otherwise `unknown`, with a reason. |
| Work → abort or error → editor returns | Do not infer success, `cancelled`, or `failed` from the editor returning. |
| Draft edits, footer updates, resize, reflow, scrollback, title changes, or elapsed time | No completion from these changes alone. Include transcript text that imitates candidate UI. |
| Hidden pane, detach/reattach, two Pi panes in one directory, pane replacement, restart | Correct pane and run only. Never transfer an old completion or synthesize missed turns. |

## 2. Decide which evidence is safe to use

For each candidate, record its normalized region, how Pi renders it, a positive example, the nearest counterexample, and the decision. Prefer a structural UI pattern anchored to the live editor or footer over matching arbitrary words in recent output. Reject text that a previous response, user draft, or historical prompt can supply on its own.

- **Current activity:** if a verified indicator distinguishes active waits, queued work, retry, or compaction, classify that frame as `working`. It must not override a high-confidence current approval. Do not keep reporting work indefinitely just because an earlier frame showed it.
- **Return to ready:** require observed screen work, then a later complete screen in the same verified run and source, with a positive ready signal absent during work. The same editor, missing spinner, changed grid revision, new response text, stable frame count, or elapsed timeout is insufficient, alone or in combination. A marker also present on abort, error, or an intermediate pause cannot establish completion.
- **No distinguishing signal:** preserve `unknown` and the existing explanation. If useful, make the diagnostic more specific about missing native status versus an ambiguous editor. Do not add a new public status or manufacture a `done` transition just to remove `unknown`.

If no reliable new signal exists, stop the completion work here. Deliver the paired regression fixtures and findings, plus only independently supported activity or diagnostic improvements. State plainly which successful runs still cannot be detected.

## 3. Implement the smallest supported change

Write a failing regression for each demonstrated gap before changing the corresponding rule. Use the existing classifier and transition model; do not build a second detector.

| File | Responsibility |
| --- | --- |
| `lua/sess/agent/manifests.lua` | Add only demonstrated Pi UI rules. `pi` and `omp` currently share `pi_rules`; isolate Pi-specific additions so OMP does not change accidentally. |
| `lua/sess/agent/status.lua` | Derive current UI evidence from the normalized screen. Reuse `screen_regions()` and `pi_composer_visible()` where appropriate. Return bounded facts, not raw screen data or a lifecycle decision. |
| `lua/sess/agent/discovery.lua` | Keep `arbitrate()` as the only place that infers completion. Reuse the run-scoped `current.work` record. If a new observation field is necessary, update its allowlist, validation, and copy path together. Do not scan terminal text here. |
| `lua/sess/agent/terminal_probe.lua` | Change only if a real capture proves normalization discards necessary information. Preserve bounds, cache behavior, foreground verification, and live-pane sampling. |

Keep these invariants:

- Manual registrations, fresh integration reports, verified native status, and the existing high-confidence blocker override keep their precedence. Never combine native work with a screen-derived finish.
- Preserve the existing screen completion path when a genuinely new composer follows observed work. Do not weaken the ambiguous-editor guard for Pi or Codex. A temporary approval or inconclusive frame must not erase evidence that the composer was already visible.
- Reset transition history on run replacement, source change, or loss of trustworthy capture as the existing contract requires. Do not bridge a failed or stale observation to a new `done`. Repeated cached reads must not create transitions.
- Preserve screen focus dismissal, native acknowledgement, and notification deduplication. Sidebar, tabline, pickers, notifications, and `api.agent.explain()` must consume the same decision. Do not add UI-specific heuristics.
- No extensions, runtime status files, RPC, executable wrappers, provider flags, environment changes, injected keystrokes, conversation-log parsing, new tmux clients, `pipe-pane`, or additional polling timers. Do not change launch arguments or pane dimensions to obtain status.

## 4. Prove the result

- `tests/cases/agent_status_corpus.lua` and `agent_status_manifest.lua`: add paired positive and negative fixtures for each new pattern, including stale history, draft lookalikes, narrow layouts, and OMP isolation. Exercise normalization rather than feeding only preclassified results.
- `tests/cases/agent_status.lua` and `agent_status_failures.lua`: replay the ordered sequences through discovery, including skipped frames, approval overlays, reused buffers, failed probes, and repeated cached reads. Assert status, source, and the safe explanation. Use deterministic inputs, not sleeps to imply settlement.
- `tests/cases/agent_tmux_program_status.lua` or `persistent_terminal_agents.lua`: exercise a Pi-shaped live pane with empty native fields and an out-of-date hidden Neovim buffer. Check that the same grid gives the same estimate when visible and hidden, subject to focus dismissal. Verify no extra client, pipe, or geometry change.
- `tests/cases/agent_notifications.lua`: prove zero completion notices for ambiguous and intermediate sequences. If a positive completion path is added, prove one notice for a new unfocused completion, none on attachment or repeated reads, and no duplicates across views. Retain the native and integration precedence tests.
- Keep automated tests offline and independent of installed providers. Synthetic fixtures verify transitions, not real Pi compatibility. Record the separate real-run results and any unavailable checks.

## Findings: Pi 1.10.0 and tmux 3.8a

Standalone renders of Pi's `CustomEditor` and status indicator at 24 and 80
columns (24 rows, no provider) verified the border shape, not full turns.
The Neovim direct-terminal and stock tmux replays used synthetic frames.
In tmux, `api.agent.explain()` confirmed the screen source with no native
state, even in a hidden view with simulated stale buffer reads. These checks
did not cover provider-backed turns, real child waits, retry or compaction,
or live user sessions.

| Candidate | Renderer and normalized evidence | Decision |
| --- | --- | --- |
| Working indicator in the editor border | `CustomEditor.renderTopBorder()` replaces the plain top border. `── ⠋ Working ───────────` and a matching-width plain lower border survive bottom-line normalization, even when the editor line is blank. An isolated banner, a mismatched width, or a pane with later output is not the same layout. | Use the pair only as evidence the composer was already visible. Keep the existing work and approval rules. |
| Bare spinner, queued input, retry, compaction | Narrow borders can show a spinner without a label. Retry and compaction have their own labels in the renderer; draft and transcript text can contain similar strings, and a narrow layout can truncate them. | No new activity rule without end-to-end validation. |
| Plain editor after work | `agent_end` clears the working indicator. `agent_settled` can redraw the same editor without an unconditional ready marker. A skipped continuation, a quiet wait, or a successful turn can therefore leave the same normalized frame. | No new `done` path. Keep `unknown` when the screen alone cannot distinguish these outcomes. |

Before the fix, a recognized prompt after embedded work could report `done`
because the work frame had only one plain border. It now reports `unknown`,
even if an approval or quiet redraw appeared in between. Work without a
visible composer can still transition to `done` on a genuinely new prompt.

### Follow-up: quiet Pi screens

The requested display policy now supersedes the `unknown` expectation above
for quiet Pi screens. Keep Pi's `idle` estimate and the ambiguity diagnostic
without inferring completion or sending a notice. Verified native status
still takes precedence. Probe failures and Codex behavior are unchanged.

## 5. Finish and report

Update `README.md` and `doc/sessionizer.txt` if observable behavior changes. Describe screen status as an estimate and give a concrete example where `unknown` remains correct. Update `docs/architecture.md` only if ownership changes. Do not mark unrelated provider validation complete in `plans/agent-status.md`.

Run focused cases, then `sh tests/run.sh` through the repository-required `heavy` queue. Run `stylua --check` on changed Lua files and `git diff --check`. Compare formatter failures with the starting tree and avoid unrelated reformatting. Review the final diff for launch transparency, privacy, and regressions outside Pi.

Report the evidence accepted and rejected, the exact sequences that now classify differently, remaining ambiguous cases, and checks passed, failed, or unavailable. The success criterion is better detection where the screen provides evidence, **not** eliminating `unknown` at the cost of false notifications.
