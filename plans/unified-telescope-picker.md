# One Telescope picker for Sess

## Goal

Bind one key to `:Sess`. Type `frontend` to find a session, then press `<Tab>` to find its terminals without retyping the query or reopening Telescope. Type a prefix to jump directly to any of six contexts: sessions, terminals, workspaces, trash, agents, or marks.

All six contexts are in scope. Start in sessions, not a mixed list. Opening the picker, typing, switching contexts, and previewing results must never change editor or persisted session state.

## Contexts

| Prefix | Results and search fields | Preview | `<Enter>` |
| --- | --- | --- | --- |
| `ss:` | Saved sessions, with field filters, mark shorthand and sorting | Existing session preview | Load the session |
| `term:` | Running terminals across sessions, by command and owner | Available output and owner | Attach to the selected terminal |
| `ws:` | Saved workspaces, by anchor directory and member sessions | Ordered members and current selection, including an explicit empty state | Switch to the saved workspace |
| `trash:` | Deleted snapshots, by session name, original directory and deletion time | Snapshot identity, path and deletion time | Restore that snapshot without loading it |
| `agent:` | Live coding agents, by tool, status and owning session | Status, session and terminal details | Focus the agent's live terminal |
| `mark:` | Assigned session marks, by mark, session name and directory | Mark and target session | Jump to the marked session |

Use the existing session and terminal actions, including their confirmations. Offer mark editing through the existing mark manager. Don't add workspace deletion, permanent trash removal, agent termination, or conversation recovery to this picker. A key that's unavailable in the current context must never trigger an action from the previous one.

## Prompt and search grammar

Start in Sessions. There is no mixed “All” context. Use the same grammar for initial command queries and text entered in Telescope:

- A recognized leading `context:` selects a view. Consume the prefix and optional following whitespace. Both `agent:pi` and `agent: pi` open Agents with the query `pi`. Unknown or incomplete prefixes in the picker are ordinary text.
- Use `field=value` for filters. In Sessions, `agent=pi status=working` finds sessions with working Pi agents. Support `path=personal` and the `@a` mark shorthand. In Terminals, `term: npm session=frontend` narrows the search by owner. In Agents, `agent: status=working` filters live agents. Don't support legacy colon filters.
- Apply supported filters together and fuzzy-match the remaining text. Keep unsupported fields as literal search text. Preserve the editable query across context changes and interpret it using the destination's fields. Never treat a query as an editor or shell command.

Show the active context as a fixed prompt label, separate from the editable query. Typing or pasting `term: frontend` produces `Terminals ❯ frontend`; only `frontend` is editable. Recognize a new prefix at the start of the query in any context. Cycling changes the label and provider without rewriting the query.

| Key | Behavior |
| --- | --- |
| `<Tab>` / `<S-Tab>` | Cycle forward/backward in table order, wrapping even during directory browsing |
| `<C-l>` | Complete the selected directory with a trailing slash in session directory browsing |
| `<C-u>` | Clear the query without changing context |
| `<BS>` | Return to Sessions when the query is empty; otherwise edit normally |
| `<CR>` | Activate the selected row using the current context's action |

Keep one picker open. On context change, clear stale results and preview immediately, reset selection, and discard late updates from the previous context. On refresh within a context, preserve selection by stable identity when possible. Show a short help hint; help lists the six prefixes and the active context's filters and actions.

## Command surface

Use one picker entry point: `:Sess [context:] [query]`. This is a breaking change. Remove the old picker commands and separate picker entry points without aliases or compatibility shims.

| Command | Behavior |
| --- | --- |
| `:Sess` or `:Sess frontend` | Search sessions, optionally with an initial query |
| `:Sess ss: status=working` | Search sessions with a filter |
| `:Sess term: npm` | Search running terminals across sessions |
| `:Sess ws:` | Browse saved workspaces |
| `:Sess trash: frontend` | Search deleted snapshots |
| `:Sess agent: pi` | Search live agents |
| `:Sess mark: a` | Find assigned marks |

Dispatch exact direct subcommands before interpreting an unprefixed query. For example, `:Sess save` saves; `:Sess ss: save` searches for “save”. Keep direct operations such as `:Sess load frontend`, `:Sess workspace {directory}`, `:Sess restore {target}` and `:Sess mark @a` independent of Telescope. Require the directory for `:Sess workspace`; point users to `:Sess ws:` when it is missing. Remove `:Sess list`, `:Sess terms` and `:Sess terms all` as commands. There is no implicit current-session terminal scope.

Complete direct subcommands and context prefixes at the command line. Load Telescope only for picker requests. If unavailable, explain the dependency without affecting direct operations or the native sidebar.

## Implementation sequence

1. **Define routing and search.** Write table-driven tests for command dispatch, all six prefixes, filter parsing, directory paths and cycling. Keep prompt state and parsing independent of Telescope. Replace colon filters rather than adding a second parser for old syntax.
2. **Build the shared picker around Sessions.** Reuse search, layout, preview, actions and help in `lua/telescope/_extensions/sess/`. The picker owns the fixed label, editable query, refreshes and mappings. Each provider supplies rows with stable identities, supported filters, previews and actions. Move directory completion to `<C-l>`.
3. **Connect Terminals and Workspaces.** Reuse terminal discovery and attachment and the directory-workspace listing and switch APIs. Follow `plans/completed/directory-workspaces.md`; don't introduce a second workspace store or switch path.
4. **Add Trash, Agents and Marks.** Reuse restore, live-agent discovery/navigation and mark resolution. Expose missing read-only queries through the API rather than reading storage or inspecting jobs in Telescope.
5. **Replace picker entry points and document the change.** Update dispatch and completion in `lua/sess/ui/command.lua`, remove obsolete picker adapters and update their callers. Update README keymaps, `doc/sessionizer.txt` and picker ownership in `docs/architecture.md`. Document the removed commands, new filter syntax and keybindings.

## Safety and failure cases

- Resolve the selected identity again before acting. A terminal or agent can exit, a mark can move, and a snapshot or workspace can disappear while the picker is open. Report the change and refresh rather than acting on the next row or a same-named replacement.
- In particular, a vanished saved workspace must not fall through to the direct directory command's create-on-miss behavior. A moved mark must not silently open a different session. Restore by snapshot identity, not display name.
- Keep validation, confirmations, transition guards, persistence and diagnostics in the existing lifecycle/API paths. Don't unload sessions, discard modified buffers, stop jobs or overwrite records as a side effect of switching views.
- Distinguish no matches from a failed listing. Show valid rows alongside diagnostics for corrupt records. A preview failure should leave navigation usable. Release any picker-owned timers, subscriptions and preview resources on context change or close.

## Acceptance checks

- [ ] Reach all six contexts by typing, pasting and cycling in both directions. The fixed label changes while `frontend` survives a full cycle in the same picker window.
- [ ] `agent:pi` and `agent: pi` produce identical agent results. `agent=pi` filters sessions. Test combined filters, mark shorthand, unsupported fields and custom sorting.
- [ ] During directory browsing, `<Tab>` switches contexts and `<C-l>` completes paths. Verify query clearing, empty-query backspace and context-specific help.
- [ ] Each view previews and activates the intended row, including duplicate labels. Switching views cannot leave a destructive mapping active.
- [ ] Test initial queries, completion, direct command precedence and removed shortcuts. Verify missing Telescope affects only picker requests.
- [ ] Simulate stale selections, delayed previews, corrupt data, cancelled confirmations and failed saves. Verify no unintended writes, lost live state or leaked callbacks.
- [ ] Run focused regression tests, the full `sh tests/run.sh` suite through the project checks queue, and `stylua --check` on changed Lua files. Smoke-test prompt editing and live switching in Neovim with Telescope installed.
