# hunknotes.nvim

[![Project Status: WIP – Initial development is in progress, but there has not yet been a stable, usable release suitable for the public.](https://www.repostatus.org/badges/latest/wip.svg)](https://www.repostatus.org/#wip)


File, line, and range notes on diffs — browse, jump, resolve, and export — in Neovim.

> **Status: in progress.** The working-tree milestone and commit/range/merge-base
> reviews are implemented and tested. Release packaging is in progress.

## What it does

hunknotes.nvim annotates diffs with file, line, and range notes, then lets you
find and export them:

- **File, line, and range notes** anchored to the left (source) or right
  (destination) pane of a diff and rendered as end-of-line `📝` marks on the
  correct pane. From a diff pane, `<localleader>ha` (line, or range in Visual
  mode), `<localleader>hf`, `:HunkNotes add`, and `:HunkNotes file` open a
  draft in the Notes browser Compose pane, docked to the review. Browser
  docking must be enabled.
- **A notes browser** — bare `:HunkNotes` opens or focuses the project's
  browser: a standalone home window outside a review, or that tab's dock
  inside one. Browse, edit, resolve, delete, and jump from there.
- **Project-wide persistence** in one DuckDB database per Git project
  (`stdpath("data")/hunknotes/<project_id>.db`, schema v3): every branch,
  commit, review mode, review tab, and restart sees the same note set.
- **Markdown export** — `:HunkNotes export` copies the project's notes as
  Markdown grouped by path, for sharing or pasting into a review.
- **Commit, range, and merge-base reviews** — `:HunkNotes commit REV`,
  `:HunkNotes range BASE TIP`, and `:HunkNotes merge-base BASE [TIP]` are
  pinned to resolved commits, so a review is a stable snapshot of a specific
  comparison.
- **Safe project-wide clear** — `:HunkNotes clear` is the only reset: it
  deletes ALL notes of the project across branches and commits, after
  confirmation.
- **Read-only diagnostics** — `:HunkNotes diagnostics` checks the DuckDB
  executable and query health.

## Notes browser

The list has buffer-local normal-mode mappings:

| Key | Action |
| --- | --- |
| `i` | Add a note at the selected note's target, or at the diff cursor |
| `e` | Edit the selected note |
| `d` | Delete the selected note (confirmation) |
| `<CR>` | Jump to the selected note |
| `<Space>` | Toggle resolved |
| `p` | Toggle same-target detail |
| `R` | Reload |
| `q` | Close the browser (not the review) |
| `g?` | Live key help |

Compose starts in Insert mode; `:w` saves through `BufWriteCmd`, and
normal-mode `<Esc>` abandons without writing (press once to leave Insert, again
to abandon). Empty saves leave the draft open.

The right-most pane alternates between two buffers inside the same window.
Its winbar always names the current state and target: `Preview: <target>` while
idle with a highlighted note, plain `Preview` on the header row, `New note:
<target>` for a diff-pane or `i` add, and `Edit note: <target>` while editing.

- **Preview (idle, read-only)** — the complete text of the note highlighted in
  the list. `j`/`k` refreshes it; the header row shows `No note selected`.
  The preview never truncates or reformats the stored multiline text.
- **Draft (`i`/`e`, editable)** — a fresh buffer created for each interaction.
  `:w` saves and returns to the preview; leaving the draft automatically saves
  a dirty draft and closes it without a prompt, while empty drafts and
  unchanged edits close silently with no write. Normal-mode `<Esc>` and closing
  the browser (`q`) abandon a live draft without saving. Closing a review keeps
  a live draft hidden; re-docking shows it again.

Diff-pane `add`/`file` triggers require `browser.dock = true`: they never open
an undocked home browser. If a draft is already live, the existing draft is
focused and its unsaved text is preserved instead of starting a second draft.

The preview carries only the General mappings; draft mappings appear while a
draft is live.

Each row shows the note's line/range and its **origin short sha** — the
branch/commit the note was captured in, stored on the note itself. Notes added
from the home browser capture the project's current worktree origin; a note
created without a resolvable origin renders `?` in the sha position.

Docking and cursor-follow are enabled by default. Follow waits 150 ms, runs only
in the actual focused dock list, and never reads DuckDB on cursor movement:

```lua
require("hunknotes").setup({
  browser = {
    dock = true,
    follow = true,
    follow_debounce_ms = 150,
    preview = true,
  },
})
```

Set `preview = false` to keep the compose pane on the `No note selected`
placeholder at rest; drafts still work unchanged.

The end-of-line note mark is configurable and defaults to the memo glyph:

```lua
require("hunknotes").setup({ mark = "📝" })
```

It renders as virtual text at the end of the target line (the first line of a
range) and never changes DiffBandit's window options, signcolumn, or gutter.

## Storage & data safety

Notes are stored under `stdpath("data")/hunknotes/` in one `<project_id>.db`
(schema v3) per Git project, where `project_id` hashes the canonical project
root (path aliases such as `/var` vs `/private/var` are canonicalized, and
worktrees of one repository share one project database). Notes optionally carry
informational origin metadata (`branch_name`, `commit_oid`, `commit_sha`) that
never determines which notes are shown. `:HunkNotes clear` deletes **all** notes
of the project across branches and commits after confirmation; failure
preserves visible notes and reports the error.

**Legacy data migration.** On the first data-directory resolution of a session,
if the legacy `stdpath("data")/diffnotes/` directory exists and
`stdpath("data")/hunknotes/` does not, hunknotes asks once whether to move it
(default: No). On confirmation it renames the directory; a failure is reported
and nothing is claimed migrated. The migration is never automatic, never
prompts twice in one session, and never touches other directories or
review.nvim data. When a project database is first created as schema v3, a
one-time user-authorized cleanup may delete recognized legacy per-scope
`.db`/`.db.wal` files of the same project without importing rows.

Only `stdpath("data")/hunknotes/` is writable. hunknotes uses distinct
commands, help tags, and data paths from review.nvim, so the two plugins can
coexist.

## Diff engine

hunknotes annotates diffs rendered by
[DiffBandit](https://github.com/tkolleh/diffbandit.nvim). DiffBandit is the
only diff engine: it owns files, buffers, editing, and navigation. hunknotes
owns notes — their presentation, persistence, and export — and never
re-implements diffing.

## Diff pane keymaps

While a review is open, hunknotes installs buffer-local mappings on the two
content panes:

| Key | Action |
| --- | --- |
| `<localleader>ha` | Open a compose draft for a line note at the cursor (a range note in Visual mode) |
| `<localleader>hf` | Open a compose draft for a file note for the active pane |

Both keys route into the Notes browser Compose pane and require
`browser.dock = true`; they never open an undocked home browser.

They use the `<localleader>` namespace, so they expand from `maplocalleader`
when a review opens. `h` is the plugin's initial. A `d` tail collides when
`maplocalleader` matches `mapleader` (a common setup): `<leader>d*` is busy
with debuggers/DAP, diff viewers, todo lists, and more. The one rule: the
expanded prefix key must not be a key DiffBandit maps in its panes.
DiffBandit binds its review keys buffer-locally with `nowait`, and a bare
press of a mapped key fires DiffBandit's action immediately — if that key is
also your `<localleader>`, the `ha`/`hf` tail is lost. The fatal single-key
pane maps are `<Space>` (toggle stage), `q`, `u`, `C`, and `L`; `<Space>` is
the one that bites in practice, because `mapleader = " "` setups often set
`maplocalleader = " "` too. There is **no** rule that `mapleader` and
`maplocalleader` must differ — only the prefix key matters (`\` and `,` are
both safe). Set `maplocalleader` before opening a review; both keys are
configurable through `setup()`:

```lua
require("hunknotes").setup({
  keymaps = {
    add = "<localleader>ha", -- line note (or range note in Visual mode)
    file = "<localleader>hf", -- file note
  },
})
```

## Requirements

- Neovim 0.11+
- Git
- [`duckdb`](https://duckdb.org) CLI on `PATH`
- [DiffBandit](https://github.com/tkolleh/diffbandit.nvim)

## Installation

Requires DiffBandit and the `duckdb` CLI on `PATH`. With lazy.nvim:

```lua
{
  "tkolleh/hunknotes.nvim",
  dependencies = { "tkolleh/diffbandit.nvim" },
  config = function()
    require("hunknotes").setup({})
  end,
}
```

## License

[Apache-2.0](LICENSE). Copyright 2026 tkolleh.
