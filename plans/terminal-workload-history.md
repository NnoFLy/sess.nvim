# Browse live terminals and retained results

Use the [shared display contract](terminal-status-ui.md). This work can ship without attention navigation. Help users distinguish a running workload from a retained result before they press Enter.

## 1. Keep three facts separate

| Fact | Examples | What it does not prove |
| --- | --- | --- |
| Workload | running, exit 0, exit 1, signal 9, completed without a result | A running shell is not necessarily executing a command. |
| View | attached, detached, browsing scrollback, history | Detaching or browsing output does not stop the workload. |
| Agent | working, needs input, finished | A finished turn does not mean the process exited. |

Use the same workload result formatter for terminal picker entries, sidebar terminal rows, details and stop/remove confirmations. Keep a verified agent status prominent on live rows. Put secondary workload and view facts in details when space is tight. Show an explicit nonzero exit or signal distinctly from exit zero. Never imply success for a missing result. Don't synthesize shell-command icons from process liveness or exit; follow the [separate evidence requirements](terminal-command-status-and-cwd.md).

## 2. Offer retained history without changing the live list

Keep `:Sess term:` and the default `api.terminal.list` contract live-only. Propose an opt-in Completed section in the terminal picker and the same Show completed action under a sidebar session. Restrict results to the selected scope. In the sidebar, put retained results under their owner, separate from actual tab numbers and agent rows. Never count them as active agents or live tabs.

```text
Live
  pi          backend   ! needs input
  bash        backend     running

Completed
  cargo test  backend     exit 0
  make build  backend     exit 1
  worker      backend     signal 9
```

Extend inventory discovery behind an explicit request rather than removing the running-only guard in `lua/sess/terminal/inventory.lua`. Include only verified retained persistent records. Don't manufacture history for vanished built-in jobs. Reuse existing catalog diagnostics and ownership checks. Report incomplete discovery separately from an empty list. Missing output does not erase a known result.

Preserve command, session and path filters, live directory hints and full paths in details. Keep pane identity, generation and session incarnation separate from display names. Don't attach clients, change cwd, read every history buffer or start a job to populate a list.

## 3. Match actions across surfaces

| Selection | Enter | Other actions when supported |
| --- | --- | --- |
| Live persistent workload | Focus or attach | Inspect, browse output, Stop, Remove |
| Live built-in terminal | Focus existing terminal | Inspect |
| Completed persistent workload | Open retained history read-only | Inspect, Remove |

Use the same action labels, availability checks, confirmation text and failure messages in both surfaces. Preserve existing keybindings; show context-specific help rather than assigning printable keys that interfere with picker input. Reuse existing operations through the API. If history access needs a new API path, define its return values, diagnostics and failure cases before wiring either adapter.

Revalidate identity and running state immediately before an action and after confirmation. If the job ended or the pane was replaced, refresh and require a new selection rather than silently changing the action. Never restart a completed command. Stop keeps history; Remove can end a live workload and discard retained history. Keep Cancel as the default. Don't offer destructive actions on stale or unverifiable data.

## Acceptance checks

- Compare sidebar and picker labels, grouping, supported actions and details for the same live, detached, scrollback and completed cases. Verify a blocked agent remains visible inside a running shell. Test zero, nonzero, signal and unreported results.
- Confirm default lists remain live-only. Toggle completed entries in both surfaces. Check filtering, duplicate names across sessions, stale selection, missing history, corrupt records, partial discovery and pane reuse.
- Exercise cancellation and completion during confirmation. Verify history opens without attaching, rerunning or taking focus from unrelated jobs on failure. Confirm inspecting results never alters retained output or live editor state.
- Extend inventory, persistent completion, sidebar, picker provider and Telescope preview tests. Follow the [shared validation checklist](terminal-status-ui.md#acceptance-checks).
