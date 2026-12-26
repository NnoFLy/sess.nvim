# Show the same status in the sidebar, picker and tabline

## Goal and order

Users should recognize the same agent in a collapsed session, an expanded tab and a Telescope result. Changing surfaces must not change what a symbol means or which action it suggests.

1. Start here: share labels, layout rules, session counts and details.
2. [Track attention and navigate to it](terminal-attention.md) adds unseen completions, elapsed time, actions and notifications.
3. [Browse live and completed terminals](terminal-workload-history.md) can proceed independently of step 2 once the shared display rules exist.

These are proposed changes. Keep the evidence rules in [agent status](agent-status.md). The separate [shell command and directory plan](terminal-command-status-and-cwd.md) still requires a reliable command source on both backends. None of these three plans depends on solving that problem.

## One display contract

Today, `lua/sess/ui/rows.lua` formats sidebar rows, the Telescope agent provider uses raw status strings, and the built-in tabline builds its own suffix. Give all three the same pure formatter in `lua/sess/ui/`. Feed it an existing snapshot, display options and available cell width. Return styled text parts and a short form for summaries. Keep symbols in `icons.lua` and use the existing width helpers in `display.lua`. No discovery, timers, process calls or state changes during rendering.

| Agent state | Full display | Compact | Emphasis |
| --- | --- | --- | --- |
| blocked | ! needs input | ! | warning, bold |
| done | ◇ finished | ◇ | accent when unseen, muted once seen |
| working | ● working | ● | activity |
| unknown | ? unknown | ? | subdued warning |
| idle | ○ idle | ○ | muted |

Use `approval` only for a verified pending approval, and `ready` only for positive evidence that input is possible. Otherwise use the table. A quiet editor need not be ready. Finished describes the end of activity, not success. Do not reuse the previous-session marker for completion. Keep status in a distinct column from session markers. Use existing highlight groups where possible; colors alone must never carry meaning.

Keep API states and filters such as `status=blocked` and `status=done` stable. Index display labels for free-text search separately. Respect ASCII, custom symbols, highlight overrides and text-only terminal names. Disabling terminal icons must not hide agent labels. Keep process results, shell-command icons and agent status separate.

## Sidebar and picker parity

Keep the sidebar's two-line session header in both collapsed and expanded sessions. The picker keeps its single-line results. Both use the same summary, as in this example after step 2:

```text
Sidebar                              Picker
▾ project          ~/src/project     project          ! 1  ◇ 1  ● 1
  main ↑2 +1 ~3    ! 1  ◇ 1  ● 1
  ├─ 1: codex      ! approval   3m   codex   project  ! approval   3m
  ├─ 2: pi         ◇ finished   8m   pi      project  ◇ finished   8m
  └─ 3: claude     ● working   12m   claude  project  ● working   12m
```

- Keep the first sidebar line for session identity and existing metadata. Right-align the agent summary on the second line, beside Git branch and counts. When no Git summary is available, keep the directory on the left of line two as today. Never add a third line or move the counts to line one. With no agent summary, preserve the existing layout.
- On narrow second lines, reserve space for the highest-priority count, shorten the branch or directory, then drop lower-priority agent counts before Git counts. Keep both lines one navigation target. A late Git refresh must not erase the agent summary, or vice versa.
- Use the same status parts in sidebar tab and agent rows, Telescope agent results, and terminal results with a verified agent association. Never join by command, name or path. Preserve custom tab names, tree branches, picker owner context and existing selection behavior.
- Use the same summary on collapsed and expanded session headers and corresponding picker session results. Count each verified agent once, including hidden agents, regardless of tab, split or shared pane views. Show blocked, finished, then working counts; omit zeros. Once step 2 ships, count only unseen finishes. Keep idle and unknown counts in details. Distinguish loading, stale and empty snapshots. Don't start a scan per result or treat unavailable data as zero.
- Align status within each list. Drop elapsed time first, then optional info and directory, shorten long names and owner paths, then use compact symbols. Keep enough identity to distinguish rows and preserve the highest-priority indicator. Use cell widths, not byte counts. Keep full text in details. Don't reorder normal results on refresh.
- Wire Telescope through `providers.lua`, `result_display.lua` and `preview.lua`. Keep search fields independent of rendered text. Refresh by stable identity without resetting selection, query, sidebar expansion or scroll position. Reject late results for an old selection.
- Offer **Inspect** in both surfaces and propose `:Sess agent-info` for the focused agent. Share a details formatter backed by `api.agent.explain()`: agent, session, terminal, directory, full status, verified report vs screen estimate, last observation and safe reason if available. Omit unsupported fields. Show unavailable evidence honestly. Never expose raw reports, prompts or captured output in status details. Inspecting does not focus or acknowledge.

## Tabline

Propose `tabline.status_style`: `full` (current default), `compact` (symbols), `attention` (expand blockers and unseen finishes, omit quiet states) and `auto` (fit full, then compact, reserving attention markers before truncating names). Respect `show_agent_status = false` and disabled mode. Preserve native tab clicks, escaping, custom names and decorated user tablines. Do not rewrite user content to fit.

## Acceptance checks

- Drive both adapters from one fixture covering every state, duplicate views, hidden splits, missing associations, stale data and each summary count. Assert matching labels, priority, highlight roles and details, not merely two independent snapshots. Verify search by canonical status after relabeling.
- Check collapsed and expanded headers with Git present, pending, disabled and outside a repository. Refresh Git and agents in both orders. Verify that each sidebar header still has two lines, with agent counts only on line two and no change to navigation. Check that the single-line picker result shows the same summary when space permits.
- Compare wide and narrow layouts with Unicode, ASCII, icons off, long paths, percent signs and custom names. Check selection and highlight offsets after resizing and async refresh. Exercise both sidebar modes and the real Telescope picker.
- Extend sidebar, picker provider, unified picker and tabline tests. Check redraws perform no probes. For each implementation plan, update README, Neovim help and contextual key help together; update architecture docs if ownership changes. Run `sh tests/run.sh` through the project queue and `stylua --check` on changed Lua files.
