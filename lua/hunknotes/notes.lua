--- hunknotes.notes — note actions.
---
--- Resolves targets from explicit pane snapshots, builds notes with stable ids,
--- and persists scoped mutations. Cached notes are refreshed only after durable
--- success.

local diff = require("hunknotes.diff")
local target = require("hunknotes.target")
local model = require("hunknotes.model")
local store = require("hunknotes.store")
local session = require("hunknotes.session")
local marks = require("hunknotes.marks")
local export_mod = require("hunknotes.export")

local M = {}

local function copy(value)
  return vim.deepcopy(value)
end

-- Stable, collision-resistant note id: survives restarts (unlike a counter).
local function next_id()
  local seed = table.concat({
    tostring(os.time()),
    tostring(vim.uv.os_getpid()),
    tostring(vim.uv.hrtime()),
    tostring(math.random(0, 2^53)),
  }, ":")
  return vim.fn.sha256(seed):sub(1, 32)
end

local function default_author()
  return vim.env.USER or "local"
end

local function win_for_buffer(tabpage, bufnr)
  if not bufnr or not vim.api.nvim_tabpage_is_valid(tabpage) then
    return nil
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then
      return win
    end
  end
  return nil
end

local function context_window(context, snapshot)
  local tabpage = context.tabpage
  if not tabpage or not vim.api.nvim_tabpage_is_valid(tabpage) then
    return nil, nil, "review tab is no longer valid"
  end

  local bufnr = context.bufnr
  local win = win_for_buffer(tabpage, bufnr)
  if win and diff.side_for_buffer(tabpage, bufnr) then
    return win, bufnr
  end

  local current_win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_tabpage(current_win) == tabpage then
    bufnr = vim.api.nvim_win_get_buf(current_win)
    if diff.side_for_buffer(tabpage, bufnr) then
      return current_win, bufnr
    end
  end

  -- The public engine snapshot deliberately omits last_source_win. Prefer the
  -- right pane when no captured source survives, matching DiffBandit's default.
  for _, candidate in ipairs({ snapshot.right_buf, snapshot.left_buf }) do
    win = win_for_buffer(tabpage, candidate)
    if win then
      return win, candidate
    end
  end
  return nil, nil, "no diff pane found for the captured review"
end

--- Capture the current source identity at browser open without requiring the
--- engine's private window fields. The cursor is read again when compose starts.
---@param context table|nil ({ tabpage, engine_session_id, bufnr? })
---@return table|nil context
function M.capture_context(context)
  if not context or not context.tabpage then
    return copy(context)
  end
  local captured = copy(context)
  local snapshot = diff.get_session(captured.tabpage)
  if not snapshot then
    return captured
  end
  local current_tab = vim.api.nvim_get_current_tabpage()
  local current_buf = vim.api.nvim_get_current_buf()
  if current_tab == captured.tabpage and diff.side_for_buffer(captured.tabpage, current_buf) then
    captured.bufnr = current_buf
    captured.side = diff.side_for_buffer(captured.tabpage, current_buf)
    return captured
  end
  captured.side = diff.side_for_buffer(captured.tabpage, captured.bufnr) or captured.side
  if not captured.bufnr then
    captured.bufnr = snapshot.right_buf or snapshot.left_buf
    captured.side = captured.bufnr == snapshot.right_buf and "right" or "left"
  end
  return captured
end

--- Revalidate captured source identity after the engine replaces pane buffers.
--- The remembered side is preserved even when its old buffer no longer exists.
function M.refresh_context(context)
  local captured = copy(context)
  if not captured or not captured.tabpage then
    return captured
  end
  local snapshot = diff.get_session(captured.tabpage)
  if not snapshot or (captured.engine_session_id and snapshot.id ~= captured.engine_session_id) then
    return captured
  end
  local side = diff.side_for_buffer(captured.tabpage, captured.bufnr) or captured.side
  if side == "left" then
    captured.bufnr = snapshot.left_buf
    captured.side = "left"
  elseif side == "right" then
    captured.bufnr = snapshot.right_buf
    captured.side = "right"
  else
    captured.bufnr = snapshot.right_buf or snapshot.left_buf
    captured.side = captured.bufnr == snapshot.right_buf and "right" or "left"
  end
  return captured
end

--- Resolve a line/range/file target from an explicit pane buffer and line.
---@param tabpage number
---@param opts table ({ bufnr, line, range?, file? })
---@return table|nil target
---@return string|nil error
function M.resolve_at(tabpage, opts)
  opts = opts or {}
  local snapshot = diff.get_session(tabpage)
  if not snapshot then
    return nil, "no active DiffBandit session"
  end
  local side = diff.side_for_buffer(tabpage, opts.bufnr)
  local left_path, right_path = diff.get_paths(tabpage)
  local snap = { side = side, left_path = left_path, right_path = right_path }
  if opts.file then
    return target.resolve_file(snap)
  end
  local range = opts.range
  if range and range.first and range.last and range.first ~= range.last then
    return target.resolve_range(snap, range.first, range.last)
  end
  return target.resolve_line(snap, opts.line)
end

--- Resolve the captured review's current diff-cursor target. No compose/list
--- buffer is consulted; a stale engine session id is rejected.
---@param context table|nil
---@return table|nil target
---@return string|nil error
function M.resolve_context(context)
  if not context or not context.tabpage then
    return nil, "no captured DiffBandit context"
  end
  local snapshot = diff.get_session(context.tabpage)
  if not snapshot then
    return nil, "no active DiffBandit session"
  end
  if context.engine_session_id and snapshot.id ~= context.engine_session_id then
    return nil, "captured DiffBandit session is no longer active"
  end
  context = M.refresh_context(context)
  local win, bufnr, err = context_window(context, snapshot)
  if not win then
    return nil, err
  end
  local line = vim.api.nvim_win_get_cursor(win)[1]
  return M.resolve_at(context.tabpage, { bufnr = bufnr, line = line })
end

--- Resolve a target from the current cursor/selection in `tabpage`.
---@param tabpage number
---@param range table|nil ({ first, last })
---@param file boolean add a file note (ignores line/range)
---@return table|nil target
---@return string|nil error
function M.resolve(tabpage, range, file)
  return M.resolve_at(tabpage, {
    bufnr = vim.api.nvim_get_current_buf(),
    line = vim.api.nvim_win_get_cursor(0)[1],
    range = range,
    file = file,
  })
end

--- Build a complete new note without performing storage I/O. opts may supply
--- id/author/now when a pure browser completion has already fixed those values,
--- and origin ({ branch_name, commit_oid, commit_sha }) captured from the
--- current review. Origin fields are informational only; an absent origin
--- leaves all three nil.
---@param scope_key string
---@param text string
---@param note_target table
---@param opts table|nil
---@return table|nil note
---@return string|nil error
function M.build_target(scope_key, text, note_target, opts)
  opts = opts or {}
  if text == nil or text == "" then
    return nil, "empty note"
  end
  local canonical = model.normalize_target(note_target)
  if not canonical then
    return nil, "note requires a valid target"
  end
  local note, err = model.note(opts.id or next_id(), opts.author or default_author(), text, canonical)
  if not note then
    return nil, err
  end
  note.scope = scope_key
  note.created_at = opts.now or opts.created_at or os.time()
  note.modified_at = nil
  note.resolved = false
  local origin = opts.origin or {}
  note.branch_name = origin.branch_name
  note.commit_oid = origin.commit_oid
  note.commit_sha = origin.commit_sha
  return note
end

--- Add a note at an explicit target in a captured scope.
---@param scope_key string
---@param text string
---@param note_target table
---@param opts table|nil ({ id?, author?, now? })
---@return table|nil stored note
---@return string|nil error
function M.add_target(scope_key, text, note_target, opts)
  local note, err = M.build_target(scope_key, text, note_target, opts)
  if not note then
    return nil, err
  end
  return store.add(scope_key, note)
end

--- Update only a note's body and modification time in a captured scope.
function M.update(scope_key, note_id, text, modified_at)
  if text == nil or text == "" then
    return nil, "empty note"
  end
  return store.update(scope_key, {
    id = note_id,
    text = text,
    modified_at = modified_at or os.time(),
  })
end

--- Delete one note by id in a captured scope.
function M.delete(scope_key, note_id)
  return store.delete(scope_key, note_id)
end

--- Set one note's resolved flag and modification time in a captured scope.
function M.resolve_note(scope_key, note_id, resolved, modified_at)
  return store.resolve(scope_key, note_id, resolved, modified_at or os.time())
end

--- List the current project's notes.
---@param tabpage number
---@return table[]|nil
---@return string|nil
function M.list(tabpage)
  local att = session.get(tabpage)
  if not att then
    return nil, "no hunknotes attachment"
  end
  return store.for_project(att.storage_scope)
end

local function source_path(snapshot, bufnr)
  if not snapshot then
    return nil
  end
  if bufnr == snapshot.left_buf then
    return snapshot.left_relpath or snapshot.left_path
  elseif bufnr == snapshot.right_buf then
    return snapshot.right_relpath or snapshot.right_path
  end
  return snapshot.right_relpath or snapshot.right_path
    or snapshot.left_relpath or snapshot.left_path
end

local function restore_origin(tabpage, origin)
  if origin.path and origin.path ~= source_path(diff.get_session(tabpage), origin.bufnr) then
    pcall(diff.jump_to_file, tabpage, origin.path)
  end
  if origin.tab and vim.api.nvim_tabpage_is_valid(origin.tab)
      and vim.api.nvim_get_current_tabpage() ~= origin.tab then
    pcall(vim.api.nvim_set_current_tabpage, origin.tab)
  end
  if origin.win and vim.api.nvim_win_is_valid(origin.win) then
    pcall(vim.api.nvim_set_current_win, origin.win)
    if origin.bufnr and vim.api.nvim_buf_is_valid(origin.bufnr)
        and vim.api.nvim_win_get_buf(origin.win) ~= origin.bufnr then
      pcall(vim.api.nvim_win_set_buf, origin.win, origin.bufnr)
    end
    if origin.cursor then
      pcall(vim.api.nvim_win_set_cursor, origin.win, origin.cursor)
    end
  end
end

local function jump_window(tabpage, bufnr, require_window)
  local win = win_for_buffer(tabpage, bufnr)
  if win then
    return win
  end
  if require_window then
    return nil, "pane window not found in the captured review"
  end
  -- Compatibility for the original picker and small headless unit fixtures:
  -- only the browser opts into strict existing-window navigation.
  return vim.api.nvim_get_current_win()
end

--- Jump to a note's location: go to its file, then land on its side and line.
--- Browser callers pass require_window=true so a missing pane never replaces
--- the list buffer. Post-switch validation failures restore the prior location
--- on a best-effort basis; stale targets are never rewritten.
---@param tabpage number
---@param note table
---@param opts table|nil ({ require_window?: boolean })
---@return boolean|nil
---@return string|nil
function M.jump(tabpage, note, opts)
  opts = opts or {}
  local t = note.target
  local before = diff.get_session(tabpage)
  local origin = {
    tab = vim.api.nvim_get_current_tabpage(),
    win = vim.api.nvim_get_current_win(),
    bufnr = vim.api.nvim_get_current_buf(),
    cursor = vim.api.nvim_win_get_cursor(0),
  }
  origin.path = source_path(before, origin.bufnr)

  local ok = diff.jump_to_file(tabpage, t.path)
  if not ok then
    return nil, "file not in the review: " .. t.path
  end

  local snapshot = diff.get_session(tabpage)
  if not snapshot then
    restore_origin(tabpage, origin)
    return nil, "session gone"
  end

  local bufnr
  if t.kind == "file" then
    local candidates = {}
    if origin.bufnr == snapshot.left_buf or origin.bufnr == snapshot.right_buf then
      candidates[#candidates + 1] = origin.bufnr
    end
    candidates[#candidates + 1] = snapshot.right_buf
    candidates[#candidates + 1] = snapshot.left_buf
    -- A file target has no side: use the captured source when visible, then
    -- whichever source window the engine actually shows.
    for _, candidate in ipairs(candidates) do
      if not bufnr and win_for_buffer(tabpage, candidate) then
        bufnr = candidate
      end
    end
    for _, candidate in ipairs(candidates) do
      if not bufnr and candidate and vim.api.nvim_buf_is_valid(candidate) then
        bufnr = candidate
      end
    end
  else
    bufnr = (t.side == "left") and snapshot.left_buf or snapshot.right_buf
  end
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    restore_origin(tabpage, origin)
    return nil, "pane not found for " .. tostring(t.side) .. " side"
  end

  local win, win_err = jump_window(tabpage, bufnr, opts.require_window)
  if not win then
    restore_origin(tabpage, origin)
    return nil, win_err
  end

  if t.kind ~= "file" then
    local line = (t.kind == "line") and t.line or t.first
    if not line or line < 1 or line > vim.api.nvim_buf_line_count(bufnr) then
      restore_origin(tabpage, origin)
      return nil, ("stale location: %s line %d no longer exists"):format(t.path, line or -1)
    end
  end

  local focused, focus_err = pcall(function()
    if vim.api.nvim_get_current_tabpage() ~= tabpage then
      vim.api.nvim_set_current_tabpage(tabpage)
    end
    vim.api.nvim_set_current_win(win)
    if vim.api.nvim_win_get_buf(win) ~= bufnr then
      if opts.require_window then
        error("target pane changed during jump")
      end
      vim.api.nvim_win_set_buf(win, bufnr)
    end
    if t.kind ~= "file" then
      local line = (t.kind == "line") and t.line or t.first
      vim.api.nvim_win_set_cursor(win, { line, 0 })
    end
  end)
  if not focused then
    restore_origin(tabpage, origin)
    return nil, tostring(focus_err)
  end

  -- Same-entry reloads do not emit FileChanged, so refresh marks explicitly.
  local att = session.get(tabpage)
  if att then
    marks.refresh(tabpage, diff.get_session(tabpage), store.for_project(att.storage_scope))
  end
  return true
end

local function target_path_matches(snapshot, t)
  if t.kind == "file" then
    return source_path(snapshot, snapshot.left_buf) == t.path
      or source_path(snapshot, snapshot.right_buf) == t.path
  end
  local bufnr = t.side == "left" and snapshot.left_buf or snapshot.right_buf
  return source_path(snapshot, bufnr) == t.path
end

--- True when the visible review already shows the note's complete target.
--- Line/range checks read the target-side window, never the browser list cursor.
function M.at_target(tabpage, note)
  local t = note and note.target
  local snapshot = t and diff.get_session(tabpage) or nil
  if not snapshot or not target_path_matches(snapshot, t) then
    return false
  end
  if t.kind == "file" then
    return true
  end
  local bufnr = t.side == "left" and snapshot.left_buf or snapshot.right_buf
  local win = win_for_buffer(tabpage, bufnr)
  if not win then
    return false
  end
  local line = t.kind == "line" and t.line or t.first
  return vim.api.nvim_win_get_cursor(win)[1] == line
end

local function restore_follow_focus(origin)
  if origin.tab and vim.api.nvim_tabpage_is_valid(origin.tab)
      and vim.api.nvim_get_current_tabpage() ~= origin.tab then
    pcall(vim.api.nvim_set_current_tabpage, origin.tab)
  end
  if origin.win and vim.api.nvim_win_is_valid(origin.win) then
    pcall(vim.api.nvim_set_current_win, origin.win)
    if origin.bufnr and vim.api.nvim_buf_is_valid(origin.bufnr)
        and vim.api.nvim_win_get_buf(origin.win) ~= origin.bufnr then
      pcall(vim.api.nvim_win_set_buf, origin.win, origin.bufnr)
    end
    if origin.cursor then
      pcall(vim.api.nvim_win_set_cursor, origin.win, origin.cursor)
    end
  end
end

--- Follow a browser selection without focusing or replacing the originating
--- list window. The early target check precedes all navigation and storage-free
--- cursor updates use the public engine snapshot and existing pane windows.
function M.follow(tabpage, note, opts)
  opts = opts or {}
  if opts.session_generation and not session.is_current(tabpage, opts.session_generation) then
    return nil, "stale review generation"
  end
  if M.at_target(tabpage, note) then
    return true
  end

  local t = note.target
  local before = diff.get_session(tabpage)
  if not before then
    return nil, "no active DiffBandit session"
  end
  local before_buf = t.side == "left" and before.left_buf or before.right_buf
  local before_path = source_path(before, before_buf)
  local origin = {
    tab = vim.api.nvim_get_current_tabpage(),
    win = opts.origin_win or vim.api.nvim_get_current_win(),
    bufnr = opts.origin_win and vim.api.nvim_win_get_buf(opts.origin_win)
      or vim.api.nvim_get_current_buf(),
    cursor = opts.origin_win and vim.api.nvim_win_get_cursor(opts.origin_win)
      or vim.api.nvim_win_get_cursor(0),
  }

  local function fail(message)
    if before_path then
      pcall(diff.jump_to_file, tabpage, before_path)
    end
    restore_follow_focus(origin)
    return nil, message
  end

  if not diff.jump_to_file(tabpage, t.path) then
    restore_follow_focus(origin)
    return nil, "file not in the review: " .. t.path
  end
  local snapshot = diff.get_session(tabpage)
  if not snapshot then
    return fail("session gone")
  end

  local bufnr
  if t.kind == "file" then
    bufnr = snapshot.right_buf or snapshot.left_buf
  else
    bufnr = t.side == "left" and snapshot.left_buf or snapshot.right_buf
  end
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return fail("pane not found for " .. tostring(t.side) .. " side")
  end
  local win = win_for_buffer(tabpage, bufnr)
  if not win then
    return fail("pane window not found in the captured review")
  end

  if t.kind ~= "file" then
    local line = t.kind == "line" and t.line or t.first
    if not line or line < 1 or line > vim.api.nvim_buf_line_count(bufnr) then
      return fail(("stale location: %s line %d no longer exists"):format(t.path, line or -1))
    end
    local moved, move_err = pcall(vim.api.nvim_win_set_cursor, win, { line, 0 })
    if not moved then
      return fail(tostring(move_err))
    end
  end

  local att = session.get(tabpage)
  if att then
    marks.refresh(tabpage, diff.get_session(tabpage), store.for_project(att.storage_scope))
  end
  restore_follow_focus(origin)
  return true
end

--- Render the current scope's notes as deterministic Markdown.
---@param tabpage number
---@return string|nil
---@return string|nil
function M.export_markdown(tabpage)
  local att = session.get(tabpage)
  if not att then
    return nil, "no hunknotes attachment"
  end
  local list = store.for_project(att.storage_scope)
  if #list == 0 then
    return nil, "no notes to export"
  end
  return export_mod.export(list)
end

return M
