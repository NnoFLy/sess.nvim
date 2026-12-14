# Changelog

## Unreleased

- **Breaking:** `auto_resume = true` now restores workspaces by directory.
  Bare launches use the working directory at `setup()`; a single directory
  argument uses the directory opened. Workspaces remember active sessions,
  their order, and current and previous selections, while sharing the latest
  session snapshots. A first launch loads or creates the directory's session
  only in a verified startup layout; an intentionally empty workspace stays
  empty, and a failed restore does not overwrite workspace history.
- `smart_auto_load` was removed. Use `auto_resume = false` to disable automatic
  workspace restore and publication without changing manual commands or
  `auto_save`. Legacy `resume.json` is left untouched and ignored; saved
  sessions are still available.
