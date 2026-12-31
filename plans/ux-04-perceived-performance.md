# UX phase 4: Measure the delay users experience

## Goal

Keep typing, selection and the first key after a switch responsive as catalogs and workloads grow. Optimize only delays reproduced in a representative workflow.

Start with [runtime results](../benchmarks/RUNTIME.md), [foundation results](../benchmarks/RESULTS.md) and the [completed runtime plan](completed/performance-runtime.md). The existing attached driver verifies input, not client rendering. The real Telescope filtering profile is headless. Keep those measurements distinct.

## Measurement plan

- [ ] Follow the [benchmark instructions](../benchmarks/README.md). Record the revision, environment, dependencies, fixture sizes, warm-up, sample count and exact commands. Use isolated stores, Git fixtures and tmux servers. Run expensive jobs through the shared checks queue.
- [ ] Capture a baseline before changing code. Report median and p95 alongside errors, dropped input, redundant calls and stale results. Use the same fixture and driver for each comparison.
- [ ] Time command completion with 10, 100 and 1,000 sessions, including an external rename, a corrupt entry and a change during completion. Separate listing, sorting and filtering costs.
- [ ] Attach a UI to real Telescope. Measure open to first selectable result, keystroke to correct selection, cached preview latency and the next accepted key during delayed discovery. Record actual client rendering separately if instrumentation permits.
- [ ] Measure sidebar open and movement with agent updates, then switch live sessions with multiple worktrees and persistent terminals. Include slow and missing Git/tmux, rapid cancellation and both sidebar and notifications enabled.
- [ ] Repeat the existing soak if changes affect timers, caches or subscriptions. Compare retained memory and inactive handles across equal batches before attributing growth to a change.

## Decision rules

Treat these p95 values as provisional investigation thresholds, not existing guarantees. Reconcile them with the runtime plan and baseline before setting regression gates.

| Interaction | Investigate above |
| --- | ---: |
| Sidebar movement | 8 ms |
| Cached picker filtering | 16 ms |
| Completion | 20 ms |
| Sidebar opening | 50 ms |
| First useful picker result or ordinary live switch | 100 ms |

- [ ] For a measured bottleneck, try one change at a time: reuse candidates within one completion interaction, share overlapping status requests, or defer nonessential preview work. Reject caches without a tested freshness boundary.
- [ ] If an operation regularly exceeds 150–250 ms, evaluate delayed, nonblocking progress feedback. Cancel it on completion, failure or supersession. Avoid flicker on fast paths.
- [ ] Preserve every required save, rollback capture, identity check and short-lived attention transition. Never infer idle from a timeout. Do not change polling defaults without measuring both CPU and freshness.

## Acceptance checks

- [ ] Publish paired results in the repository benchmark notes, including regressions, missing measurements and any decision to leave code unchanged. Do not label input timing as rendered latency.
- [ ] Verify correct selection, prompt cancellation, restored layout and working directories, job identity and notification counts under load. Add deterministic regression tests for changed behavior rather than machine-specific timing assertions.
- [ ] Run affected benchmark harness checks, the queued plugin suite and StyLua checks for changed Lua files.

Next: [Onboarding and documentation](ux-05-onboarding-and-docs.md).
