# UX phase 1: Make destructive actions and results trustworthy

## Goal

Before confirming, users can tell what will close, what goes to trash and what they cannot recover. Afterward, the command, sidebar and Telescope report the same outcome, including partial success.

## Implementation order

- [x] Compare delete prompts in `lua/sess/ui/sidebar.lua` and `lua/telescope/_extensions/sess/actions.lua`. Use the same live membership check for current, active but not current, and saved-only sessions. If membership is unknown, say only what is known. Show the directory alongside the name.
- [x] Separate **Stop**, **Stop and unload** and **Delete and stop** in `lua/sess/ui/terminal.lua`. Explain that stopping alone keeps history, whereas restoring a deleted snapshot cannot recover removed terminal history. Keep Cancel as the default. Preserve the existing callback decisions.
- [x] In `lua/sess/ui/unload.lua` and the terminal prompt, show totals and running jobs first. When a list is truncated, let users inspect every entry and return to the decision. Closing review must never imply approval. Revalidate targets before acting.
- [x] In `lua/sess/ui/commands/delete_all.lua`, mention pinned sessions and possible permanent terminal loss. On cancellation or failure, distinguish earlier committed deletions from untouched sessions. Give a valid recovery route after deletion, using the trash picker only when available.
- [x] Correct the snapshot-refresh failure in `lua/sess/lifecycle/unload.lua`: report that the session remains loaded and whether writes succeeded. In `ui/commands/restore.lua`, name the restored snapshot and directory and say it was not loaded. Retain the underlying errors and diagnostics.
- [x] Check both exceptions and nonzero returns from clipboard writes in both UIs. Report success only when the write succeeds.

Keep lifecycle decisions outside UI adapters. Share state classification and outcome descriptions where they differ today. Do not change deletion, persistence, hook ordering or confirmation policy to simplify the messages.

## Acceptance checks

- [ ] Exercise current, other active and saved-only targets from each applicable interface. Verify a stale selection cannot delete a replacement with the same name.
  - Replacements during confirmation are rejected. A replacement with the same name, ID, directory and creation timestamp can still go undetected if it occurs before the prompt opens.
- [x] Test 0, 10 and 11 affected resources, including a running job beyond the cutoff. Cancel during review and after review. No unapproved write, close or stop occurs.
- [x] Inject a refresh failure after saving buffers, cancel a partially completed bulk delete, and restore a trashed snapshot. Compare each message with actual editor and disk state.
- [x] Cover both clipboard failure paths. Start with `tests/cases/listing_ui.lua`, `sidebar_prompts.lua` and `delete_all.lua`; add focused lifecycle tests where needed.
- [x] Update README and Neovim help for changed prompts and recovery. Run the queued test suite and check changed Lua files with StyLua.

Next: [Everyday workflow](ux-02-everyday-workflow.md).
