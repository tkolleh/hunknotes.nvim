-- live_browser.lua — Stage 3 browser against real Git, DuckDB, and DiffBandit.
--
--   DIFFBANDIT_DIR=/path/to/diffbandit.nvim nvim --headless -u NONE -i NONE \
--     -l tests/live_browser.lua

local diffbandit_dir = os.getenv("DIFFBANDIT_DIR")
if not diffbandit_dir then
  error("DIFFBANDIT_DIR is required")
end

local repo_root = vim.fn.getcwd()
vim.opt.rtp:prepend(repo_root)
vim.opt.rtp:prepend(diffbandit_dir)
vim.env.HUNKNOTES_DATA_DIR = vim.fn.tempname()

local failed = 0
local function ok(condition, message)
  if condition then
    print("  ok  " .. message)
  else
    failed = failed + 1
    print("FAIL  " .. message)
  end
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local function git(...)
  local args = { "git", "-C", tmp }
  for _, arg in ipairs({ ... }) do
    args[#args + 1] = arg
  end
  vim.fn.system(args)
end
local file = io.open(tmp .. "/a.txt", "w")
file:write("a1\na2\na3\n")
file:close()
file = io.open(tmp .. "/b.txt", "w")
file:write("b1\nb2\nb3\n")
file:close()
git("init", "-q")
git("add", ".")
git("-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false",
  "commit", "-q", "-m", "init")
file = io.open(tmp .. "/a.txt", "w")
file:write("a1\nA2 changed\na3\n")
file:close()
file = io.open(tmp .. "/b.txt", "w")
file:write("b1\nB2 changed\nb3\n")
file:close()
vim.fn.chdir(tmp)

require("hunknotes").setup({})
vim.cmd("runtime plugin/hunknotes.lua")
local browser = require("hunknotes.browser")
local commands = require("hunknotes.commands")
local diff = require("hunknotes.diff")
local keyhelp = require("hunknotes.util.keyhelp")
local model = require("hunknotes.model")
local notes = require("hunknotes.notes")
local session = require("hunknotes.session")
local storage = require("hunknotes.storage")
local store = require("hunknotes.store")

local function invoke(buf, lhs)
  local callback = vim.api.nvim_buf_call(buf, function()
    local mapping = vim.fn.maparg(lhs, "n", false, true)
    assert(mapping.callback, "missing live mapping " .. lhs)
    return mapping.callback
  end)
  return callback()
end

local function save_compose(opened, lines)
  local snapshot = browser.snapshot(opened.state.scope)
  assert(snapshot.compose_buf, "no live compose draft")
  vim.api.nvim_set_current_win(snapshot.compose_win)
  vim.api.nvim_buf_set_lines(snapshot.compose_buf, 0, -1, false, lines)
  vim.cmd("write")
  vim.wait(20)
end

local function focus_diff(tabpage, bufnr, line)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
    if vim.api.nvim_win_get_buf(win) == bufnr then
      vim.api.nvim_set_current_win(win)
      vim.api.nvim_win_set_cursor(win, { line, 0 })
      return win
    end
  end
  local visible = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
    visible[#visible + 1] = { win = win, buf = vim.api.nvim_win_get_buf(win) }
  end
  local current = diff.get_session(tabpage)
  error("live diff pane is not visible: " .. vim.inspect({
    wanted = bufnr,
    current_left = current and current.left_buf,
    current_right = current and current.right_buf,
    windows = visible,
  }))
end

local function select_note(opened, scope, note_id)
  for index, value in ipairs(browser.snapshot(scope).state.ordered_notes) do
    if value.id == note_id then
      vim.api.nvim_set_current_win(opened.list_win)
      vim.api.nvim_win_set_cursor(opened.list_win, { index + 1, 0 })
      return true
    end
  end
  return false
end

local function select_dock_note(current_scope, tabpage, note_id)
  local dock
  for _, value in ipairs(browser.snapshot(current_scope).docks) do
    if value.review_tab == tabpage then
      dock = value
      break
    end
  end
  if not dock then
    return false
  end
  for index, value in ipairs(browser.snapshot(current_scope).state.ordered_notes) do
    if value.id == note_id then
      vim.api.nvim_set_current_win(dock.list_win)
      vim.api.nvim_win_set_cursor(dock.list_win, { index + 1, 0 })
      return true, dock
    end
  end
  return false
end

local function find_note(list, note_id)
  for _, value in ipairs(list) do
    if value.id == note_id then
      return value
    end
  end
  return nil
end

local _, open_err = diff.open_worktree()
ok(open_err == nil, "real review opens: " .. tostring(open_err))
local tab = vim.api.nvim_get_current_tabpage()
local attachment = session.get(tab)
ok(attachment and attachment.scope ~= nil, "canonical scope was captured")
if not attachment or not attachment.scope then
  error("live browser requires a captured scope")
end
local scope = attachment.scope
local snapshot = diff.get_session(tab)
vim.api.nvim_set_current_buf(snapshot.left_buf)
vim.api.nvim_win_set_cursor(0, { 2, 0 })
commands.add(nil)
local initial_draft = browser.snapshot(scope)
if not initial_draft or not initial_draft.compose_buf or not initial_draft.docks[1] then
  error("live browser requires the diff-pane compose draft")
end
vim.api.nvim_set_current_win(initial_draft.docks[1].compose_win)
vim.api.nvim_buf_set_lines(initial_draft.compose_buf, 0, -1, false, { "live resolved note" })
vim.cmd("write")
vim.wait(30)
local note
for _, value in ipairs(store.for_project(scope.key)) do
  if value.text == "live resolved note" then
    note = value
  end
end
ok(note ~= nil, "note persists through the real diff-pane compose flow")
if not note then
  error("live browser requires a note")
end
-- Close the compose-created dock so the rest of this harness exercises the
-- standalone home browser from a clean lifecycle.
local initial_closed = assert(browser.close(scope))
ok(initial_closed.state.lifecycle == "closed", "compose-created browser closes cleanly")
local resolved = store.resolve(scope.key, note.id, true, os.time())
ok(resolved ~= nil and resolved.resolved == true, "resolved state persists before browser open")

local opened, browser_err = browser.open(scope, nil, {
  context = { tabpage = tab, engine_session_id = attachment.engine_session_id },
})
ok(opened ~= nil, "browser opens in the real review: " .. tostring(browser_err))
if not opened then
  error("live browser could not open")
end
ok(vim.api.nvim_buf_is_valid(opened.list_buf), "list buffer is valid")
ok(opened.compose_buf == nil, "no draft buffer exists while idle")
ok(vim.api.nvim_buf_is_valid(opened.preview_buf), "preview buffer is valid")
ok(vim.api.nvim_win_is_valid(opened.list_win), "list split is valid")
ok(vim.api.nvim_win_is_valid(opened.compose_win), "compose split is valid")
ok(vim.api.nvim_win_get_buf(opened.compose_win) == opened.preview_buf,
  "idle compose pane shows the preview buffer")
ok(vim.api.nvim_get_option_value("modifiable", { buf = opened.list_buf }) == false,
  "list is read-only")
ok(vim.api.nvim_get_option_value("modifiable", { buf = opened.preview_buf }) == false,
  "preview is read-only")
ok(vim.api.nvim_get_option_value("filetype", { buf = opened.preview_buf }) == "hunknotes-preview",
  "preview carries the minimal plugin filetype")
ok(table.concat(vim.api.nvim_buf_get_lines(opened.preview_buf, 0, -1, false), "\n") == note.text,
  "preview renders the highlighted note's complete text")
ok(opened.context and opened.context.tabpage == tab, "diff context is captured with the runtime")

local lines = vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false)
ok(lines[1] == "HunkNotes (1)", "header owns row 1")
ok(lines[2] and lines[2]:find(note.commit_sha, 1, true) ~= nil,
  "row uses the note's own origin sha: " .. vim.inspect({ row = lines[2], sha = note.commit_sha }))
vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
local selected = browser.selected_note(scope, opened.list_win)
ok(selected and selected.id == note.id, "row N+1 selects the persisted note")

local resolved_mark = false
for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(opened.list_buf, opened.ns, 0, -1, { details = true })) do
  if mark[2] == 1 and mark[4] and mark[4].hl_group == "HunkNotesResolved" then
    resolved_mark = mark[4].end_col == #lines[2]
  end
end
ok(resolved_mark, "resolved row has a byte-correct whole-row extmark")

local _, help_err = browser.dispatch(scope, { kind = "help" })
ok(help_err == nil and keyhelp.is_open(), "live keyhelp opens from actual browser mappings")
keyhelp.close()

-- Engine layout churn can replace pane buffers while the browser splits open.
-- Re-read the public snapshot and refresh the captured source before cursor tests.
snapshot = diff.get_session(tab)
opened = assert(browser.open(scope, nil, {
  context = {
    tabpage = tab,
    engine_session_id = attachment.engine_session_id,
    bufnr = snapshot.left_buf,
  },
}))

-- i on an existing row must retain that target even when the diff cursor moved.
assert(select_note(opened, scope, note.id))
focus_diff(tab, snapshot.left_buf, 1)
vim.api.nvim_set_current_win(opened.list_win)
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
invoke(opened.list_buf, "i")
local drafting = browser.snapshot(scope)
ok(drafting.state.draft and vim.deep_equal(drafting.state.draft.anchor, note.target),
  "i on a note reuses its exact target")
ok(drafting.compose_buf ~= nil and vim.api.nvim_buf_is_valid(drafting.compose_buf),
  "i creates a live draft buffer")
ok(vim.api.nvim_win_get_buf(drafting.compose_win) == drafting.compose_buf,
  "the live draft replaces the preview in the compose pane")
ok(table.concat(vim.api.nvim_buf_get_lines(drafting.preview_buf, 0, -1, false), "\n") == note.text,
  "preview stays frozen while the draft is live")
invoke(drafting.compose_buf, "<Esc>")
local cancelled = browser.snapshot(scope)
ok(cancelled.state.draft == nil and cancelled.compose_buf == nil and store.count(scope.key) == 1,
  "compose cancel performs no durable write and closes the draft")
ok(vim.api.nvim_win_get_buf(cancelled.compose_win) == cancelled.preview_buf,
  "cancel restores the preview buffer")

-- With no note under the cursor, i captures the real left-pane cursor target.
focus_diff(tab, snapshot.left_buf, 2)
vim.api.nvim_set_current_win(opened.list_win)
vim.api.nvim_win_set_cursor(opened.list_win, { 1, 0 })
invoke(opened.list_buf, "i")
drafting = browser.snapshot(scope)
ok(drafting.state.draft and vim.deep_equal(drafting.state.draft.anchor,
  model.target_line("a.txt", "left", 2)), "i on a non-note row captures the diff target before focus")
save_compose(opened, { "browser added", "second line" })
local added
for _, value in ipairs(store.for_project(scope.key)) do
  if value.text == "browser added\nsecond line" then
    added = value
  end
end
ok(added ~= nil and store.count(scope.key) == 2, ":w saves a multiline browser draft")
if not added then
  error("live browser requires the compose-added note")
end
assert(select_note(opened, scope, added.id))
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
local preview_after_save = browser.snapshot(scope)
ok(preview_after_save.compose_buf == nil
  and vim.api.nvim_win_get_buf(preview_after_save.compose_win) == preview_after_save.preview_buf,
  ":w deletes the draft and restores the preview")
ok(table.concat(vim.api.nvim_buf_get_lines(preview_after_save.preview_buf, 0, -1, false), "\n")
  == added.text, "preview follows j/k and renders the complete multiline draft text")

-- Edit keeps identity/target and persists the complete replacement body.
assert(select_note(opened, scope, added.id))
invoke(opened.list_buf, "e")
ok(browser.snapshot(scope).state.draft.body == added.text, "e loads the full multiline body")
save_compose(opened, { "edited first", "edited second" })
local persisted_added = find_note(storage.select_all(scope.key), added.id)
ok(persisted_added ~= nil and persisted_added.text == "edited first\nedited second"
  and persisted_added.modified_at ~= nil and persisted_added.created_at == added.created_at
  and vim.deep_equal(persisted_added.target, added.target), "multiline edit persists only body and modified_at")

-- Confirmation No and Yes both exercise the real d mapping.
opened = assert(browser.open(scope, nil, { confirm = function() return 1 end }))
assert(select_note(opened, scope, added.id))
invoke(opened.list_buf, "d")
ok(find_note(store.for_project(scope.key), added.id) ~= nil, "delete confirmation No preserves the note")
opened = assert(browser.open(scope, nil, { confirm = function() return 2 end }))
assert(select_note(opened, scope, added.id))
invoke(opened.list_buf, "d")
ok(find_note(store.for_project(scope.key), added.id) == nil, "delete confirmation Yes removes only the selected id")

-- Detail contains real content, and manual jump focuses the actual left window.
assert(select_note(opened, scope, note.id))
invoke(opened.list_buf, "p")
local detailed = browser.snapshot(scope)
local detail_text = detailed.detail_buf and table.concat(
  vim.api.nvim_buf_get_lines(detailed.detail_buf, 0, -1, false), "\n") or ""
ok(detailed.detail_buf ~= nil and detail_text:find("live resolved note", 1, true) ~= nil,
  "p opens real selected-note detail content")
invoke(opened.list_buf, "p")
assert(select_note(opened, scope, note.id))
invoke(opened.list_buf, "<CR>")
ok(vim.api.nvim_get_current_buf() == snapshot.left_buf
  and vim.api.nvim_win_get_cursor(0)[1] == 2
  and vim.api.nvim_win_get_buf(opened.list_win) == opened.list_buf
  and browser.snapshot(scope).state.follow_suppressed == false,
  "<CR> lands on the actual side/line and preserves the list buffer")

-- A stale target reports failure without moving the list or rewriting its line.
local stale = assert(notes.add_target(scope.key, "stale live note",
  model.target_line("a.txt", "left", 99), { author = "tester" }))
assert(browser.dispatch(scope, {
  kind = "notes_changed",
  notes = store.for_project(scope.key),
  generation = browser.snapshot(scope).state.generation,
}))
-- Direct add_target writes no origin: the row renders the documented ? sha
-- fallback (a requirements change from the old viewer-scope borrowing).
do
  local stale_lines = vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false)
  local stale_row
  for _, value in ipairs(stale_lines) do
    if value:find("stale live note", 1, true) ~= nil then
      stale_row = value
    end
  end
  ok(stale_row ~= nil and stale_row:find("(?)", 1, true) ~= nil,
    "origin-less note row renders the ? sha fallback: " .. vim.inspect(stale_row))
end
assert(select_note(opened, scope, stale.id))
local stale_row = vim.api.nvim_win_get_cursor(opened.list_win)[1]
invoke(opened.list_buf, "<CR>")
ok(vim.api.nvim_get_current_win() == opened.list_win
  and vim.api.nvim_win_get_cursor(opened.list_win)[1] == stale_row
  and find_note(store.for_project(scope.key), stale.id).target.line == 99
  and browser.snapshot(scope).state.follow_suppressed == false,
  "stale jump preserves list focus/cursor and the stored target")
assert(select_note(opened, scope, stale.id))
invoke(opened.list_buf, "d")
ok(find_note(store.for_project(scope.key), stale.id) == nil, "stale fixture is deleted after the jump check")

-- Inject one failed adapter call into the live UI; the draft and cache survive.
opened = assert(browser.open(scope, nil, {
  add_target = function()
    return nil, "live injected add failure"
  end,
}))
assert(select_note(opened, scope, note.id))
invoke(opened.list_buf, "i")
save_compose(opened, { "must remain a draft" })
local failed_draft = browser.snapshot(scope).compose_buf
ok(browser.snapshot(scope).state.draft ~= nil and store.count(scope.key) == 1
  and vim.api.nvim_buf_get_lines(failed_draft, 0, -1, false)[1] == "must remain a draft",
  "failed durable save preserves the live draft and cache")
invoke(failed_draft, "<Esc>")
opened = browser.snapshot(scope)
ok(opened.compose_buf == nil and vim.api.nvim_win_get_buf(opened.compose_win) == opened.preview_buf,
  "Esc after a failed save closes the draft and restores the preview")

local first_generation = opened.state.generation
local preview_before_close = opened.preview_buf
local closed = browser.close(scope)
ok(closed and closed.state.generation == first_generation + 1, "close advances the browser generation")
ok(diff.get_session(tab) ~= nil, "browser close preserves the real review")
ok(not vim.api.nvim_buf_is_valid(preview_before_close), "close wipes the preview buffer")

local reopened, reopen_err = browser.open(scope)
ok(reopened ~= nil, "browser reopens from the same scope: " .. tostring(reopen_err))
if reopened then
  ok(reopened.state.generation == first_generation + 2, "reopen retains monotonic generation state")
  ok(reopened.state.ordered_notes[1] and reopened.state.ordered_notes[1].id == note.id,
    "reopen reloads the persisted note")
  browser.close(scope)
end

-- Stage 5: close the original review, then open a standalone home browser and
-- transfer it into a real review. The second modified file proves follow can
-- change file, side, and line while preserving dock focus.
diff.close()
ok(diff.get_session(tab) == nil, "Stage 5 fixture closes the original review")
vim.cmd("HunkNotes")
local home = assert(browser.snapshot(scope))
local home_buf = home.list_buf
vim.cmd("HunkNotes open")
local handoff_tab = vim.api.nvim_get_current_tabpage()
local handoff_attachment = session.get(handoff_tab)
ok(handoff_attachment and handoff_attachment.storage_scope == scope.key,
  "home handoff reopens the same worktree scope")
local handed = browser.snapshot(scope)
ok(handed and #handed.state.docks == 1 and not handed.state.home_visible
  and handed.list_buf == home_buf
  and handed.docks[1].list_win == vim.api.nvim_get_current_win(),
  "real SessionOpen creates the dock before closing home and focuses its list")

local second_note = assert(notes.add_target(scope.key, "follow right b",
  model.target_line("b.txt", "right", 2), { author = "tester" }))
assert(browser.dispatch(scope, {
  kind = "notes_changed",
  notes = store.for_project(scope.key),
  generation = handed.state.generation,
}))

-- A second review of the same scope receives another dock on the same buffers.
vim.cmd("HunkNotes open")
local second_tab = vim.api.nvim_get_current_tabpage()
vim.cmd("HunkNotes")
local second_opened = assert(browser.snapshot(scope))
ok(second_opened.list_buf == home_buf and #second_opened.state.docks == 2,
  "two real review tabs share one browser and list buffer")
vim.api.nvim_set_current_tabpage(handoff_tab)

-- Closing a dock window and changing the real engine file revalidates exactly
-- once; the subsequent QueueChanged-shaped refresh keeps the replacement.
local old_dock
for _, dock in ipairs(browser.snapshot(scope).docks) do
  if dock.review_tab == handoff_tab then
    old_dock = dock
  end
end
assert(old_dock)
vim.api.nvim_win_close(old_dock.list_win, true)
assert(diff.jump_to_file(handoff_tab, "b.txt"))
ok(vim.wait(1000, function()
  for _, dock in ipairs(browser.snapshot(scope).docks) do
    if dock.review_tab == handoff_tab then
      return dock.list_win ~= old_dock.list_win
        and vim.api.nvim_win_is_valid(dock.list_win)
        and vim.api.nvim_win_get_buf(dock.list_win) == home_buf
    end
  end
  return false
end), "real file churn re-docks the shared list into the correct tab")
local churned = browser.snapshot(scope)
local churned_dock
for _, dock in ipairs(churned.docks) do
  if dock.review_tab == handoff_tab then
    churned_dock = dock
  end
end
require("hunknotes.hooks").on_queue_changed({
  tabpage = handoff_tab,
  id = handoff_attachment.engine_session_id,
})
for _, dock in ipairs(browser.snapshot(scope).docks) do
  if dock.review_tab == handoff_tab then
    ok(dock.list_win == churned_dock.list_win,
      "FileChanged then QueueChanged does not recreate a valid dock")
  end
end
ok(churned.state.generation == handed.state.generation,
  "ordinary revalidation does not bump browser generation")

-- Production vim.defer_fn timing is observed only through the resulting state;
-- exact early/due behavior is covered by the manual scheduler unit adapter.
assert(diff.jump_to_file(handoff_tab, "a.txt"))
local original_select_all = storage.select_all
storage.select_all = function()
  error("unexpected storage read during live follow")
end
assert(select_dock_note(scope, handoff_tab, second_note.id))
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = home_buf })
local followed = vim.wait(1500, function()
  local snapshot_now = diff.get_session(handoff_tab)
  if not snapshot_now or snapshot_now.right_relpath ~= "b.txt" then
    return false
  end
  if vim.api.nvim_get_current_win() ~= churned_dock.list_win
      or vim.api.nvim_get_current_buf() ~= home_buf then
    return false
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(handoff_tab)) do
    if vim.api.nvim_win_get_buf(win) == snapshot_now.right_buf then
      return vim.api.nvim_win_get_cursor(win)[1] == 2
    end
  end
  return false
end)
storage.select_all = original_select_all
if not followed then
  local snapshot_now = diff.get_session(handoff_tab)
  print("FOLLOW FAILURE DIAGNOSTIC " .. vim.inspect({
    current_tab = vim.api.nvim_get_current_tabpage(),
    handoff_tab = handoff_tab,
    current_win = vim.api.nvim_get_current_win(),
    dock_win = churned_dock.list_win,
    file = snapshot_now and snapshot_now.right_relpath,
    state = browser.snapshot(scope).state,
    attachment = session.get(handoff_tab),
    dock = browser.snapshot(scope).docks,
  }))
end
ok(followed, "live follow reaches b.txt right line 2 with list focus and no storage read")
ok(browser.snapshot(scope).state.follow_suppressed == false,
  "follow completion clears suppression")

assert(browser.open(scope, nil, { config = { follow = false } }))
assert(select_dock_note(scope, handoff_tab, note.id))
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = home_buf })
ok(browser.snapshot(scope).state.pending_follow == nil
  and diff.get_session(handoff_tab).right_relpath == "b.txt",
  "disabled follow is a silent no-op without a timer wait")

-- Review closure removes only its dock. The scope, notes, pure draft, and
-- shared compose body survive both review closures and a later real reopen.
assert(select_dock_note(scope, handoff_tab, note.id))
assert(browser.dispatch(scope, { kind = "compose_at_note", note = note }))
local live_draft = browser.snapshot(scope).compose_buf
vim.api.nvim_buf_set_lines(live_draft, 0, -1, false, { "live unsaved", "draft body" })
assert(browser.dispatch(scope, { kind = "draft_changed", body = "live unsaved\ndraft body" }))
local close_generation = browser.snapshot(scope).state.generation
vim.api.nvim_set_current_tabpage(handoff_tab)
diff.close()
vim.api.nvim_set_current_tabpage(second_tab)
diff.close()
local preserved = browser.snapshot(scope)
ok(preserved.state.lifecycle == "open" and #preserved.state.docks == 0
  and preserved.state.generation == close_generation
  and #preserved.state.ordered_notes == 2
  and preserved.state.draft.body == "live unsaved\ndraft body"
  and vim.api.nvim_buf_is_valid(home_buf)
  and vim.api.nvim_buf_is_valid(preserved.preview_buf)
  and vim.api.nvim_buf_is_valid(live_draft)
  and #vim.fn.win_findbuf(live_draft) == 0
  and not preserved.state.home_visible,
  "review close preserves notes, scope, generation, buffers, and unsaved draft hidden")

vim.cmd("HunkNotes open")
vim.cmd("HunkNotes")
local reopened_dock = assert(browser.snapshot(scope))
local reopened_compose
for _, dock in ipairs(reopened_dock.docks) do
  reopened_compose = dock.compose_win
end
ok(reopened_dock.list_buf == home_buf and reopened_dock.compose_buf == live_draft
  and reopened_dock.state.draft.body == "live unsaved\ndraft body"
  and #reopened_dock.state.ordered_notes == 2
  and vim.api.nvim_win_get_buf(reopened_compose) == live_draft
  and table.concat(vim.api.nvim_buf_get_lines(live_draft, 0, -1, false), "\n")
    == "live unsaved\ndraft body",
  "real review reopen reuses the preserved browser and re-docks the live draft")

diff.close()
browser.reset()
if failed > 0 then
  error("live browser failed: " .. failed .. " check(s)")
end
print("LIVE BROWSER PASS")
