# UX phase 5: Teach the first session and the recovery path

## Goal

A new user can open a project, switch to another, return and explain what will survive a restart. They can do this with default setup and without installing Telescope or tmux.

Document shipped behavior. Keep examples for proposed commands out of user-facing docs until the corresponding phase lands.

## Implementation order

- [ ] Put a short first session near the top of `README.md`. Start with `require("sess").setup()`, two existing directories and no optional dependencies. Show `:Sess load`, `:Sess load ../other-project`, `:Sess last`, `:Sess sidebar focus` and `:Sess save`. State that a snapshot does not save unsaved file contents.
- [ ] Draw one workspace containing two sessions, with tabs, a terminal and an agent. Walk through launching in A, loading B, quitting and reopening A. Contrast this with switching workspaces, launching with a file and disabling auto-resume.
- [ ] Add optional mapping examples grouped by task. Mark Telescope-only actions and show the native alternative where available. Do not register global mappings, introduce presets or add first-run popups.
- [ ] Provide short recipes for minimal, sidebar-first, Telescope-first, persistent-terminal and multi-agent workflows. Use existing settings only. Link to the precise help tags for detailed options and dependencies.
- [ ] Build a safety table for switch, save, unload, delete, restore and quit. Separate layout, unsaved edits, local jobs, persistent workloads and retained history. Explain confirmation-dependent outcomes, pinned bulk deletion, trash expiry and why restoring a snapshot does not open it.
- [ ] Add troubleshooting paths for missing dependencies, a missing directory, corrupt records and unavailable tmux. Point to `:checkhealth sess` and available diagnostics. Keep API return values, events and failure contracts in `doc/sessionizer.txt`.

## Native selection follow-up

- [ ] Test discovery with Telescope absent. First improve dependency errors with a concrete native command such as `:Sess sidebar focus` or `:Sess load {target}`.
- [ ] Evaluate a small `vim.ui.select` fallback for saved sessions and workspaces separately from documentation changes. Specify which invocations it accepts, how cancellation and stale identities behave, and how unsupported queries are reported. Do not silently reinterpret picker prefixes or change the documented missing-dependency contract without an explicit decision.

## Acceptance checks

- [ ] Follow the quick start in a clean Neovim profile with an isolated store, then repeat with Telescope. Check startup in A, switching to B and reopening A. Verify every example against the actual resulting state.
- [ ] Compare the safety table with lifecycle and terminal tests, including cancelled unload, partial failure and trash restore. Correct any example that promises more recovery than Sess provides.
- [ ] Check relative links, help tags, command names, configuration keys and optional dependency labels. Confirm mappings are opt-in and copying a recipe does not require unrelated tools.
- [ ] For any runtime change, add focused tests with optional dependencies absent and present, run the queued suite and check changed Lua files with StyLua.

Related plans: [Trust](ux-01-trust-and-consistency.md), [navigation](ux-02-everyday-workflow.md), [agents and terminals](ux-03-agents-and-terminals.md), [performance](ux-04-perceived-performance.md).
