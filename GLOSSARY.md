# hunknotes.nvim

File, line, and range notes on diffs in Neovim: a project-shared notes browser
with a read-only list pane and a compose pane that alternates between a
read-only preview and an ephemeral draft.

## Language

**Note**:
A durable piece of review feedback: an id, an author, free text, and a
**Target**, optionally carrying **Origin metadata**.

**Target**:
Where a **Note** anchors: a file, a line, or a range on one **Side** of a diff.
_Avoid_: anchor, location

**Side**:
The left (source) or right (destination) pane of a diff.

**Origin metadata**:
Informational branch and commit identity captured once when a **Note** is
created. It never determines storage keys, read predicates, or visibility.
_Avoid_: scope, review identity

**Project**:
The canonical identity of one Git repository; one note database per
**Project**, shared by every branch, commit, review tab, and worktree.

**Notes browser**:
The project-shared UI for browsing and editing **Notes**: a **List pane** and
a **Compose pane**, standalone (home) or docked in a review.

**List pane**:
The read-only, recency-ordered note list; the left-most pane of the
**Notes browser**. Row N+1 selects the Nth note.

**Compose pane**:
The right-most pane of the **Notes browser**. It shows the **Preview buffer**
while idle and the **Draft buffer** while composing, with a header reflecting
the current mode and **Target**.
_Avoid_: compose buffer (that is the **Draft buffer**, not the pane)

**Preview buffer**:
The read-only buffer shown in the **Compose pane** while idle. It renders the
complete text of the note highlighted in the **List pane**, following the
cursor; it is never editable.
_Avoid_: preview window, detail pane

**Draft buffer**:
The ephemeral editable buffer created when adding or editing a **Note** — via
`i`/`e` in the **List pane** or from a diff pane (`add`/`file`) — and shown in
the **Compose pane** while composing. It is closed on every exit path.
_Avoid_: compose buffer, scratch draft

**Note mark**:
The configurable end-of-line indicator (default `📝`) shown on a diff pane line
carrying a line or range **Note** (on the first line of a range). File notes
have no line and carry no **Note mark**.
_Avoid_: gutter sign, extmark

**Dirty draft**:
A **Draft buffer** whose body is non-empty and differs from the edited note's
text. The save-on-exit predicate: only dirty drafts are saved on exit.

**Dock**:
The **Notes browser**'s presence inside one review tab. One runtime may have
several docks; all share the same notes, preview, and draft.

**Follow**:
Debounced panning of the diff to the highlighted note's **Target**, armed by
cursor movement in a docked **List pane**.

**Detail pane**:
The `p`-toggled read-only split below the **List pane** showing the selected
note together with every note at the same **Target**.
_Avoid_: preview buffer

**Save-on-leave**:
Leaving the **Draft buffer** saves a **Dirty draft** and closes it, without
prompting. Empty drafts and unchanged edits close silently with no write.

**Abandon**:
Closing a **Draft buffer** without saving, even when dirty: normal-mode
`<Esc>` in the draft (the first `<Esc>` from Insert mode only leaves Insert;
a second abandons), or `q` (browser close).
_Avoid_: cancel-and-save, discard-on-leave
