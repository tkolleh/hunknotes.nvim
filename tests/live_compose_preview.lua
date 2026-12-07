-- live_compose_preview.lua — two-buffer compose pane against real Git, DuckDB,
-- and DiffBandit.
--
--   DIFFBANDIT_DIR=/path/to/diffbandit.nvim nvim --headless -u NONE -i NONE \
--     -l tests/live_compose_preview.lua
--
-- Every note assertion reads the real DuckDB file, not only the in-memory
-- store cache. The data directory is a fresh temp directory.

local diffbandit_dir = os.getenv("DIFFBANDIT_DIR")
if not diffbandit_dir then
  error("DIFFBANDIT_DIR is required")
end

local repo_root = vim.fn.getcwd()
vim.opt.rtp:prepend(repo_root)
vim.opt.rtp:prepend(diffbandit_dir)
vim.env.HUNKNOTES_DATA_DIR = vim.fn.tempname()
vim.fn.mkdir(vim.env.HUNKNOTES_DATA_DIR, "p")

local failed = 0
local function ok(condition, message)
  if condition then
    print("  ok  " .. message)
  else
    failed = failed + 1
    print("FAIL  " .. message)
  end
end

-- Fixture: one repository with two modified files.
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local function git(...)
  local args = { "git", "-C", tmp }
  for _, arg in ipairs({ ... }) do
    args[#args + 1] = arg
  end
  vim.fn.system(args)
end
local function write(path, lines)
  local file = io.open(tmp .. "/" .. path, "w")
  file:write(table.concat(lines, "\n") .. "\n")
  file:close()
end
write("a.txt", { "a1", "a2", "a3" })
write("b.txt", { "b1", "b2", "b3" })
git("init", "-q")
git("add", ".")
git("-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false",
  "commit", "-q", "-m", "init")
write("a.txt", { "a1", "A2 changed", "a3" })
write("b.txt", { "b1", "B2 changed", "b3" })
vim.fn.chdir(tmp)

require("hunknotes").setup({})
vim.cmd("runtime plugin/hunknotes.lua")
local browser = require("hunknotes.browser")
local diff = require("hunknotes.diff")
local model = require("hunknotes.model")
local notes = require("hunknotes.notes")
local session = require("hunknotes.session")
local storage = require("hunknotes.storage")
local store = require("hunknotes.store")

local scope

local function invoke(buf, lhs)
  local callback = vim.api.nvim_buf_call(buf, function()
    local mapping = vim.fn.maparg(lhs, "n", false, true)
    assert(mapping.callback, "missing live mapping " .. lhs)
    return mapping.callback
  end)
  return callback()
end

--- Invoke the current buffer's mapping without nvim_buf_call restoring the
--- entry window afterwards; needed when the mapping itself changes focus.
local function press_current(lhs)
  local mapping = vim.fn.maparg(lhs, "n", false, true)
  assert(mapping.callback, "missing current mapping " .. lhs)
  return mapping.callback()
end

local function lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function preview_text(opened)
  return table.concat(lines(opened.preview_buf), "\n")
end

local function winbar(win)
  return vim.api.nvim_get_option_value("winbar", { win = win })
end

local function draft_text(opened)
  return table.concat(lines(opened.compose_buf), "\n")
end

local function live_compose_win(opened)
  local snapshot = browser.snapshot(opened.state.scope)
  if snapshot.compose_win and vim.api.nvim_win_is_valid(snapshot.compose_win) then
    return snapshot.compose_win
  end
  for _, dock in ipairs(snapshot.docks or {}) do
    if vim.api.nvim_win_is_valid(dock.compose_win)
        and vim.api.nvim_win_get_buf(dock.compose_win) == snapshot.compose_buf then
      return dock.compose_win
    end
  end
  return nil
end

local function save_compose(opened, body_lines)
  local snapshot = browser.snapshot(opened.state.scope)
  assert(snapshot.compose_buf, "no live draft to save")
  local win = live_compose_win(opened)
  assert(win, "no compose window shows the draft")
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_buf_set_lines(snapshot.compose_buf, 0, -1, false, body_lines)
  vim.cmd("write")
  vim.wait(30)
end

local function start_draft(opened, lhs, body_lines)
  vim.api.nvim_set_current_win(opened.dock_list_win)
  invoke(opened.list_buf, lhs)
  local snapshot = browser.snapshot(opened.state.scope)
  assert(snapshot.compose_buf, "compose did not open a draft")
  -- nvim_buf_call restores the window that was current when the mapping ran;
  -- make the draft window current so :w and BufLeave exercise the draft.
  vim.api.nvim_set_current_win(opened.dock_compose_win)
  if body_lines then
    vim.api.nvim_buf_set_lines(snapshot.compose_buf, 0, -1, false, body_lines)
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = snapshot.compose_buf })
  end
  return snapshot
end

local function db_notes()
  local db = storage.path_for(scope.key)
  local output = vim.fn.system({
    "duckdb", db, "-json", "-c",
    "SELECT id, text, target_kind, path, side, start_line, end_line, created_at, modified_at "
      .. "FROM notes ORDER BY created_at, id",
  })
  assert(vim.v.shell_error == 0, "duckdb query failed: " .. output)
  local first = output:find("%[", 1, false)
  if not first then
    return {}
  end
  local decoded_ok, decoded = pcall(vim.json.decode, output:sub(first))
  assert(decoded_ok, "duckdb json decode failed: " .. output)
  return decoded
end

local function db_texts()
  local texts = {}
  for _, row in ipairs(db_notes()) do
    texts[row.text] = (texts[row.text] or 0) + 1
  end
  return texts
end

local function make_destination(opened)
  vim.api.nvim_set_current_win(opened.dock_list_win)
  vim.cmd("below split")
  local win = vim.api.nvim_get_current_win()
  vim.cmd("enew")
  vim.api.nvim_set_current_win(opened.dock_list_win)
  return win
end

-- Real review + durable seed notes.
local _, open_err = diff.open_worktree()
ok(open_err == nil, "real review opens: " .. tostring(open_err))
local tab = vim.api.nvim_get_current_tabpage()
local attachment = session.get(tab)
ok(attachment and attachment.scope ~= nil, "canonical scope was captured")
scope = attachment.scope
local snapshot = diff.get_session(tab)

local function note(id, text, target, created_at)
  local value = model.note(id, "tester", text, target)
  value.scope = scope.key
  value.branch_name = scope.branch_name
  value.commit_oid = scope.commit_oid
  value.commit_sha = scope.commit_sha
  value.created_at = created_at
  value.resolved = false
  return value
end
assert(store.add(scope.key, note("older-note", "older first\nolder second",
  model.target_line("a.txt", "left", 2), 100)))
assert(store.add(scope.key, note("newer-note", "newer first\nnewer second",
  model.target_line("b.txt", "right", 2), 200)))
ok(#db_notes() == 2, "two notes are durable before the browser opens")

-- 0. The real diff-pane mapping must leave focus in the compose draft after
-- deferred engine/browser callbacks settle. Regression: the first-open handoff
-- closed home while focus was transiently on a DiffBandit helper window; its
-- WinEnter handler deferred focus back to a source pane, whose BufLeave then
-- cancelled the empty draft.
local left_win
for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
  if vim.api.nvim_win_get_buf(win) == snapshot.left_buf then
    left_win = win
    break
  end
end
assert(left_win, "real left diff pane is visible")
vim.api.nvim_set_current_win(left_win)
vim.api.nvim_win_set_cursor(left_win, { 2, 0 })
local add_mapping = vim.fn.maparg("<localleader>ha", "n", false, true)
ok(add_mapping.callback ~= nil, "real <localleader>ha mapping is installed on the diff pane")
add_mapping.callback()
local mapped = browser.snapshot(scope)
ok(mapped and mapped.state.draft ~= nil and mapped.compose_buf ~= nil,
  "real <localleader>ha opens a draft")
local mapped_win = live_compose_win(mapped)
ok(mapped_win ~= nil and vim.api.nvim_get_current_win() == mapped_win,
  "real <localleader>ha focuses the compose draft immediately")
vim.wait(100)
local settled_mapping = browser.snapshot(scope)
ok(settled_mapping.state.draft ~= nil
    and settled_mapping.compose_buf == mapped.compose_buf,
  "the mapped draft survives deferred callbacks")
mapped_win = live_compose_win(settled_mapping)
ok(mapped_win ~= nil and vim.api.nvim_get_current_win() == mapped_win,
  "focus stays in the compose draft after deferred callbacks settle")
ok(#db_notes() == 2, "deferred callbacks do not turn the empty draft into a note")
press_current("<Esc>")
vim.wait(30)
ok(browser.snapshot(scope).state.draft == nil, "the mapping regression draft cancels")
browser.reset()

local opened = assert(browser.open(scope, store.for_project(scope.key), {
  context = {
    tabpage = tab,
    engine_session_id = attachment.engine_session_id,
    bufnr = snapshot.left_buf,
  },
}))
local handed = assert(browser.review_opened(scope, tab))
local dock = handed.docks[1]
assert(dock)
opened.dock_list_win = dock.list_win
opened.dock_compose_win = dock.compose_win
opened.list_buf = handed.list_buf
opened.preview_buf = handed.preview_buf

local function sync_list()
  vim.api.nvim_set_current_win(opened.dock_list_win)
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
end

vim.api.nvim_set_current_win(opened.dock_list_win)
vim.api.nvim_win_set_cursor(opened.dock_list_win, { 2, 0 })
sync_list()

-- 1. Read-only preview with the complete highlighted note text.
local current = browser.snapshot(scope)
ok(current.compose_buf == nil, "idle compose pane has no draft")
ok(vim.api.nvim_win_get_buf(opened.dock_compose_win) == current.preview_buf,
  "idle compose pane shows the preview buffer")
ok(vim.api.nvim_get_option_value("modifiable", { buf = current.preview_buf }) == false,
  "preview is read-only")
ok(vim.api.nvim_get_option_value("buftype", { buf = current.preview_buf }) == "nofile"
  and vim.api.nvim_get_option_value("filetype", { buf = current.preview_buf }) == "hunknotes-preview",
  "preview carries the minimal nofile filetype")
ok(preview_text(current) == "newer first\nnewer second",
  "preview shows the highlighted note's complete multiline text")
ok(winbar(opened.dock_compose_win) == "Preview: right line 2 b.txt",
  "idle compose winbar shows Preview and the target")

-- 2. j/k-style cursor movement follows selection.
vim.api.nvim_win_set_cursor(opened.dock_list_win, { 3, 0 })
sync_list()
ok(preview_text(browser.snapshot(scope)) == "older first\nolder second",
  "preview follows the list cursor to the older note")
vim.api.nvim_win_set_cursor(opened.dock_list_win, { 2, 0 })
sync_list()
ok(preview_text(browser.snapshot(scope)) == "newer first\nnewer second",
  "preview follows the list cursor back to the newer note")

-- 3. i shows a fresh draft and freezes the preview.
local drafting = start_draft(opened, "i")
ok(drafting.state.draft and drafting.state.draft.body == "", "i opens an empty draft")
ok(drafting.compose_buf ~= nil and vim.api.nvim_win_get_buf(opened.dock_compose_win) == drafting.compose_buf,
  "the draft buffer replaces the preview")
ok(draft_text(drafting) == "", "the draft starts empty")
ok(preview_text(drafting) == "newer first\nnewer second", "preview is frozen while drafting")
ok(winbar(opened.dock_compose_win) == "New note: right line 2 b.txt",
  "live draft winbar shows New note and the target")

-- 6. Empty :w is rejected and keeps the draft live.
local before_empty = #db_notes()
vim.cmd("write")
-- The rejection is synchronous; assert before any event-loop yield so an
-- unrelated engine focus change cannot count as a BufLeave.
local empty_saved = browser.snapshot(scope)
ok(empty_saved.state.draft ~= nil and empty_saved.compose_buf == drafting.compose_buf,
  "empty :w keeps the draft open")
ok(#db_notes() == before_empty, "empty :w writes no durable row")
ok(vim.api.nvim_win_get_buf(opened.dock_compose_win) == drafting.compose_buf,
  "the rejected draft stays visible")
ok(winbar(opened.dock_compose_win) == "New note: right line 2 b.txt",
  "a rejected :w keeps the New note winbar")

-- 5. <Esc> abandons without a write and restores the preview.
vim.api.nvim_set_current_win(opened.dock_compose_win)
press_current("<Esc>")
local esc_focused_list = vim.api.nvim_get_current_win() == opened.dock_list_win
vim.wait(30)
local escaped = browser.snapshot(scope)
ok(escaped.state.draft == nil and escaped.compose_buf == nil, "<Esc> closes the draft")
ok(#db_notes() == before_empty, "<Esc> writes no durable row")
ok(vim.api.nvim_win_get_buf(opened.dock_compose_win) == escaped.preview_buf,
  "<Esc> restores the preview buffer")
ok(esc_focused_list, "<Esc> returns focus to the list")
ok(winbar(opened.dock_compose_win) == "Preview: right line 2 b.txt",
  "<Esc> restores the Preview winbar")

-- 4. :w saves, refreshes the list, restores the preview, and focuses the list.
local before_save = #db_notes()
local saving = start_draft(opened, "i", { "saved first", "saved second" })
ok(saving.compose_buf and vim.api.nvim_win_get_buf(opened.dock_compose_win) == saving.compose_buf,
  ":w draft is visible before saving")
vim.cmd("write")
vim.wait(50)
local saved = browser.snapshot(scope)
ok(#db_notes() == before_save + 1 and db_texts()["saved first\nsaved second"] == 1,
  ":w writes the complete multiline row to the real DB")
ok(saved.state.draft == nil and saved.compose_buf == nil, ":w closes the draft")
ok(vim.api.nvim_win_get_buf(opened.dock_compose_win) == saved.preview_buf,
  ":w restores the preview buffer")
ok(vim.api.nvim_get_current_win() == opened.dock_list_win, ":w returns focus to the list")
local list_text = table.concat(lines(opened.list_buf), "\n")
ok(list_text:find("saved first saved second", 1, true) ~= nil,
  ":w refreshes the list with the saved row")
ok(preview_text(saved) == "newer first\nnewer second",
  "preview re-renders from the current list row after save")
ok(winbar(opened.dock_compose_win) == "Preview: right line 2 b.txt",
  ":w restores the Preview winbar")

-- 7. Dirty BufLeave saves and keeps the author's destination focus.
local destination = make_destination(opened)
local before_leave = #db_notes()
local leaving = start_draft(opened, "i", { "left saved", "second line" })
vim.api.nvim_set_current_win(destination)
vim.wait(50)
local left = browser.snapshot(scope)
ok(#db_notes() == before_leave + 1 and db_texts()["left saved\nsecond line"] == 1,
  "dirty BufLeave saves to the real DB")
ok(left.state.draft == nil and left.compose_buf == nil, "dirty BufLeave closes the draft")
ok(vim.api.nvim_get_current_win() == destination,
  "dirty BufLeave leaves focus on the author's destination")
ok(vim.api.nvim_win_get_buf(opened.dock_compose_win) == left.preview_buf,
  "dirty BufLeave restores the preview in place")
ok(winbar(opened.dock_compose_win) == "Preview: right line 2 b.txt",
  "dirty BufLeave restores the Preview winbar")

-- 8. Empty and unchanged drafts close silently on BufLeave.
local before_clean = #db_notes()
vim.api.nvim_set_current_win(opened.dock_list_win)
invoke(opened.list_buf, "i")
vim.api.nvim_set_current_win(opened.dock_compose_win)
vim.api.nvim_set_current_win(destination)
vim.wait(30)
local empty_left = browser.snapshot(scope)
ok(empty_left.state.draft == nil and #db_notes() == before_clean,
  "empty BufLeave closes without a durable write")

vim.api.nvim_set_current_win(opened.dock_list_win)
vim.api.nvim_win_set_cursor(opened.dock_list_win, { 2, 0 })
sync_list()
invoke(opened.list_buf, "e")
local edit_draft = browser.snapshot(scope)
ok(edit_draft.state.draft and draft_text(edit_draft) ~= "", "e prefills the complete note body")
vim.api.nvim_set_current_win(opened.dock_compose_win)
vim.api.nvim_set_current_win(destination)
vim.wait(30)
local unchanged = browser.snapshot(scope)
ok(unchanged.state.draft == nil and #db_notes() == before_clean,
  "unchanged edit BufLeave closes without bumping modified_at")

-- 9. A failing leave save keeps the draft open and reports.
local failures = {}
assert(browser.open(scope, nil, {
  add_target = function()
    return nil, "live leave failure"
  end,
  notify = function(message)
    failures[#failures + 1] = message
  end,
}))
vim.api.nvim_set_current_win(opened.dock_list_win)
invoke(opened.list_buf, "i")
local failing = browser.snapshot(scope)
vim.api.nvim_buf_set_lines(failing.compose_buf, 0, -1, false, { "cannot save" })
vim.api.nvim_exec_autocmds("TextChanged", { buffer = failing.compose_buf })
local before_failure = #db_notes()
vim.api.nvim_set_current_win(opened.dock_compose_win)
vim.api.nvim_set_current_win(destination)
vim.wait(50)
local failed_leave = browser.snapshot(scope)
ok(failed_leave.state.draft ~= nil and failed_leave.compose_buf == failing.compose_buf,
  "failed leave save keeps the draft open")
ok(#db_notes() == before_failure, "failed leave save writes no row")
ok(vim.api.nvim_win_get_buf(opened.dock_compose_win) == failing.compose_buf,
  "failed leave keeps the draft visible")
ok(failures[#failures] == "live leave failure", "failed leave reports the error")
ok(vim.api.nvim_get_current_win() == destination, "failed leave keeps the destination focus")
invoke(failing.compose_buf, "<Esc>")
vim.wait(30)
assert(browser.open(scope, nil, { add_target = notes.add_target }))
ok(browser.snapshot(scope).state.draft == nil, "abandoning the failed draft succeeds")

-- 10. q with a dirty draft abandons without saving.
vim.api.nvim_set_current_win(opened.dock_list_win)
invoke(opened.list_buf, "i")
local quitting = browser.snapshot(scope)
vim.api.nvim_buf_set_lines(quitting.compose_buf, 0, -1, false, { "abandon on q" })
vim.api.nvim_exec_autocmds("TextChanged", { buffer = quitting.compose_buf })
local before_quit = #db_notes()
invoke(quitting.compose_buf, "q")
vim.wait(30)
local closed = browser.snapshot(scope)
ok(closed.state.lifecycle == "closed", "q closes the browser")
ok(#db_notes() == before_quit, "q writes no durable row")
ok(not vim.api.nvim_buf_is_valid(quitting.compose_buf), "q wipes the live draft buffer")
ok(diff.get_session(tab) ~= nil, "q preserves the real review")

-- 11. Review close preserves a live draft hidden; a later review re-docks it.
local reopened = assert(browser.open(scope, nil, {
  context = {
    tabpage = tab,
    engine_session_id = attachment.engine_session_id,
    bufnr = snapshot.left_buf,
  },
}))
local rehanded = assert(browser.review_opened(scope, tab))
local redock = rehanded.docks[1]
assert(redock)
vim.api.nvim_set_current_win(redock.list_win)
invoke(rehanded.list_buf, "i")
local preserved_draft = browser.snapshot(scope)
local keep_buf = preserved_draft.compose_buf
vim.api.nvim_buf_set_lines(keep_buf, 0, -1, false, { "survives review", "close" })
vim.api.nvim_exec_autocmds("TextChanged", { buffer = keep_buf })
local before_close = #db_notes()

diff.close()
vim.wait(1000, function()
  return #browser.snapshot(scope).state.docks == 0
end)
local preserved = browser.snapshot(scope)
ok(preserved.state.lifecycle == "open" and #preserved.state.docks == 0,
  "review close keeps the browser open without docks")
ok(preserved.state.draft ~= nil and preserved.compose_buf == keep_buf,
  "review close preserves the live draft")
ok(vim.api.nvim_buf_is_valid(keep_buf) and #vim.fn.win_findbuf(keep_buf) == 0,
  "the preserved draft buffer survives hidden")
ok(#db_notes() == before_close, "review close performs no durable write")

local _, reopen_err = diff.open_worktree()
ok(reopen_err == nil, "a later review of the same project opens")
local later_tab = vim.api.nvim_get_current_tabpage()
local later = assert(browser.review_opened(scope, later_tab))
local later_dock = later.docks[1]
ok(later_dock and vim.api.nvim_win_get_buf(later_dock.compose_win) == keep_buf,
  "re-docking shows the preserved live draft")
ok(later.state.draft and later.state.draft.body == "survives review\nclose",
  "the re-docked draft keeps its complete body")
ok(vim.api.nvim_get_option_value("bufhidden", { buf = keep_buf }) == "wipe",
  "the displayed draft carries bufhidden=wipe again")

browser.reset()
diff.close()
if failed > 0 then
  error("live compose preview failed: " .. failed .. " check(s)")
end
print("LIVE COMPOSE PREVIEW PASS")
