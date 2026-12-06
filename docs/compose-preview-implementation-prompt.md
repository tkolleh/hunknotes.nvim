# Implementation Prompt: Two-Buffer Compose Pane for hunknotes.nvim

You are implementing a feature in the Neovim plugin **hunknotes.nvim**
(`/Users/tkolleh/ws/hunknotes.nvim`, pure Lua, mini.nvim-inspired style). Work
in that repository. The diff engine is **DiffBandit**
(`/Users/tkolleh/ws/diffbandit.nvim`): consume it only through
`require('diffbandit')` getters and `User` events; never emit engine events and
never re-implement diffing.

## Read first (in this order)

1. `AGENTS.md` — project conventions, data safety, domain model, commands.
2. `specs/hunknotes-compose.allium` — the behavioral spec (authoritative).
3. `docs/compose-preview-plan.md` — the implementation plan (this prompt condenses it).
4. `GLOSSARY.md` — canonical domain terms.
5. `lua/hunknotes/browser.lua` (2281 lines), `lua/hunknotes/compose.lua` (135 lines).

Validate the spec tooling works: `just spec` (allium check), `just spec-analyse`.

## Current behavior (empirically validated — the baseline you are changing)

- Today there is **one persistent compose buffer per runtime**; it holds
  drafts only. During `j`/`k` navigation the compose pane shows **nothing** —
  no preview exists.
- `:w` in the compose buffer writes to the DB **synchronously** (short-lived
  `duckdb` subprocess); the list pane then auto-refreshes with the new entry
  and focus returns to the list. This path must keep working unchanged.
- Leaving the compose pane (any window/buffer switch) currently does
  **nothing** to the draft — no save, no cancel. Save-on-leave (below) is the
  new behavior that closes this gap.
- **Follow** (150 ms debounce) pans the diff to the highlighted note, but only
  in **docked** list windows — never in the standalone home browser.
- The `p` **detail pane** shows the selected note plus same-target siblings
  and follows selection. It stays untouched.
- List rows truncate to one display line; the preview must render the
  **complete** multiline text.

## Goal

The browser's right-most **compose pane** gains a preview of the highlighted
note during list navigation, while keeping its add/edit role. Two buffers
alternate inside the **same compose window**:

1. **Persistent read-only scratch preview** (`buftype=nofile`,
   `modifiable=false`, `bufhidden=hide`, filetype `hunknotes-preview`) — renders
   the **complete** text of the note under the list cursor, re-rendered on
   every list `CursorMoved`. Header row → fixed `"No note selected"` placeholder.
2. **Ephemeral editable draft** (`buftype=acwrite`, `bufhidden=wipe`, filetype
   `hunknotes-compose`) — created fresh on every `i` (add, empty body) / `e`
   (edit, full body), carries `BufWriteCmd`/`TextChanged`/`TextChangedI`/`<Esc>`
   bindings, closed on every exit path.

`runtime.preview_buf` is new; `runtime.compose_buf` becomes **the live draft
buffer or nil**. Every compose window (home + each dock) shows the preview
when idle and the same live draft while drafting.

## Confirmed exit semantics (do not deviate)

| Exit | Behavior |
|---|---|
| `:w` in the draft | Save and close; focus returns to the list. |
| **Leaving the draft buffer (`BufLeave`)** | **Save and close a dirty draft, no prompt.** Empty drafts and unchanged edits close silently with no durable write. Focus proceeds to the author's destination — never hijacked back to the list. |
| `<Esc>` in normal mode in the draft | **Abandon and close without saving**, even when dirty. The first `<Esc>` from the initial Insert mode only leaves Insert; a second abandons. |
| `q` (browser close) with a live draft | **Abandon and close without saving**, even when dirty; disposal discards the draft. |
| Review close | Preserve the live draft and its hidden buffer; no save. Re-dock shows it again. |

- **Dirty** = `body ~= "" and (editing_note == nil or body ~= editing_note.text)`.
- A failed save on the leave path keeps the draft open and reports the error;
  it never appears as a saved note.
- **Leave-save suppression:** all explicit close paths (`:w`, `<Esc>`, `q`,
  disposal) set a runtime flag making the `BufLeave` handler a no-op, so
  teardown never triggers an accidental save.
- After any draft close, the preview re-renders from the list cursor's
  **current** row (not the pre-draft note).
- To abandon without navigating away: clear the body and leave, or press `<Esc>`.
- List-buffer wipeout is a plain disposal and never saves.

### Why these semantics (decision rationale)

- **Save-on-leave, no prompts:** navigation is the common exit and accidental
  progress loss was the original complaint. Automatic save removes the loss
  without a modal prompt; `<Esc>` and `q` remain intentional abandon paths,
  so no prompt is needed anywhere.
- **Skip write on unchanged edits:** writing would bump `modified_at` and
  re-order the note to the top of the recency list for a no-op edit.
- **Empty closes silently:** an empty draft has no note to save. This also
  makes "clear the body and leave" the documented discard-by-emptying path.

## Suggested implementation order

1. **Stage 1 — preview only:** `preview_buf` + `sync_preview`; drafts still
   use the persistent compose buffer. Acceptance: `j`/`k` preview works
   headless; all existing suites pass.
2. **Stage 2 — ephemeral drafts:** `open_draft`/`close_draft`,
   swap-before-delete, per-draft attach, `BufLeave` save-on-leave, leave-save
   suppression. Acceptance: save/abandon/empty-save behavior matches the exit
   table; no window is ever destroyed by a draft close.
3. **Stage 3 — multi-dock + disposal + review close.**
   Acceptance: live_browser stage-5 flows pass; a live draft survives review
   close hidden.
4. **Stage 4 — docs + new specs + live harness**, all gates green.

## Hard constraints (verified empirically — violating them breaks the UI)

1. **Swap-before-delete.** `nvim_buf_delete` on a buffer displayed in a window
   **closes that window**. `close_draft` must first `nvim_win_set_buf` every
   compose window back to `preview_buf`, then delete the draft.
2. **`noautocmd` swaps** (`noautocmd call nvim_win_set_buf(win, buf)` —
   mini.files precedent): suppress `BufEnter`/`BufLeave` noise from third
   parties; react only through your own buffer-local autocmds.
3. **Fill-before-show.** Set the draft's body before swapping it in.
4. **`bufhidden=wipe`** on the draft as a leak safety net.
5. **Scheduled deletes in leave contexts:** when a delete could run during a
   redraw or `BufHidden`/`BufWinLeave` callback, `vim.schedule` it (E937:
   "attempt to delete a buffer that is in use").
6. **Buffer-local bindings die with the buffer** (verified): no manual
   teardown of draft autocmds/keymaps is needed; never attach them to the preview.
7. **Minimal filetypes** on preview/draft — no treesitter/syntax (per-line
   `FileType` handlers have caused >1 s swaps: mini.files #1151).
8. **Preview is never editable** and never seeds a draft: `i` always starts
   empty; `e` always prefills.

## Implementation map

### `lua/hunknotes/browser.lua`

| Site (approx. line) | Change |
|---|---|
| `snapshot` (~L780) | Expose `preview_buf`; `compose_buf` is draft-or-nil |
| `cleanup_runtime` (~L918–939) | Close live draft (if any) + delete preview after windows close |
| help effect (~L1174) | `"compose"` targets the draft when live, else preview |
| `compose_focus` effect (~L1187) | `open_draft(runtime, pane)` |
| `note_saved` / `compose_cancelled` (~L1193) | `close_draft(runtime, "list")` |
| `ensure_buffers` (~L1601–1606) | Create the **preview** (read-only); no persistent compose buffer |
| `open_home` compose window (~L1623–1630) | Show `preview_buf` |
| `create_dock` / `revalidate_dock` (~L1657, ~L1686, ~L1716) | Window shows preview when idle, draft when live |
| `install_mappings` (~L1773–1780) | List-buffer maps only; compose maps move into `open_draft` |
| `install_autocmds` → `compose.attach` (~L1972–2001) | Attach per draft inside `open_draft` |
| `CursorMoved` (~L2002–2012) | Add `sync_preview(runtime)` next to `sync_detail` |
| `WinClosed` dock check (~L2056) | Accept preview-or-draft as the displayed buffer |
| `ClosingNotesBrowser` | Abandon any live draft (no save) before disposal; suppress leave-save during teardown |

New helpers:

- **`sync_preview(runtime)`** — same selection path as `sync_detail`
  (`M.selected_note` on the active pane's list window). Guard:
  `runtime.state.draft == nil` and `config.browser.preview ~= false`. Render
  `compose.lines(note.text)` into `preview_buf` (flip `modifiable`, as
  `sync_detail` does); no selection → `{ "No note selected" }`. Skip when the
  highlighted note is unchanged (track last rendered note id +
  `modified_at ?? created_at`); `set_lines` only when the text differs.
- **`open_draft(runtime, pane)`** — create the acwrite buffer (`make_buffer`
  with `bufhidden=wipe`), `compose.attach` it, install close/help/`<Esc>`
  mappings, fill body, then `noautocmd`-swap **every** compose window to it.
  Add the **`BufLeave`** handler here: on leave, if dirty → `save_draft`
  (same durable path as `:w`); on success `close_draft(runtime, "keep")`; on
  failure keep the draft open and report. Clean drafts close without a write.
- **`close_draft(runtime, focus)`** — idempotent, buffer-validity guarded:
  `noautocmd`-swap every compose window → `preview_buf`; delete the draft
  (`vim.schedule` when in leave contexts); `runtime.compose_buf = nil`;
  re-render preview from the current row. `focus == "list"` for `:w`/`<Esc>`,
  `"keep"` for `BufLeave`.

### `lua/hunknotes/compose.lua`

- `M.focus` / `M.body` / `M.lines` unchanged (already buffer-parameterized).
- `M.restore` is replaced by browser-owned `close_draft`; the scheduled
  restore inside the `BufWriteCmd` callback must tolerate an already-deleted
  buffer (`valid_buf` guard) and never resurrect a draft. `should_restore`
  becomes "draft nil **and** buffer already closed" → scheduled restore is a
  no-op after `close_draft`.
- `M.attach` gains the `BufLeave` handler described above.

### Config

Add `browser.preview` (default `true`) to `config.lua`, following the existing
`dock`/`follow` style. `preview_enabled = false` → compose pane shows the
placeholder at rest.

## Performance rules (must hold)

1. Cursor handler is O(1): no I/O, no DuckDB, no list re-render, no window
   allocation. It only arms follow and refreshes the preview.
2. Preview re-render skipped when the highlighted note is unchanged;
   `set_lines` only when text differs.
3. No forced `:redraw` per cursor move.
4. `noautocmd` swaps; only buffer-local callbacks react.
5. Minimal filetypes on preview/draft.
6. Fill-before-show, swap-in-before-delete-out, fixed-window reuse.
7. If heavier preview content ever lands (syntax), switch to a 10–100 ms timer
   debounce/throttle instead of rendering synchronously.

## Non-goals

- Prompts on draft exit (save-on-leave is automatic and unprompted).
- Removing or repurposing the `p` detail pane (stays unchanged).
- Treesitter/syntax on preview or draft buffers.
- Changes to storage, scope, ordering, marks, or the engine adapter.
- Per-keystroke buffer creation.

## Tests

### Update existing

- `tests/live_browser.lua`: replace "compose buffer always valid" assumptions
  with the draft-or-nil model (after open → preview shown; after `i` → draft
  shown; after `:w` → draft deleted, preview restored; review close → draft
  buffer survives hidden, re-dock shows it).
- `tests/compose_spec.lua`, `tests/browser_spec.lua`,
  `tests/browser_dock_spec.lua`, `tests/browser_runtime_spec.lua`,
  `tests/browser_project_sharing_spec.lua`: adapt to preview + ephemeral draft.

### New

- `tests/compose_preview_spec.lua` — full multiline text, placeholder on
  header row, preview not modifiable, preview skipped while drafting.
- `tests/draft_buffer_lifecycle_spec.lua` — fresh buffer per interaction;
  swap-before-delete (window never dies); bindings gone after delete;
  `bufhidden=wipe`; consecutive drafts are distinct buffers; empty `:w` keeps
  the draft open.
- `tests/live_compose_preview.lua` — live regression harness covering:
  1. Preview read-only, shows highlighted note's full text.
  2. `j`/`k` + `CursorMoved` → preview follows selection (complete multiline).
  3. `i` → draft shown, preview frozen.
  4. `:w` → durable row + list refresh + preview restored + focus on list.
  5. `<Esc>` → no write, draft closed, preview restored.
  6. Empty `:w` → draft stays open, no write.
  7. `BufLeave` dirty → saved (DB row present), closed, focus on destination.
  8. `BufLeave` empty/unchanged → closed silently, no write.
  9. `BufLeave` with failing save → draft stays open, error reported.
  10. `q` with dirty draft → **no write**, draft abandoned, browser closed.
  11. Review close with live draft → survives hidden; re-dock shows it.

Run live harnesses with real DiffBandit + isolated data dir:
`DIFFBANDIT_DIR="${DIFFBANDIT_DIR:-$HOME/ws/diffbandit.nvim}" nvim --headless -u NONE -i NONE -l tests/live_compose_preview.lua`
(set `HUNKNOTES_DATA_DIR` to a fresh temp dir inside the script, mirroring
`tests/live_browser.lua`). Note: headless `feedkeys("j")` does **not** fire
`CursorMoved`; drive it with `nvim_win_set_cursor` +
`nvim_exec_autocmds("CursorMoved", { buffer = list_buf })` as
`tests/live_browser.lua` does.

Practical learnings from the validation work (apply them):

- **Assert durability against the real DB file**, not just the in-memory
  cache: `duckdb <db> -json -c "SELECT text, target_kind, path, side,
  start_line, created_at, modified_at FROM notes"` (table `notes`; one
  `<project_id>.db` per project in `HUNKNOTES_DATA_DIR`).
- **Mirror `tests/live_browser.lua`'s helpers** for real interactions:
  `invoke()` (maparg callback lookup) for `i`/`e`/`<Esc>`/`p`, and
  `save_compose()` for `:w`.
- **Pass `bufnr = snapshot.left_buf` in the `browser.open` context** when
  composing from the left pane. Without it, `context_window` falls back to
  the right pane and your note's target comes out as `right line 1` — this
  exact mistake failed our first validation run.
- **Use `runtime.deps.defer` for scheduled work** (deletes, follow) instead
  of raw `vim.schedule` where the runtime provides it: the dependency is
  injectable and unit tests drive it with a manual scheduler.
- **Drive follow tests in a docked list window**, not the home browser —
  follow intentionally does nothing in home.

## Docs to update

- `README.md` and `doc/hunknotes.txt` §4: preview-follows-selection, the exit
  semantics table, `browser.preview` config, `<Esc>` = abandon, save-on-leave.
- Keyhelp: the preview window has no compose mappings, so `g?` there shows
  the General section only; during a draft it shows the draft's mappings.

## Acceptance gates (all must pass)

1. `just test` — full Plenary suite green.
2. `just live-browser`, `just live`, and the new live harness green.
3. `just spec` and `just spec-analyse` clean (spec edits only if behavior
   deviates — if so, explain why in your summary).
4. Headless sanity: notes save exactly at `:w` and on dirty `BufLeave`; the
   preview follows `j`/`k`; no compose window is ever destroyed by a draft close.
5. `just spec-plan` obligations relevant to your change are covered by tests.

## Working style

- Follow the existing mini.nvim-inspired functional Lua style: small pure
  transformations in `browser.lua`'s transition core; side effects only in the
  adapter edges. `require('hunknotes')` must stay side-effect free.
- Pure functions return new values; don't mutate parameters; getters return
  copies, not live tables.
- Keep DuckDB access exactly as-is (short-lived CLI subprocess, bounded
  timeout). Only `stdpath('data')/hunknotes/` is writable by the plugin.
- Do not delete notes databases or touch review.nvim data.
- Report what you changed, which tests you added/updated, and the gate results.

## References (verified during research — consult when in doubt)

**Precedent implementations (read these first):**
- `mini.pick` — per-keystroke scratch preview buffer swapped into its single
  window, `bufhidden=wipe` cleanup, 10 ms debounced redraw:
  `lua/mini/pick.lua` (`H.picker_show_preview` ~L3015, `H.picker_move` ~L2896);
  docs `doc/mini-pick.txt`; perf gating in issue
  https://github.com/echasnovski/mini.nvim/issues/1190
- `mini.files` — `noautocmd call nvim_win_set_buf(...)` swap helper
  (`lua/mini/files.lua` ~L3147) and swap-to-alternate-before-delete (~L1425);
  filetype-driven >1 s swap: https://github.com/echasnovski/mini.nvim/issues/1151
- `mini.bufremove` — the canonical "unshow, then delete" order preserving
  window layout: `lua/mini/bufremove.lua` L135–L225.
- `telescope` previewer — scheduled buffer swap, and teardown that pushes an
  empty buffer into the preview window before deleting:
  `lua/telescope/previewers/buffer_previewer.lua`, `previewer.lua` L42/L76.
- `fzf-lua` — preview window reuse avoids flicker ("ivy"):
  https://github.com/ibhagwan/fzf-lua/issues/1754 ; 100 ms preview debounce:
  https://github.com/ibhagwan/fzf-lua/issues/211

**Neovim semantics (the constraints above come from these):**
- `nvim_win_set_buf` fires `BufEnter`/`BufLeave` (api.txt; C `win_set_buf`
  disables redraw during the swap): https://github.com/neovim/neovim/pull/37201
- `nvim_buf_delete` has `:bwipeout` semantics; `:bdelete` closes windows
  showing the buffer (windows.txt L1197); E937 guards deletes during redraw:
  https://github.com/MunifTanjim/nui.nvim/issues/98
- `CursorMoved` fires on every `j`/`k`, cannot be `:noautocmd`'d, docs warn
  against slow handlers (autocmd.txt L676).
- Buffer ids are throwaway ("not precious"): https://github.com/neovim/neovim/issues/29663
- Debounce/throttle for cursor-move handlers: https://github.com/neovim/neovim/issues/33179
- Window-local option leak when reusing real buffers in preview windows
  (why previews are scratch buffers): https://github.com/neovim/neovim/issues/24973

**In-repo references:**
- `specs/hunknotes-compose.allium` — entities, rules, guarantees (authoritative).
- `docs/compose-preview-plan.md` — full plan incl. risk table.
- `tests/live_browser.lua` — live harness patterns to mirror.
- `lua/hunknotes/browser.lua` `sync_detail` — the read-only re-render pattern
  (modifiable flip + set_lines) to reuse for `sync_preview`.
