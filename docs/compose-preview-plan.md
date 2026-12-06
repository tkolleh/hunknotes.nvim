# hunknotes Two-Buffer Compose Pane — Implementation Plan (approach A)

Status: design grilled and confirmed, spec updated, ready for implementation · 2026-12-04
Behavioral spec: `specs/hunknotes-compose.allium` (`just spec-plan` derives the test obligations)
Research artifacts: echasnovski mini.pick / mini.files / mini.bufremove, Neovim docs & C source,
telescope / fzf-lua / neo-tree / trouble preview precedents
Headless POCs: buffer swap, swap-before-delete, buffer-local binding cleanup (all verified)

---

## 1. Goal

The browser's right-most compose pane gains a **preview** of the highlighted
note during list navigation, while retaining its add/edit role. Two buffers
alternate inside the *same* compose window:

1. **Persistent read-only scratch preview** (`buftype=nofile`,
   `modifiable=false`, `bufhidden=hide`) — renders the **complete** text of the
   note under the list cursor, re-rendered on every list `CursorMoved`.
2. **Ephemeral editable draft** (`buftype=acwrite`, `bufhidden=wipe`) — created
   fresh on every `i` (add) / `e` (edit), carries `BufWriteCmd` / `TextChanged`
   / `<Esc>` bindings, and is deleted after `:w` save or `<Esc>` cancel.

**Draft exit semantics (confirmed by grilling):**

| Exit | Behavior |
|---|---|
| `:w` in the draft | Save and close; focus returns to the list. |
| Leaving the draft buffer (`BufLeave`) | **Save and close a dirty draft, no prompt.** Empty drafts and unchanged edits close silently with no durable write. Focus proceeds to the author's destination — never hijacked back to the list. |
| `<Esc>` in normal mode in the draft | **Abandon and close without saving**, even when dirty. The first `<Esc>` from the initial Insert mode only leaves Insert; a second abandons. |
| `q` (browser close) with a live draft | **Abandon and close without saving**, even when dirty; disposal discards the draft. |
| Review close | Preserve the live draft and its hidden buffer; no save. |

A failed save on the leave path keeps the draft open and reports the error;
it never appears as a saved note. To abandon without navigating away, clear
the body and leave, or press `<Esc>`. Explicit close paths (`:w`, `<Esc>`,
`q`, disposal) suppress the leave-save handler, so teardown never saves.

## 2. Confirmed requirements

1. **Preview follows selection.** While no draft is live, the compose pane
   shows the full multiline text of the highlighted note. Moving the list
   cursor with `j`/`k` re-renders it. The header row renders a fixed
   no-selection placeholder — never the previous note's text.
2. **Preview never truncates.** List rows may ellipsize; the preview renders
   every line of `note.text` exactly as stored.
3. **Preview is never editable.** No `BufWriteCmd`, `TextChanged`, or draft
   keymaps attach to the preview buffer.
4. **Drafts are ephemeral.** Every `i`/`e` creates a fresh modifiable buffer.
   Every exit path closes it: `:w` saves and closes; `BufLeave` saves a dirty
   draft and closes (empty/unchanged close silently, no write); `<Esc>` and
   `q` abandon without saving. Empty `:w` is rejected and leaves the draft
   open. A dirty draft is one whose body is non-empty and differs from the
   edited note's text.
5. **Swap-before-delete.** Deleting a displayed buffer closes its window
   (`:bdelete` / `nvim_buf_delete` have window-closing semantics). Every draft
   disposal first re-points all compose windows at the preview buffer.
6. **One window, two buffers.** Buffer swaps never create, close, or resize a
   split; `winfixwidth`/`wrap` are window-local and survive the swap.
7. **Multi-dock consistency.** Every compose window of a runtime (home + each
   dock) shows the preview when idle and the same live draft while drafting.
8. **Draft survives review close.** Review close removes only the dock and its
   compose window; a live draft and its (now hidden) buffer persist for a later
   re-dock. Only save, cancel, or browser disposal closes a draft.
9. **Cache-only cursor handling.** Cursor movement performs no durable read,
   no list re-render, and no window allocation. It arms follow and marks the
   preview dirty.
10. **No regression of `:w` save + list auto-refresh** (already validated:
    row appears exactly at `:w`; list re-renders on `notes_changed`).

## 3. Design

### 3.1 Runtime model

- `runtime.preview_buf` — new, per-generation read-only preview buffer.
- `runtime.compose_buf` — becomes the **live draft buffer or nil**.
- Every compose window (home `runtime.compose_win`, each `dock.compose_win`)
  shows `preview_buf` when idle and the draft buffer while drafting.

State invariants (mirrored from `ComposeWindow` in the spec):

- Idle: `not exists draft` ⇒ every compose window shows `preview_buf`.
- Drafting: `exists draft` ⇒ every compose window shows the draft buffer.

### 3.2 Lifecycle

```
idle ──i/e──▶ open_draft: create acwrite buffer + attach bindings + fill body
                + swap every compose window to it (noautocmd)
draft ──:w──▶ save_draft (unchanged durable path) → close_draft(restore list)
draft ──BufLeave (dirty)──▶ save_draft → close_draft(keep author's focus)
draft ──BufLeave (empty/unchanged)──▶ close_draft(keep author's focus), no write
draft ──Esc─▶ close_draft(restore list), NO durable write (abandon)
q with live draft ──▶ close_draft(restore list), NO durable write → dispose
review close ──▶ draft + its hidden buffer survive; no save
idle  ──j/k─▶ CursorMoved: sync_preview(selected note) when no draft is live
```

`close_draft(runtime, focus)` (idempotent, buffer-validity guarded):
  - `noautocmd` swap every compose window → `preview_buf`.
  - `nvim_buf_delete(draft, { force = true })`; when invoked from a
    redraw-adjacent/`BufHidden`/`BufWinLeave` context, `vim.schedule` the delete
    (E937: "attempt to delete a buffer that is in use").
  - Set `runtime.compose_buf = nil`; re-render the preview from the list
    cursor's current row.
  - `focus` is `"list"` for `:w`/`<Esc>` and `"keep"` for `BufLeave` (the
    author's window switch proceeds to its destination).

### 3.3 Preview rendering

- New `sync_preview(runtime)`: compute the selected note via
  `M.selected_note(runtime.key, active_pane(runtime).list_win)` (same selection
  path as `sync_detail`), render its full text via `compose.lines(note.text)`
  into `preview_buf` (temporarily flip `modifiable`, as `sync_detail` does).
  No selection → `{ "No note selected" }` placeholder.
- Guard: skip when `runtime.state.draft ~= nil` (window shows the draft).
- Guard: skip when the highlighted note is unchanged (track the last rendered
  note id + `modified_at ?? created_at`; re-render only on change).
- Reuse `make_buffer` for creation: name
  `hunknotes://<key>/<generation>/preview`, `modifiable=false`, filetype
  `hunknotes-preview` (minimal; no treesitter/syntax).

### 3.4 Draft lifecycle helpers

- `open_draft(runtime, pane)`:
  - Create the buffer via `make_buffer(..., "/compose", true, "hunknotes-compose")`
    with `buftype=acwrite` and **`bufhidden=wipe`** (leak safety net).
  - `compose.attach` it (BufWriteCmd → `save_draft`, TextChanged/TextChangedI →
    `draft_changed`, `<Esc>` → cancel) and map close/help/`<Esc>` via
    `map_buffer` (today done once in `install_mappings`).
  - Fill body **before** showing it (`compose.focus` already sets body +
    `startinsert`).
  - Swap every compose window to it under `noautocmd`
    (`noautocmd call nvim_win_set_buf(win, buf)` — mini.files precedent) so
    third-party `BufEnter`/`BufLeave` handlers cannot interleave.
- `close_draft(runtime, focus)` — see §3.2. Idempotent; safe to call from
  both the `note_saved` effect and the scheduled restore in `compose.attach`.
- **Save-on-leave trigger:** a `BufLeave` autocmd on the draft buffer (not
  `WinLeave`, so moving between two compose windows showing the same draft
  buffer never triggers it). On leave: if the draft is dirty, run
  `save_draft` (the same durable path as `:w`); on success
  `close_draft(runtime, "keep")`; on failure keep the draft open and report.
  Clean drafts close without a durable write.
- **Leave-save suppression:** a runtime flag set on every explicit close path
  (`:w`, `<Esc>`, `q`, disposal) makes the `BufLeave` handler a no-op, so
  abandoning or saving never re-triggers a save during window teardown.

### 3.5 File-by-file change map

`lua/hunknotes/browser.lua` (all 21 `compose_buf` + 22 `compose_win` sites):

| Site (approx. line) | Change |
|---|---|
| `snapshot` (L780) | Expose `preview_buf`; `compose_buf` is draft-or-nil |
| `cleanup_runtime` (L918–939) | Close draft (if live) + delete preview after windows close |
| help effect (L1174) | `value.buffer == "compose"` targets the draft when live, else preview |
| `compose_focus` effect (L1187) | `open_draft(runtime, pane)` |
| `note_saved` / `compose_cancelled` (L1193) | `close_draft(runtime, "list")` |
| `compose.attach` (compose.lua) | Add a `BufLeave` handler → save-on-leave (dirty only), then `close_draft(runtime, "keep")` |
| `ClosingNotesBrowser` (browser close) | Abandon any live draft (no save) before disposal; suppress the leave-save handler during teardown |
| `ensure_buffers` (L1601–1606) | Create **preview** (read-only); no persistent compose buffer |
| `open_home` compose window (L1623–1630) | Show `preview_buf` |
| `create_dock` / `revalidate_dock` (L1657, L1686, L1716) | Window shows preview when idle, draft when live |
| `install_mappings` (L1773–1780) | List-buffer maps only; compose maps move into `open_draft` |
| `install_autocmds` → `compose.attach` (L1972–2001) | Attach per draft inside `open_draft`; keep callbacks runtime-scoped |
| `CursorMoved` (L2002–2012) | Add `sync_preview(runtime)` next to `sync_detail` |
| `WinClosed` dock check (L2056) | Accept preview-or-draft as the displayed buffer |
| `current_handoff` (L2244) | Unchanged (window identity only) |

`lua/hunknotes/compose.lua`:

- `M.focus` / `M.body` / `M.lines` unchanged (already buffer-parameterized).
- `M.restore` is replaced by the browser-owned `close_draft`; the scheduled
  restore inside the `BufWriteCmd` callback must tolerate an already-deleted
  buffer (`valid_buf` guard) and must not resurrect the draft.
- `M.attach` unchanged in shape; its `should_restore` callback becomes
  `runtime.state.draft == nil` **and** the draft buffer already closed, making
  the scheduled restore a no-op after `close_draft`.

## 4. Non-goals

- Prompts on draft exit. Save-on-leave is automatic and unprompted; `<Esc>`
  is the only abandon path.
- Removing or repurposing the `p` detail pane (it stays, unchanged).
- Syntax highlighting / treesitter on preview or draft buffers.
- Changes to storage, scope, ordering, marks, or the engine adapter.
- Per-keystroke buffer creation (mini.pick does it; we don't need it).

## 5. Performance rules (must hold at all times)

1. Cursor handler is O(1): no I/O, no DuckDB, no list re-render.
2. Preview re-render is skipped when the highlighted note is unchanged.
3. `set_lines` only when the text actually differs (compare with the last
   rendered body) — keeps redraws to genuine changes.
4. No forced `:redraw` per cursor move (flicker precedent: context.vim).
5. Swaps run under `noautocmd`; only buffer-local draft/preview autocmds react.
6. Minimal filetype on preview/draft (per-line `FileType` handlers have caused
   >1 s swaps in mini.files #1151).
7. Fill-before-show, swap-in-before-delete-out, fixed-window reuse.
8. If heavier preview content ever lands (syntax), switch to a 10–100 ms timer
   debounce/throttle instead of rendering synchronously.

## 6. Test plan

### 6.1 Existing suites to update

- `tests/live_browser.lua`: replace "compose buffer always valid" assumptions
  with the draft-or-nil model:
  - after open: `preview_buf` valid, compose window shows preview;
  - after `i`: draft buffer exists and is shown in the compose window;
  - after `:w`: draft deleted, window shows preview again;
  - "review close preserves draft" now means the draft **buffer** survives
    hidden (not deleted), and re-dock shows it again.
- `tests/compose_spec.lua`, `tests/browser_spec.lua`, `tests/browser_dock_spec.lua`,
  `tests/browser_runtime_spec.lua`, `tests/browser_project_sharing_spec.lua`:
  adapt to `preview_buf` + ephemeral draft expectations.

### 6.2 New specs

- `tests/compose_preview_spec.lua` (pure/unit):
  preview text equals the complete multiline note text; placeholder on header
  row; preview is not modifiable; preview skipped while drafting.
- `tests/draft_buffer_lifecycle_spec.lua`:
  `open_draft` creates a fresh buffer per interaction; `close_draft` swaps
  before deleting (window never dies); draft buffer-local autocmds/keymaps are
  gone after delete; `bufhidden=wipe` set; two consecutive drafts are distinct
  buffers; empty save keeps the draft live.
- Live assertions in `tests/live_browser.lua` for j/k → preview follows
  selection, save → preview restored, and multi-dock window consistency.

### 6.3 Headless regression harness

Promote the validated experiment scripts into a live check
(`tests/live_compose_preview.lua`), run with
`DIFFBANDIT_DIR=... nvim --headless -u NONE -i NONE -l tests/live_compose_preview.lua`:

1. Open review + dock; assert preview buffer is read-only and shows the
   highlighted note's full text.
2. `j`/`k` + `CursorMoved` → preview re-renders the new selection (complete
   multiline text).
3. `i` → new draft buffer displayed; preview frozen.
4. `:w` → durable row + list refresh (as validated) + window back on preview,
   draft buffer invalid, focus on the list.
5. `<Esc>` → **no write**, draft closed, window back on preview.
6. Empty `:w` → draft stays open, no write.
7. `BufLeave` with a dirty draft → saved (DB row present), draft closed,
   focus lands on the author's destination window (not forced to the list).
8. `BufLeave` with an empty or unchanged draft → closed silently, no write.
9. `BufLeave` with a failing save → draft stays open, error reported.
10. `q` with a dirty draft → **no write**, draft abandoned, browser closed.
11. Review close with a live draft → draft buffer survives hidden; re-dock
    shows it.

### 6.4 Spec obligations

Track `just spec-plan` obligations as the acceptance checklist (34 rule-success,
79 rule-failure, 15 invariants, plus surface/contract obligations).

## 7. Risks & mitigations

| Risk | Mitigation |
|---|---|
| Deleting a displayed draft closes its window | `close_draft` always swaps first; `bufhidden=wipe` safety net; scheduled deletes in leave contexts (E937) |
| Scheduled restore in `compose.attach` races `close_draft` | `should_restore` checks draft nil **and** buffer invalid; both restores idempotent |
| Multi-dock windows diverge | Swap **every** compose window on open/close; invariant enforced in spec |
| Stale preview after edit/delete elsewhere | `NotesChanged` → preview re-render (positional re-resolution) |
| Preview overwrites unsaved draft | `sync_preview` guarded on `runtime.state.draft == nil` |
| Leave-save hijacks the author's focus | `close_draft(runtime, "keep")` on `BufLeave`; only `:w`/`<Esc>` restore list focus |
| Save fails during leave | Draft stays open, error reported; never a silent loss |
| Teardown re-triggers the leave-save | Suppression flag on all explicit close paths (`:w`, `<Esc>`, `q`, disposal) |
| Third-party autocmds on swap | `noautocmd` swaps; only buffer-local callbacks react |
| Tests assume persistent compose buffer | §6.1 explicit updates |

## 8. Rollout

1. **Stage 1** — preview buffer + `sync_preview` (no draft change): compose
   window shows preview while idle, drafts still use the persistent buffer.
   Acceptance: j/k preview works headless; all existing suites pass.
2. **Stage 2** — ephemeral draft lifecycle (`open_draft`/`close_draft`,
   swap-before-delete, per-draft attach).
   Acceptance: save/cancel/empty-save behavior identical to today; draft buffer
   is deleted after close; no window loss.
3. **Stage 3** — multi-dock + disposal + review-close semantics.
   Acceptance: live_browser stage-5 flows pass; draft survives review close.
4. **Stage 4** — docs (`README.md`, `doc/hunknotes.txt` §4), keyhelp wording,
   new specs + live harness, `just test` + live suites + `just spec` all green.
