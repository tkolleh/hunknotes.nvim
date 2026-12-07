-- live_workflow.lua — live integration: real DiffBandit + hunknotes, headless.
--
--   DIFFBANDIT_DIR=/path/to/diffbandit.nvim nvim --headless -u NONE -i NONE \
--     -l tests/live_workflow.lua

local diffbandit_dir = os.getenv("DIFFBANDIT_DIR")
if not diffbandit_dir then
  error("DIFFBANDIT_DIR is required")
end

local repo_root = vim.fn.getcwd()
vim.opt.rtp:prepend(repo_root)
vim.opt.rtp:prepend(diffbandit_dir)

-- Isolate persistence from the real data dir.
vim.env.HUNKNOTES_DATA_DIR = vim.fn.tempname()

local failed = 0
local function ok(cond, msg)
  if cond then
    print("  ok  " .. msg)
  else
    failed = failed + 1
    print("FAIL  " .. msg)
  end
end

-- 1. Fixture: a temp git repo with two modified files (working-tree diff).
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local function sh(cmd)
  vim.fn.system(cmd)
end
local function write(path, lines)
  local f = io.open(tmp .. "/" .. path, "w")
  f:write(table.concat(lines, "\n") .. "\n")
  f:close()
end
write("a.txt", { "a1", "a2", "a3" })
write("b.txt", { "b1", "b2", "b3" })
sh(string.format("git -C %s init -q", tmp))
sh(string.format("git -C %s add .", tmp))
sh(string.format("git -C %s -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q -m init", tmp))
write("a.txt", { "a1", "A2 changed", "a3" })
write("b.txt", { "b1", "B2 changed", "b3" })
vim.fn.chdir(tmp)

-- 2. Setup hunknotes and open a worktree diff through the adapter.
require("hunknotes").setup({})
local browser = require("hunknotes.browser")
local commands = require("hunknotes.commands")
local diff = require("hunknotes.diff")
local notes = require("hunknotes.notes")
local session = require("hunknotes.session")
local store = require("hunknotes.store")
local marks = require("hunknotes.marks")

local _, oerr = diff.open_worktree()
ok(oerr == nil, "open_worktree succeeds: " .. tostring(oerr))

local tab = vim.api.nvim_get_current_tabpage()
local snap = diff.get_session(tab)
ok(snap ~= nil, "engine snapshot exists")
ok(snap and snap.kind == "diff", "session kind is diff")
ok(snap and vim.api.nvim_buf_is_valid(snap.left_buf), "left_buf is valid")
ok(snap and vim.api.nvim_buf_is_valid(snap.right_buf), "right_buf is valid")
ok(session.get(tab) ~= nil, "hunknotes attached")
local scope = session.get(tab).storage_scope
local ns = marks.namespace()

--- Show a diff pane buffer in the review tab and put the cursor on `line`.
--- The browser dock splits can otherwise own the current window.
local function show_pane(bufnr, line)
  local wins = vim.api.nvim_tabpage_list_wins(tab)
  for _, win in ipairs(wins) do
    if vim.api.nvim_win_get_buf(win) == bufnr then
      vim.api.nvim_set_current_win(win)
      vim.api.nvim_win_set_cursor(win, { line, 0 })
      return win
    end
  end
  local current = assert(diff.get_session(tab))
  for _, win in ipairs(wins) do
    local buf = vim.api.nvim_win_get_buf(win)
    if buf == current.left_buf or buf == current.right_buf then
      vim.api.nvim_win_set_buf(win, bufnr)
      vim.api.nvim_set_current_win(win)
      vim.api.nvim_win_set_cursor(win, { line, 0 })
      return win
    end
  end
  error("no diff pane window available for the target buffer")
end

local function snapshot()
  return assert(browser.snapshot(session.get(tab).scope))
end

--- Save the live diff-triggered compose draft with `text`, then return the
--- durable note. The draft is already focused by commands.add.
local function save_compose(text)
  local current = snapshot()
  assert(current.compose_buf, "diff compose did not open a draft")
  assert(current.docks[1], "diff compose did not dock a browser")
  vim.api.nvim_set_current_win(current.docks[1].compose_win)
  vim.api.nvim_buf_set_lines(current.compose_buf, 0, -1, false, { text })
  vim.cmd("write")
  vim.wait(30)
  for _, note in ipairs(notes.list(tab) or {}) do
    if note.text == text then
      return note
    end
  end
  return nil
end

local function mark_details(bufnr)
  return vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
end

-- 3. Add a left note through the diff-pane compose flow.
show_pane(snap.left_buf, 2)
commands.add()
local left = save_compose("left note")
ok(left ~= nil, "left note saved through the compose pane")
ok(left and left.target.side == "left", "left note side is left")
local left_marks = mark_details(snap.left_buf)
ok(#left_marks == 1, "left mark on left pane")
ok(#left_marks == 1 and left_marks[1][4].virt_text[1][1] == "📝"
  and left_marks[1][4].virt_text_pos == "eol",
  "left mark is the default 📝 end-of-line virtual text")
ok(#mark_details(snap.right_buf) == 0, "no mark on right pane")

-- 4. Add a right note (renders independently on the right pane).
show_pane(snap.right_buf, 2)
commands.add()
local right = save_compose("right note")
ok(right ~= nil, "right note saved through the compose pane")
ok(right and right.target.side == "right", "right note side is right")
ok(#mark_details(snap.left_buf) == 1, "left mark still present")
local right_marks = mark_details(snap.right_buf)
ok(#right_marks == 1, "right mark on right pane")
ok(#right_marks == 1 and right_marks[1][4].virt_text[1][1] == "📝"
  and right_marks[1][4].virt_text_pos == "eol",
  "right mark is the default 📝 end-of-line virtual text")

-- 5. Adding from a non-diff-pane buffer is rejected without a durable write.
local before_reject = store.count(scope)
vim.cmd("below split")
local scratch = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(0, scratch)
local rejected = {}
local original_notify = vim.notify
vim.notify = function(message)
  rejected[#rejected + 1] = tostring(message)
end
commands.add()
vim.notify = original_notify
ok(store.count(scope) == before_reject, "panel/gutter add writes no note")
ok(#rejected > 0 and rejected[#rejected]:find("not on a diff pane", 1, true) ~= nil,
  "panel/gutter add is rejected: " .. tostring(rejected[#rejected]))
local scratch_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_close(scratch_win, true)

-- 6. Switching files keeps notes and does not leak marks onto the other file.
local jumped = diff.jump_to_file(tab, "b.txt")
ok(jumped == true, "jump to b.txt succeeds")
ok(store.count(scope) == 2, "notes survive file switch")
local snap2 = diff.get_session(tab)
ok(snap2 and snap2.left_relpath == "b.txt", "session now shows b.txt")
ok(#mark_details(snap2.left_buf) == 0, "no leaked left mark on b.txt")
ok(#mark_details(snap2.right_buf) == 0, "no leaked right mark on b.txt")

-- 7. Milestone: write a left note, then list, jump to, and export it.
show_pane(snap2.left_buf, 2)
commands.add()
local milestone = save_compose("milestone note")
ok(milestone ~= nil, "milestone note saved through the compose pane")
ok(milestone and milestone.target.path == "b.txt", "milestone note anchors to b.txt")
ok(milestone and milestone.target.side == "left", "milestone note side is left")

local list, listerr = notes.list(tab)
ok(list ~= nil and #list == 3, "list returns all notes: " .. tostring(listerr))

local jok, jerr = notes.jump(tab, milestone)
ok(jok == true, "jump to note succeeds: " .. tostring(jerr))
ok(vim.api.nvim_get_current_buf() == snap2.left_buf, "jump lands on the left pane")
ok(vim.api.nvim_win_get_cursor(0)[1] == 2, "jump lands on line 2")

local md, mderr = notes.export_markdown(tab)
ok(md ~= nil, "export succeeds: " .. tostring(mderr))
ok(md:find("b.txt", 1, true) ~= nil, "export includes the old path")
ok(md:find("left line 2", 1, true) ~= nil, "export includes side and line")
ok(md:find("milestone note", 1, true) ~= nil, "export includes the note text")

-- 8. Closing and reopening the same HEAD preserves the canonical scope and notes.
local closed = diff.close()
ok(closed == true, "review closes without deleting notes")
ok(session.get_scope(scope) ~= nil, "scope registry survives review close")
ok(store.count(scope) == 3, "note cache survives review close")

local _, reopen_err = diff.open_worktree()
ok(reopen_err == nil, "same-HEAD review reopens: " .. tostring(reopen_err))
local reopened_tab = vim.api.nvim_get_current_tabpage()
local reopened_att = session.get(reopened_tab)
ok(reopened_att ~= nil, "hunknotes reattaches after review close")
ok(reopened_att and reopened_att.storage_scope == scope, "reopen resolves the identical canonical scope")
local reopened_notes, reopened_list_err = notes.list(reopened_tab)
ok(reopened_list_err == nil and #reopened_notes == 3, "all notes are listed after close/reopen")
ok(reopened_notes and reopened_notes[1].scope == scope, "reloaded notes carry their canonical scope")

browser.reset()

if failed > 0 then
  error("live workflow failed: " .. failed .. " check(s)")
end
print("LIVE WORKFLOW PASS")
