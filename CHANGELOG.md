# Changelog

## Unreleased

- **Changed default:** `smart_auto_load = "auto"` resumes the remembered active
  sessions for `nvim`, opens the exact project session for `nvim .` or another
  single directory, and leaves file and other explicit launches to Neovim.
  Snapshots are shared, but only bare launches can update the remembered active
  set in this mode. Set `smart_auto_load = "current"` to keep the previous
  default and its managed-exit behavior.
