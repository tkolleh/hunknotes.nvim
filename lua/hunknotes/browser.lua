--- hunknotes.browser — project-shared notes list and compose scratch buffers.
---
--- The pure transition is the browser's actual event dispatch core. Neovim
--- buffers, windows, namespaces, autocmds, and load callbacks live in a private
--- adapter; they never enter the pure state. Durable mutations run through
--- notes/store before their pure completion is published. Home/dock windows and
--- debounced follow use the same transition core as compose and manual actions.
--- One runtime per canonical project key is shared by the home window and every
--- dock/review tab of that project; review origin metadata stays on the scope
--- value for note creation only, never for visibility.

local compose = require("hunknotes.compose")
local config_mod = require("hunknotes.config")
local diff = require("hunknotes.diff")
local keyhelp = require("hunknotes.util.keyhelp")
local marks = require("hunknotes.marks")
local model = require("hunknotes.model")
local note_actions = require("hunknotes.notes")
local ordering = require("hunknotes.ordering")
local scope_mod = require("hunknotes.scope")
local session = require("hunknotes.session")
local store = require("hunknotes.store")

local M = {}

local function copy(value)
  return vim.deepcopy(value)
end

local function scope_key(scope)
  if type(scope) == "string" then
    return scope
  end
  return scope and (scope.identity or scope.key) or nil
end

--- The review origin captured for new notes from the runtime's current scope.
--- Origin fields are informational only; an absent value leaves them nil.
local function scope_origin(scope)
  return {
    branch_name = scope and scope.branch_name or nil,
    commit_oid = scope and scope.commit_oid or nil,
    commit_sha = scope and scope.commit_sha or nil,
  }
end

local function validate_scope(scope)
  if type(scope) ~= "table" or not scope_key(scope) or scope_key(scope) == "" then
    return "browser open requires a scope with a non-empty identity"
  end
  return nil
end

local function success(state, effects)
  state.is_docked = #(state.docks or {}) > 0
  return { state = state, effects = effects or {} }
end

local function failure(message)
  return nil, "hunknotes.browser: " .. message
end

local function effect(kind, state, extra)
  local value = {
    kind = kind,
    scope = scope_key(state.scope),
    generation = state.generation,
  }
  for key, item in pairs(extra or {}) do
    value[key] = item
  end
  return value
end

local function copy_state(state)
  local next_state = copy(state)
  next_state.ordered_notes = copy(next_state.ordered_notes or {})
  next_state.docks = copy(next_state.docks or {})
  next_state.is_docked = #next_state.docks > 0
  return next_state
end

local function require_open(state)
  if state.lifecycle ~= "open" then
    return "browser is closed"
  end
  return nil
end

local function check_generation(state, event)
  if event.generation ~= nil and event.generation ~= state.generation then
    return ("stale browser generation %s (current %s)"):format(
      tostring(event.generation), tostring(state.generation))
  end
  return nil
end

--- Return a recency-ordered deep value copy through the shared ordering module.
---@param notes table[]
---@return table[]
function M.order_notes(notes)
  return ordering.order_notes(copy(notes or {}))
end

local function project_notes(scope, notes)
  local key = scope_key(scope)
  local projected = {}
  for index, note in ipairs(notes or {}) do
    if type(note) ~= "table" then
      return nil, "note " .. tostring(index) .. " is not a table"
    end
    local owned = copy(note)
    if owned.scope == nil then
      owned.scope = key
    end
    if owned.scope ~= key then
      return nil, ("note %s belongs to project %s, not %s"):format(
        tostring(owned.id or index), tostring(owned.scope), tostring(key))
    end
    projected[index] = owned
  end
  return M.order_notes(projected)
end

local function one_line(text)
  local value = tostring(text or "")
  value = value:gsub("\r\n", " "):gsub("[\r\n%z]", " ")
  return value
end

local function target_label(target)
  target = target or {}
  if target.kind == "line" then
    return tostring(target.line)
  elseif target.kind == "range" then
    return tostring(target.first) .. "-" .. tostring(target.last)
  end
  return "-"
end

local function note_short_sha(note)
  if note.commit_sha ~= nil then
    return tostring(note.commit_sha)
  end
  return "?"
end

--- Display-width-aware dotted truncation of a complete row, split into the
--- surviving byte prefix and the marker suffix. Unlike the engine helper's tiny
--- width edge case, widths 1 and 2 never return an overwide "..."; the prefix
--- always ends on a whole UTF-8 character boundary.
local function dotted_prefix(text, width)
  width = math.max(0, math.floor(tonumber(width) or 0))
  if width == 0 then
    return "", ""
  end
  if vim.fn.strdisplaywidth(text) <= width then
    return text, ""
  end
  if width < 3 then
    return "", string.rep(".", width)
  end

  local marker = "..."
  local result = ""
  for index = 0, vim.fn.strchars(text) - 1 do
    local next_text = result .. vim.fn.strcharpart(text, index, 1)
    if vim.fn.strdisplaywidth(next_text .. marker) > width then
      break
    end
    result = next_text
  end
  return result, marker
end

--- The row's segments in render order, each with its own highlight group. The
--- trailing note text carries no group: it renders in the window's Normal.
local function row_segments(note)
  note = note or {}
  local target = note.target or {}
  return {
    {
      text = target_label(target),
      hl_group = (target.kind == "line" or target.kind == "range")
        and "HunkNotesBrowserTarget" or "HunkNotesBrowserMuted",
    },
    { text = " (", hl_group = "HunkNotesBrowserMuted" },
    {
      text = note_short_sha(note),
      hl_group = note.commit_sha ~= nil and "HunkNotesBrowserSha" or "HunkNotesBrowserMuted",
    },
    { text = "): ", hl_group = "HunkNotesBrowserMuted" },
    { text = one_line(note.text) },
  }
end

--- Render one file/line/range note as its exact row text plus the byte spans of
--- every highlighted segment. Span columns are 0-based bytes, end exclusive;
--- each segment's span is clipped to the surviving truncation prefix, and the
--- dotted marker gets one muted span of its own.
---@param note table
---@param width number
---@return table { text: string, spans: { col: number, end_col: number, hl_group: string }[] }
function M.build_row(note, width)
  local segments = row_segments(note)
  local parts = {}
  for _, segment in ipairs(segments) do
    parts[#parts + 1] = segment.text
  end
  local prefix, suffix = dotted_prefix(table.concat(parts), width)
  local prefix_len = #prefix

  local spans = {}
  local col = 0
  for _, segment in ipairs(segments) do
    local start_col = col
    col = col + #segment.text
    if segment.hl_group and start_col < prefix_len then
      local end_col = math.min(col, prefix_len)
      if end_col > start_col then
        spans[#spans + 1] = {
          col = start_col,
          end_col = end_col,
          hl_group = segment.hl_group,
        }
      end
    end
  end
  if suffix ~= "" then
    spans[#spans + 1] = {
      col = prefix_len,
      end_col = prefix_len + #suffix,
      hl_group = "HunkNotesBrowserMuted",
    }
  end
  return { text = prefix .. suffix, spans = spans }
end

--- Render one file/line/range note within the supplied display-cell width.
---@param note table
---@param width number
---@return string
function M.row_text(note, width)
  return M.build_row(note, width).text
end

--- True exactly for resolved notes.
---@param note table
---@return boolean
function M.row_strikethrough(note)
  return note ~= nil and note.resolved == true
end

local function dispose_state(state)
  state.lifecycle = "closed"
  state.generation = state.generation + 1
  state.home_visible = false
  state.detail_visible = false
  state.list_has_focus = false
  state.follow_suppressed = false
  state.pending_follow = nil
  state.follow_due_at = nil
  state.draft = nil
  state.docks = {}
  state.is_docked = false
  return success(state, { effect("disposed", state) })
end

local function owned_note_error(state, note)
  if type(note) ~= "table" or note.scope ~= scope_key(state.scope) then
    return "note does not belong to this browser's project"
  end
  if not model.is_note(note) then
    return "note is invalid"
  end
  return nil
end

local function note_index(state, note_id)
  for index, note in ipairs(state.ordered_notes) do
    if note.id == note_id then
      return index
    end
  end
  return nil
end

local function dock_index(state, review_tab)
  for index, dock in ipairs(state.docks or {}) do
    if dock.review_tab == review_tab then
      return index
    end
  end
  return nil
end

local function require_no_draft(state)
  if state.draft ~= nil then
    return "browser already has a compose draft"
  end
  return nil
end

local function draft_error(state, body)
  local draft = state.draft
  if not draft or draft.browser ~= scope_key(state.scope) then
    return "compose draft does not belong to this browser"
  end
  if body == nil or body == "" then
    return "empty note"
  end
  return nil
end

local function new_draft(state, anchor, body, editing_note)
  local canonical = model.normalize_target(anchor)
  if not canonical then
    return nil, "compose requires a valid target"
  end
  return {
    browser = scope_key(state.scope),
    anchor = copy(canonical),
    editing_note = editing_note and copy(editing_note) or nil,
    body = body,
  }
end

--- Pure browser transition. Inputs are never mutated and no clock,
--- storage, Neovim buffer, timer, or global runtime state is consulted.
---@param state table|nil
---@param event table
---@return table|nil result ({ state, effects })
---@return string|nil error
function M.transition(state, event)
  if type(event) ~= "table" or type(event.kind) ~= "string" then
    return failure("event requires a kind")
  end

  if state == nil then
    if event.kind ~= "open" then
      return failure("event " .. event.kind .. " requires an existing browser")
    end
    local scope_err = validate_scope(event.scope)
    if scope_err then
      return failure(scope_err)
    end
    local ordered, projection_err = project_notes(event.scope, event.notes or {})
    if not ordered then
      return failure(projection_err)
    end
    local next_state = {
      scope = copy(event.scope),
      lifecycle = "open",
      generation = 1,
      ordered_notes = ordered,
      home_visible = true,
      detail_visible = false,
      list_has_focus = true,
      follow_suppressed = false,
      pending_follow = nil,
      follow_due_at = nil,
      draft = nil,
      docks = {},
      is_docked = false,
    }
    return success(next_state, { effect("load", next_state) })
  end

  local next_state = copy_state(state)
  local generation_err = check_generation(next_state, event)
  if generation_err then
    return failure(generation_err)
  end

  if event.kind == "open" then
    local scope_err = validate_scope(event.scope)
    if scope_err then
      return failure(scope_err)
    end
    if scope_key(next_state.scope) ~= scope_key(event.scope) then
      return failure("cannot reopen a different project in the same browser")
    end
    if next_state.lifecycle == "open" then
      return success(next_state, { effect("focus", next_state) })
    end

    local ordered, projection_err = project_notes(event.scope, event.notes or {})
    if not ordered then
      return failure(projection_err)
    end
    next_state.scope = copy(event.scope)
    next_state.lifecycle = "open"
    next_state.generation = next_state.generation + 1
    next_state.ordered_notes = ordered
    next_state.home_visible = true
    next_state.detail_visible = false
    next_state.list_has_focus = true
    next_state.follow_suppressed = false
    next_state.pending_follow = nil
    next_state.follow_due_at = nil
    next_state.draft = nil
    next_state.docks = {}
    next_state.is_docked = false
    return success(next_state, { effect("load", next_state) })
  end

  -- A timer completion for an already-disposed browser is a benign stale event.
  if event.kind == "follow_due" and next_state.lifecycle ~= "open" then
    return success(next_state, {})
  end

  local open_err = require_open(next_state)
  if open_err then
    return failure(open_err)
  end

  if event.kind == "loaded" or event.kind == "notes_changed" then
    local ordered, projection_err = project_notes(next_state.scope, event.notes or {})
    if not ordered then
      return failure(projection_err)
    end
    next_state.ordered_notes = ordered
    return success(next_state, { effect("render", next_state) })
  elseif event.kind == "reload" then
    return success(next_state, { effect("load", next_state) })
  elseif event.kind == "compose_at_note" or event.kind == "edit" then
    local note_err = owned_note_error(next_state, event.note)
    if note_err then
      return failure(note_err)
    end
    local draft_err = require_no_draft(next_state)
    if draft_err then
      return failure(draft_err)
    end
    local editing = event.kind == "edit"
    local draft, anchor_err = new_draft(next_state, event.note.target,
      editing and event.note.text or "", editing and event.note or nil)
    if not draft then
      return failure(anchor_err)
    end
    next_state.draft = draft
    next_state.list_has_focus = false
    next_state.pending_follow = nil
    next_state.follow_due_at = nil
    return success(next_state, { effect("compose_focus", next_state) })
  elseif event.kind == "compose_at_cursor" then
    local draft_err = require_no_draft(next_state)
    if draft_err then
      return failure(draft_err)
    end
    local draft, anchor_err = new_draft(next_state, event.target, "", nil)
    if not draft then
      return failure(anchor_err)
    end
    next_state.draft = draft
    next_state.list_has_focus = false
    next_state.pending_follow = nil
    next_state.follow_due_at = nil
    return success(next_state, {
      effect("compose_focus", next_state, { review_tab = event.review_tab }),
    })
  elseif event.kind == "draft_changed" then
    if not next_state.draft or next_state.draft.browser ~= scope_key(next_state.scope) then
      return failure("compose draft does not belong to this browser")
    end
    next_state.draft.body = event.body or ""
    return success(next_state, {})
  elseif event.kind == "cancel" then
    if not next_state.draft or next_state.draft.browser ~= scope_key(next_state.scope) then
      return failure("compose draft does not belong to this browser")
    end
    next_state.draft = nil
    next_state.list_has_focus = true
    return success(next_state, { effect("compose_cancelled", next_state) })
  elseif event.kind == "save_new" or event.kind == "save_edit" then
    local draft = next_state.draft
    local body = event.body ~= nil and event.body or (draft and draft.body)
    local draft_err = draft_error(next_state, body)
    if draft_err then
      return failure(draft_err)
    end
    local editing = event.kind == "save_edit"
    if editing and not draft.editing_note then
      return failure("save_edit requires an edit draft")
    elseif not editing and draft.editing_note then
      return failure("save_new requires an add draft")
    end
    if type(event.now) ~= "number" then
      return failure("save requires a numeric timestamp")
    end

    local changed
    if editing then
      local source = draft.editing_note
      if not model.targets_equal(draft.anchor, source.target) then
        return failure("edit draft changed its note target")
      end
      if event.now < source.created_at then
        return failure("modified_at cannot precede created_at")
      end
      local index = note_index(next_state, source.id)
      if not index then
        return failure("edited note no longer exists: " .. tostring(source.id))
      end
      changed = copy(source)
      changed.text = body
      changed.modified_at = event.now
      next_state.ordered_notes[index] = changed
    else
      if type(event.note_id) ~= "string" or event.note_id == "" then
        return failure("save_new requires a note id")
      end
      if note_index(next_state, event.note_id) then
        return failure("note already exists: " .. event.note_id)
      end
      local note, note_err = model.note(event.note_id, event.author, body, draft.anchor)
      if not note then
        return failure(note_err)
      end
      note.scope = scope_key(next_state.scope)
      -- An explicit origin (possibly an all-nil one for an out-of-review add)
      -- wins; otherwise the runtime's scope provides the fallback origin.
      local origin = event.origin ~= nil and event.origin
        or scope_origin(next_state.scope)
      note.branch_name = origin.branch_name
      note.commit_oid = origin.commit_oid
      note.commit_sha = origin.commit_sha
      note.created_at = event.now
      note.modified_at = nil
      note.resolved = false
      changed = note
      next_state.ordered_notes[#next_state.ordered_notes + 1] = changed
    end

    local ordered, projection_err = project_notes(next_state.scope, next_state.ordered_notes)
    if not ordered then
      return failure(projection_err)
    end
    next_state.ordered_notes = ordered
    next_state.draft = nil
    next_state.list_has_focus = true
    return success(next_state, {
      effect("note_saved", next_state, { note = copy(changed) }),
      effect("notes_changed", next_state, { notes = copy(ordered) }),
    })
  elseif event.kind == "request_delete" then
    local note_err = owned_note_error(next_state, event.note)
    if note_err then
      return failure(note_err)
    end
    return success(next_state, {
      effect("confirm_delete", next_state, { note = copy(event.note) }),
    })
  elseif event.kind == "delete" then
    local note_err = owned_note_error(next_state, event.note)
    if note_err then
      return failure(note_err)
    end
    local index = note_index(next_state, event.note.id)
    if not index then
      return failure("note not found: " .. tostring(event.note.id))
    end
    table.remove(next_state.ordered_notes, index)
    return success(next_state, {
      effect("notes_changed", next_state, { notes = copy(next_state.ordered_notes) }),
    })
  elseif event.kind == "resolve" then
    local note_err = owned_note_error(next_state, event.note)
    if note_err then
      return failure(note_err)
    end
    if type(event.now) ~= "number" then
      return failure("resolve requires a numeric timestamp")
    end
    local index = note_index(next_state, event.note.id)
    if not index then
      return failure("note not found: " .. tostring(event.note.id))
    end
    local changed = copy(next_state.ordered_notes[index])
    if event.now < changed.created_at then
      return failure("modified_at cannot precede created_at")
    end
    changed.resolved = not changed.resolved
    changed.modified_at = event.now
    next_state.ordered_notes[index] = changed
    local ordered, projection_err = project_notes(next_state.scope, next_state.ordered_notes)
    if not ordered then
      return failure(projection_err)
    end
    next_state.ordered_notes = ordered
    return success(next_state, {
      effect("notes_changed", next_state, { notes = copy(ordered) }),
    })
  elseif event.kind == "review_opened" or event.kind == "dock" then
    local browser_config = event.config or {}
    if browser_config.dock == false then
      return failure("browser docking is disabled")
    end
    if event.review_tab == nil then
      return failure("dock requires a review tab")
    end
    if dock_index(next_state, event.review_tab) then
      return failure("review tab already has a dock: " .. tostring(event.review_tab))
    end
    next_state.docks[#next_state.docks + 1] = {
      browser = scope_key(next_state.scope),
      review_tab = event.review_tab,
    }
    if event.kind == "review_opened" then
      next_state.home_visible = false
      next_state.list_has_focus = true
    end
    next_state.pending_follow = nil
    next_state.follow_due_at = nil
    return success(next_state, {
      effect("dock", next_state, {
        review_tab = event.review_tab,
        handoff = event.kind == "review_opened",
        context = copy(event.context),
        session_generation = event.session_generation,
      }),
    })
  elseif event.kind == "review_window_changed" then
    if not dock_index(next_state, event.review_tab) then
      return failure("no dock for review tab: " .. tostring(event.review_tab))
    end
    return success(next_state, {
      effect("revalidate_dock", next_state, {
        review_tab = event.review_tab,
        context = copy(event.context),
        session_generation = event.session_generation,
      }),
    })
  elseif event.kind == "review_closed" then
    local index = dock_index(next_state, event.review_tab)
    if not index then
      return failure("no dock for review tab: " .. tostring(event.review_tab))
    end
    table.remove(next_state.docks, index)
    next_state.pending_follow = nil
    next_state.follow_due_at = nil
    if not next_state.home_visible and #next_state.docks == 0 then
      next_state.list_has_focus = false
    end
    return success(next_state, {
      effect("review_closed", next_state, { review_tab = event.review_tab }),
    })
  elseif event.kind == "follow_cancelled" then
    next_state.pending_follow = nil
    next_state.follow_due_at = nil
    return success(next_state, {})
  elseif event.kind == "cursor_moved" then
    local browser_config = event.config or {}
    if event.list_has_focus ~= nil then
      next_state.list_has_focus = event.list_has_focus
    end
    if not browser_config.follow then
      return failure("browser follow is disabled")
    end
    if #next_state.docks == 0 then
      return failure("browser follow requires a dock")
    end
    if not next_state.list_has_focus then
      return failure("browser follow requires the focused list")
    end
    if next_state.follow_suppressed then
      return failure("browser follow is suppressed")
    end
    local note_err = owned_note_error(next_state, event.note)
    if note_err or not note_index(next_state, event.note and event.note.id) then
      return failure(note_err or "cursor row is not in the ordered notes projection")
    end
    if type(event.now) ~= "number" then
      return failure("follow scheduling requires a numeric clock")
    end
    local delay = math.max(0, tonumber(browser_config.follow_debounce_ms) or 150)
    next_state.pending_follow = copy(event.note)
    next_state.follow_due_at = event.now + delay
    return success(next_state, {})
  elseif event.kind == "follow_due" then
    if event.list_has_focus ~= nil then
      next_state.list_has_focus = event.list_has_focus
    end
    if not next_state.pending_follow or not next_state.follow_due_at
        or type(event.now) ~= "number" or event.now < next_state.follow_due_at then
      return success(next_state, {})
    end
    local browser_config = event.config or {}
    if not browser_config.follow or #next_state.docks == 0
        or not next_state.list_has_focus or next_state.follow_suppressed then
      return success(next_state, {})
    end
    local note = copy(next_state.pending_follow)
    if not note_index(next_state, note.id) then
      next_state.pending_follow = nil
      next_state.follow_due_at = nil
      return success(next_state, {})
    end
    next_state.pending_follow = nil
    next_state.follow_due_at = nil
    next_state.follow_suppressed = true
    return success(next_state, {
      effect("jump", next_state, {
        anchor = copy(note.target),
        note = note,
        follow = true,
        review_tab = event.review_tab,
        dock_window = event.dock_window,
        session_generation = event.session_generation,
        follow_sequence = event.follow_sequence,
      }),
    })
  elseif event.kind == "jump" then
    local note_err = owned_note_error(next_state, event.note)
    if note_err then
      return failure(note_err)
    end
    next_state.follow_suppressed = true
    return success(next_state, {
      effect("jump", next_state, { anchor = copy(event.note.target), note = copy(event.note) }),
    })
  elseif event.kind == "jump_completed" then
    next_state.follow_suppressed = false
    return success(next_state, {})
  elseif event.kind == "toggle_detail" then
    next_state.detail_visible = not next_state.detail_visible
    return success(next_state, { effect("detail", next_state) })
  elseif event.kind == "help" then
    return success(next_state, { effect("help", next_state, { buffer = event.buffer }) })
  elseif event.kind == "close" or event.kind == "dispose" or event.kind == "wipeout" then
    return dispose_state(next_state)
  elseif event.kind == "clear_confirmed" then
    next_state.ordered_notes = {}
    next_state.pending_follow = nil
    next_state.follow_due_at = nil
    return success(next_state, {
      effect("scope_reset", next_state),
      effect("notes_changed", next_state, { notes = {} }),
    })
  end

  return failure("unsupported browser event: " .. event.kind)
end

-- Neovim runtime -------------------------------------------------------------

local runtimes = {} -- canonical project key -> runtime UI adapter

local function default_load(key, callback)
  local notes, err = store.load(key)
  callback(notes, err)
end

local function default_notify(message, level)
  vim.notify("hunknotes: " .. tostring(message), level or vim.log.levels.ERROR)
end

local function default_refresh_marks(key)
  for _, tabpage in ipairs(session.attached_tabs()) do
    local attachment = session.get(tabpage)
    if attachment and attachment.storage_scope == key then
      marks.refresh(tabpage, diff.get_session(tabpage), store.for_project(key))
    end
  end
end

local function default_confirm(note)
  return vim.fn.confirm("Delete diffnote " .. tostring(note.id) .. "?", "&No\n&Yes", 1)
end

local function make_deps(opts, previous)
  previous = previous or {}
  return {
    load = opts.load or previous.load or default_load,
    clear_project = opts.clear_project or previous.clear_project or store.clear_project,
    notify = opts.notify or previous.notify or default_notify,
    build_target = opts.build_target or previous.build_target or note_actions.build_target,
    add_target = opts.add_target or previous.add_target or note_actions.add_target,
    update = opts.update or previous.update or note_actions.update,
    delete = opts.delete or previous.delete or note_actions.delete,
    resolve_note = opts.resolve_note or previous.resolve_note or note_actions.resolve_note,
    resolve_target = opts.resolve_target or previous.resolve_target or note_actions.resolve_context,
    jump = opts.jump or previous.jump or note_actions.jump,
    follow = opts.follow or previous.follow or note_actions.follow,
    now = opts.now or previous.now or function()
      return vim.uv.hrtime() / 1e6
    end,
    defer = opts.defer or previous.defer or vim.defer_fn,
    confirm = opts.confirm or previous.confirm or default_confirm,
    for_project = opts.for_project or previous.for_project or store.for_project,
    refresh_marks = opts.refresh_marks or previous.refresh_marks or default_refresh_marks,
  }
end

local function make_config(opts)
  local configured = config_mod.get().browser or {}
  local override = opts.config or {}
  if override.browser then
    override = override.browser
  end
  return vim.tbl_deep_extend("force",
    vim.deepcopy(config_mod.defaults.browser or {}), configured, override)
end

local function report(runtime, err)
  if err then
    runtime.deps.notify(tostring(err), vim.log.levels.ERROR)
  end
end

local function sorted_dock_tabs(runtime)
  local tabs = {}
  for tab in pairs(runtime.docks or {}) do
    tabs[#tabs + 1] = tab
  end
  table.sort(tabs, function(a, b)
    return tostring(a) < tostring(b)
  end)
  return tabs
end

local function snapshot(runtime)
  if not runtime then
    return nil
  end
  local docks = {}
  for _, tab in ipairs(sorted_dock_tabs(runtime)) do
    local dock = runtime.docks[tab]
    docks[#docks + 1] = {
      review_tab = tab,
      list_win = dock.list_win,
      compose_win = dock.compose_win,
      detail_win = dock.detail_win,
      context = copy(dock.context),
      session_generation = dock.session_generation,
    }
  end
  return {
    scope = copy(runtime.state.scope),
    state = copy(runtime.state),
    context = copy(runtime.context),
    docks = docks,
    list_buf = runtime.list_buf,
    compose_buf = runtime.compose_buf,
    preview_buf = runtime.preview_buf,
    detail_buf = runtime.detail_buf,
    list_win = runtime.list_win,
    compose_win = runtime.compose_win,
    detail_win = runtime.detail_win,
    ns = runtime.ns,
    load_seq = runtime.load_seq,
    follow_seq = runtime.follow_seq or 0,
    disposed = runtime.disposed == true,
  }
end

--- Return a value snapshot of a project's runtime, without dependencies or live
--- mutable note/state tables. Buffer and window handles are scalar identities.
---@param scope table|string
---@return table|nil
function M.snapshot(scope)
  return snapshot(runtimes[scope_key(scope)])
end

local function valid_buf(buf)
  return buf ~= nil and vim.api.nvim_buf_is_valid(buf)
end

local function valid_win(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function close_window(win)
  if not valid_win(win) then
    return
  end
  local ok = pcall(vim.api.nvim_win_close, win, true)
  if not ok then
    -- Neovim cannot close the last window. Displace the browser buffer instead.
    local scratch = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_win_set_buf, win, scratch)
  end
end

local function shows(win, buf)
  return valid_win(win) and valid_buf(buf) and vim.api.nvim_win_get_buf(win) == buf
end

local function home_pane(runtime)
  return {
    home = true,
    list_win = runtime.list_win,
    compose_win = runtime.compose_win,
    detail_win = runtime.detail_win,
    context = runtime.context,
  }
end

local function all_panes(runtime)
  local panes = {}
  if runtime.state.home_visible or runtime.list_win or runtime.compose_win or runtime.detail_win then
    panes[#panes + 1] = home_pane(runtime)
  end
  for _, tab in ipairs(sorted_dock_tabs(runtime)) do
    local dock = runtime.docks[tab]
    dock.review_tab = tab
    dock.home = false
    panes[#panes + 1] = dock
  end
  return panes
end

--- The buffer every idle compose window shows. A stale/invalid draft handle is
--- never passed to nvim_open_win; the draft body remains in pure state for a
--- later recovery path.
local function display_buf(runtime)
  if valid_buf(runtime.compose_buf) then
    return runtime.compose_buf
  end
  return runtime.preview_buf
end

--- True when pure state still holds a live draft but no window displays its
--- buffer. A non-current window close skips BufLeave, so pane creation must not
--- treat the preview as the finished display in that case.
local function draft_not_displayed(runtime)
  if runtime.state == nil or runtime.state.draft == nil then
    return false
  end
  if not valid_buf(runtime.compose_buf) then
    return true
  end
  return #vim.fn.win_findbuf(runtime.compose_buf) == 0
end

--- Swap a window's buffer without firing BufEnter/BufLeave for third parties.
--- Only buffer-local callbacks of the buffers themselves can react.
local function swap_window(win, buf)
  if not valid_win(win) or not valid_buf(buf) then
    return false
  end
  if vim.api.nvim_win_get_buf(win) == buf then
    return true
  end
  return pcall(vim.cmd, ("noautocmd call nvim_win_set_buf(%d, %d)"):format(win, buf))
end

local function compose_windows(runtime)
  local windows = {}
  for _, pane in ipairs(all_panes(runtime)) do
    if valid_win(pane.compose_win) then
      windows[#windows + 1] = pane.compose_win
    end
  end
  return windows
end

--- True when win displays either idle preview content or the live draft.
local function window_shows_compose(runtime, win)
  if not valid_win(win) then
    return false
  end
  local shown = vim.api.nvim_win_get_buf(win)
  return shown == runtime.preview_buf
    or (runtime.compose_buf ~= nil and shown == runtime.compose_buf)
end

--- Keep a live draft alive while its last window closes (review close). The
--- draft's normal bufhidden=wipe is the leak net; a deliberate close hides it
--- instead so a re-dock can show the same buffer again. Only windows that are
--- actually being closed and are the last display of the draft need this.
local function preserve_draft_for_windows(runtime, windows)
  if not runtime.state or not runtime.state.draft then
    return
  end
  local buf = runtime.compose_buf
  if not valid_buf(buf) then
    return
  end
  local closing_display = false
  for _, win in ipairs(windows or {}) do
    if valid_win(win) and vim.api.nvim_win_get_buf(win) == buf then
      closing_display = true
      break
    end
  end
  if not closing_display then
    return
  end
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if not vim.tbl_contains(windows, win) then
      return
    end
  end
  pcall(vim.api.nvim_set_option_value, "bufhidden", "hide", { buf = buf })
end

--- Restore the leak net once a preserved draft is displayed again.
local function mark_draft_visible(runtime)
  if valid_buf(runtime.compose_buf) and runtime.state and runtime.state.draft then
    pcall(vim.api.nvim_set_option_value, "bufhidden", "wipe", { buf = runtime.compose_buf })
  end
end

--- Run fn with the leave-save handler suppressed. Explicit close paths use
--- this so teardown never saves a draft.
local function without_leave_save(runtime, fn)
  local previous = runtime.suppress_leave_save
  runtime.suppress_leave_save = true
  local ok, result, err = pcall(fn)
  runtime.suppress_leave_save = previous
  if not ok then
    return nil, tostring(result)
  end
  return result, err
end

-- The current window always wins. Falling back to the current tab's dock keeps
-- compose and manual jump on the captured review even after focus enters a diff.
local function active_pane(runtime)
  local current = vim.api.nvim_get_current_win()
  local panes = all_panes(runtime)
  for _, pane in ipairs(panes) do
    if current == pane.list_win or current == pane.compose_win or current == pane.detail_win then
      return pane
    end
  end
  local current_tab = vim.api.nvim_get_current_tabpage()
  if runtime.docks and runtime.docks[current_tab] then
    return runtime.docks[current_tab]
  end
  for _, pane in ipairs(panes) do
    if shows(pane.list_win, runtime.list_buf) then
      return pane
    end
  end
  return home_pane(runtime)
end

local function list_windows(runtime)
  local windows = {}
  for _, pane in ipairs(all_panes(runtime)) do
    if shows(pane.list_win, runtime.list_buf) then
      windows[#windows + 1] = pane.list_win
    end
  end
  return windows
end

--- The idle preview's highlighted note, or nil when no note is highlighted or
--- a draft is live. Cache-only: reads the active pane's cursor projection.
local function shown_preview_note(runtime)
  if not runtime or not runtime.state or runtime.state.draft ~= nil then
    return nil
  end
  local pane = active_pane(runtime)
  if not shows(pane.list_win, runtime.list_buf) then
    return nil
  end
  local note = M.selected_note(runtime.key, pane.list_win)
  return note
end

local cancel_follow
local open_home

--- Re-open the home compose pane when a live draft has no display left and the
--- home browser is still visible. `open_home` reuses a valid draft buffer or
--- `ensure_buffers` rebuilds one from the pure draft body.
---@param runtime table
local function recover_home_draft(runtime)
  if not runtime or runtimes[runtime.key] ~= runtime or runtime.disposed
      or not runtime.state or runtime.state.lifecycle ~= "open"
      or not runtime.state.home_visible or not runtime.state.draft
      or not shows(runtime.list_win, runtime.list_buf) then
    return
  end
  if valid_buf(runtime.compose_buf) and #vim.fn.win_findbuf(runtime.compose_buf) > 0 then
    return
  end
  if valid_win(runtime.compose_win) and valid_buf(runtime.compose_buf)
      and vim.api.nvim_win_get_buf(runtime.compose_win) == runtime.compose_buf then
    return
  end

  local list_win = runtime.list_win
  local home_tab = vim.api.nvim_win_get_tabpage(list_win)
  local function open()
    return open_home(runtime, false)
  end
  local called, ok, err
  if vim.api.nvim_get_current_tabpage() == home_tab then
    called, ok, err = pcall(open)
  else
    -- The review tab is still current during review close; open the home pane
    -- in its own tab without switching focus.
    called, ok, err = pcall(vim.api.nvim_win_call, list_win, open)
  end
  if not called then
    report(runtime, tostring(ok))
  elseif not ok then
    report(runtime, tostring(err))
  end
end

local function close_home(runtime)
  without_leave_save(runtime, function()
    preserve_draft_for_windows(runtime, { runtime.compose_win })
    close_window(runtime.detail_win)
    close_window(runtime.compose_win)
    close_window(runtime.list_win)
  end)
  runtime.detail_win = nil
  runtime.compose_win = nil
  runtime.list_win = nil
  if runtime.state then
    runtime.state.home_visible = false
  end
end

local function close_dock(runtime, review_tab)
  local dock = runtime.docks and runtime.docks[review_tab]
  if not dock then
    return
  end
  runtime.docks[review_tab] = nil
  if cancel_follow then
    cancel_follow(runtime)
  end
  without_leave_save(runtime, function()
    preserve_draft_for_windows(runtime, { dock.compose_win })
    close_window(dock.detail_win)
    close_window(dock.compose_win)
    close_window(dock.list_win)
  end)
  -- If that was the draft's last display and home is still visible, a later
  -- recovery must not leave a valid draft with no window to show it.
  vim.schedule(function()
    recover_home_draft(runtime)
  end)
end

local function cleanup_runtime(runtime)
  if runtime.disposed then
    return
  end
  runtime.disposed = true
  runtime.suppress_leave_save = true
  runtime.load_seq = runtime.load_seq + 1
  if cancel_follow then
    cancel_follow(runtime)
  end
  keyhelp.close_for(runtime.list_buf)
  keyhelp.close_for(runtime.compose_buf)
  keyhelp.close_for(runtime.preview_buf)
  keyhelp.close_for(runtime.detail_buf)

  if runtime.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, runtime.augroup)
    runtime.augroup = nil
  end
  for _, tab in ipairs(sorted_dock_tabs(runtime)) do
    close_dock(runtime, tab)
  end
  close_home(runtime)
  if valid_buf(runtime.detail_buf) then
    pcall(vim.api.nvim_buf_delete, runtime.detail_buf, { force = true })
  end
  -- A live draft is abandoned on disposal, never saved. Window closure may
  -- already have wiped it through bufhidden=wipe; the guarded delete covers a
  -- draft preserved hidden across a review close.
  if valid_buf(runtime.compose_buf) then
    pcall(vim.api.nvim_buf_delete, runtime.compose_buf, { force = true })
  end
  if valid_buf(runtime.preview_buf) then
    pcall(vim.api.nvim_buf_delete, runtime.preview_buf, { force = true })
  end
  if valid_buf(runtime.list_buf) and not runtime.wiping_list then
    pcall(vim.api.nvim_buf_delete, runtime.list_buf, { force = true })
  end
  runtime.list_buf = nil
  runtime.compose_buf = nil
  runtime.preview_buf = nil
  runtime.detail_buf = nil
  runtime.preview_note_key = nil
  runtime.preview_body = nil
  runtime.leave_close = false
  runtime.draft_leaving = false
  runtime.docks = {}
  runtime.suppress_leave_save = false
end

local function list_width(runtime)
  local pane = active_pane(runtime)
  if shows(pane.list_win, runtime.list_buf) then
    return math.max(0, vim.api.nvim_win_get_width(pane.list_win))
  end
  return runtime.rendered_width or 80
end

local function build_list(state, width)
  local lines = { "HunkNotes (" .. #state.ordered_notes .. ")" }
  local marks = {
    {
      row = 0,
      col = 0,
      end_col = #lines[1],
      hl_group = "HunkNotesBrowserHeader",
      priority = 100,
    },
  }
  for index, note in ipairs(state.ordered_notes) do
    local row = M.build_row(note, width)
    lines[#lines + 1] = row.text
    for _, span in ipairs(row.spans) do
      marks[#marks + 1] = {
        row = index,
        col = span.col,
        end_col = span.end_col,
        hl_group = span.hl_group,
        priority = 100,
      }
    end
    if M.row_strikethrough(note) then
      marks[#marks + 1] = {
        row = index,
        col = 0,
        end_col = #row.text,
        hl_group = "HunkNotesResolved",
        priority = 200,
      }
    end
  end
  if #state.ordered_notes == 0 then
    lines[#lines + 1] = "No notes"
    marks[#marks + 1] = {
      row = 1,
      col = 0,
      end_col = #lines[2],
      hl_group = "HunkNotesBrowserEmpty",
    }
  end
  return lines, marks
end

local function set_list_content(runtime, state, width)
  local buf = runtime.list_buf
  if not valid_buf(buf) then
    return nil, "browser list buffer is invalid"
  end
  local lines, marks = build_list(state, width)
  local was_modifiable = vim.api.nvim_get_option_value("modifiable", { buf = buf })
  local ok, err = pcall(function()
    vim.api.nvim_set_option_value("modifiable", true, { buf = buf })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(buf, runtime.ns, 0, -1)
    for _, mark in ipairs(marks) do
      vim.api.nvim_buf_set_extmark(buf, runtime.ns, mark.row, mark.col, {
        end_col = mark.end_col,
        hl_group = mark.hl_group,
        priority = mark.priority,
      })
    end
    keyhelp.place_hint(buf, runtime.ns, 0,
      keyhelp.hint(runtime.config.keys and runtime.config.keys.help), "HunkNotesBrowserHint")
  end)
  local restored, restore_err = pcall(vim.api.nvim_set_option_value,
    "modifiable", was_modifiable, { buf = buf })
  if not ok then
    return nil, tostring(err)
  end
  if not restored then
    return nil, tostring(restore_err)
  end
  return true
end

local sync_detail
local sync_preview
local sync_compose_winbar
local map_buffer
local create_draft_buffer
local open_draft
local close_draft
local create_dock
local revalidate_dock
local rollback_compose_draft
local schedule_follow
local execute_follow

local function render_list(runtime, state)
  local selections = {}
  for _, win in ipairs(list_windows(runtime)) do
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local selected = runtime.state and runtime.state.ordered_notes[row - 1] or nil
    selections[win] = { row = row, note_id = selected and selected.id or nil }
  end

  local width = list_width(runtime)
  local ok, err = set_list_content(runtime, state, width)
  if not ok then
    return nil, err
  end
  runtime.rendered_width = width

  for win, selection in pairs(selections) do
    if valid_win(win) then
      local next_row
      if selection.note_id then
        for index, note in ipairs(state.ordered_notes) do
          if note.id == selection.note_id then
            next_row = index + 1
            break
          end
        end
      end
      next_row = next_row or math.min(selection.row, #state.ordered_notes + 1)
      next_row = math.max(1, next_row)
      pcall(vim.api.nvim_win_set_cursor, win, { next_row, 0 })
    end
  end
  return true
end

local function focus_runtime(runtime)
  local pane = active_pane(runtime)
  if shows(pane.list_win, runtime.list_buf) then
    return pcall(vim.api.nvim_set_current_win, pane.list_win)
  end
  local wins = list_windows(runtime)
  if #wins > 0 then
    return pcall(vim.api.nvim_set_current_win, wins[1])
  end
  if open_home then
    local ok, err = open_home(runtime, true)
    if not ok then
      return nil, err
    end
    runtime.state.home_visible = true
    runtime.state.list_has_focus = true
    return true
  end
  return nil, "browser list window is not open"
end

local dispatch_runtime

local function execute_load(runtime)
  runtime.load_seq = runtime.load_seq + 1
  local seq = runtime.load_seq
  local generation = runtime.state.generation

  local ok, err = pcall(runtime.deps.load, runtime.key, function(notes, load_err)
    if runtimes[runtime.key] ~= runtime
        or runtime.state.lifecycle ~= "open"
        or runtime.state.generation ~= generation
        or runtime.load_seq ~= seq then
      return
    end
    if not notes then
      report(runtime, load_err or "failed to load notes")
      return
    end
    local _, dispatch_err = dispatch_runtime(runtime, {
      kind = "loaded",
      notes = notes,
      generation = generation,
    })
    report(runtime, dispatch_err)
  end)
  if not ok then
    report(runtime, err)
  end
  return true
end

local function has_effect(result, kind)
  for _, value in ipairs(result.effects) do
    if value.kind == kind then
      return true
    end
  end
  return false
end

--- Auto-follow is best-effort: project-wide notes routinely point at files,
--- panes, and lines that are absent from the current review. Those expected
--- misses stay silent; an explicit <CR> jump still reports them.
---@param err string|nil
---@return boolean
local function follow_error_is_expected(err)
  err = tostring(err or "")
  return err == "no active DiffBandit session"
    or err == "session gone"
    or err == "stale review generation"
    or err == "pane window not found in the captured review"
    or err:find("^file not in the review: ") ~= nil
    or err:find("^pane not found for ") ~= nil
    or err:find("^stale location: ") ~= nil
    or err:find("^Invalid window id: ") ~= nil
end

local function apply_result(runtime, result)
  if has_effect(result, "disposed") then
    runtime.state = result.state
    cleanup_runtime(runtime)
    return snapshot(runtime)
  end

  -- Dock side effects precede publication. In particular, a failed handoff
  -- leaves both the old pure state and the independently visible home intact.
  for _, value in ipairs(result.effects) do
    if value.kind == "dock" then
      cancel_follow(runtime)
      local docked, dock_err = create_dock(runtime, value)
      if not docked then
        return nil, dock_err
      end
      if value.handoff then
        -- Focus the new dock before closing home. Closing the current home
        -- window hands focus to whichever review window is adjacent; in a real
        -- DiffBandit layout that is often a gutter/header helper whose
        -- WinEnter handler defers focus back to a source pane. That deferred
        -- move would land after the compose focus below, fire the draft's
        -- BufLeave, and save or cancel the draft the author just opened.
        -- The handoff is an intentional move, so a live home draft must not be
        -- treated as the author leaving it: suppress its leave-save seam.
        local focused, focus_err = without_leave_save(runtime, function()
          local ok, err = pcall(vim.api.nvim_set_current_win, docked.list_win)
          if not ok then
            return nil, tostring(err)
          end
          close_home(runtime)
          return true
        end)
        if not focused then
          return nil, focus_err
        end
      end
    elseif value.kind == "revalidate_dock" then
      local revalidated, revalidate_err = revalidate_dock(runtime, value)
      if not revalidated then
        return nil, revalidate_err
      end
    elseif value.kind == "review_closed" then
      close_dock(runtime, value.review_tab)
    end
  end

  local needs_render = has_effect(result, "render") or has_effect(result, "notes_changed")
  if needs_render then
    cancel_follow(runtime)
    local previous = runtime.state
    local ok, render_err = render_list(runtime, result.state)
    if not ok then
      -- Best-effort rollback keeps displayed rows aligned with ordered_notes.
      pcall(render_list, runtime, previous)
      return nil, render_err
    end
  end
  runtime.state = result.state

  if runtime.state.detail_visible or runtime.detail_buf then
    local ok, detail_err = sync_detail(runtime)
    if not ok then
      return nil, detail_err
    end
  end
  if runtime.state.draft == nil then
    -- A notes change re-renders positionally even when the cached selection
    -- key (id + timestamp) is unchanged; the text comparison still skips the
    -- set_lines write when the rendered body is identical.
    local _, preview_err = sync_preview(runtime, needs_render)
    if preview_err then
      return nil, preview_err
    end
  end

  for _, value in ipairs(result.effects) do
    if value.kind == "load" then
      execute_load(runtime)
    elseif value.kind == "focus" then
      local ok, focus_err = focus_runtime(runtime)
      if not ok then
        return nil, tostring(focus_err)
      end
    elseif value.kind == "help" then
      local buf, title
      if value.buffer == "compose" then
        buf = runtime.compose_buf or runtime.preview_buf
        title = runtime.compose_buf and "Notes compose" or "Notes preview"
      elseif value.buffer == "detail" then
        buf, title = runtime.detail_buf, "Notes detail"
      else
        buf, title = runtime.list_buf, "Notes browser"
      end
      local _, help_err = without_leave_save(runtime, function()
        return keyhelp.open(buf, {
          title = title,
          help_key = runtime.config.keys and runtime.config.keys.help,
        })
      end)
      if help_err then
        return nil, tostring(help_err)
      end
    elseif value.kind == "compose_focus" then
      local pane = active_pane(runtime)
      local dock = value.review_tab and runtime.docks and runtime.docks[value.review_tab]
      if dock and valid_win(dock.compose_win) then
        pane = dock
      end
      local previous_compose_buf = runtime.compose_buf
      local called, opened, open_err = pcall(open_draft, runtime, pane)
      if not called then
        open_err = tostring(opened)
        opened = nil
      end
      if not opened then
        local _, rollback_err = rollback_compose_draft(runtime, previous_compose_buf)
        if rollback_err then
          report(runtime, rollback_err)
        end
        return nil, open_err
      end
    elseif value.kind == "compose_cancelled" or value.kind == "note_saved" then
      -- note_saved is a durable fact, not a request for another write.
      -- A save triggered by leaving the draft keeps the author's destination.
      close_draft(runtime, runtime.leave_close and "keep" or "list")
    elseif value.kind == "confirm_delete" then
      if runtime.deps.confirm(copy(value.note)) == 2 then
        local deleted, delete_err = dispatch_runtime(runtime, {
          kind = "delete",
          note = copy(value.note),
          generation = value.generation,
        })
        if not deleted then
          return nil, delete_err
        end
      end
    elseif value.kind == "jump" then
      local pane = active_pane(runtime)
      local context = pane.context or {}
      local called, ok, jump_err
      if value.follow then
        local dock = runtime.docks[value.review_tab]
        context = dock and dock.context or context
        called, ok, jump_err = pcall(execute_follow, runtime, value, context)
      else
        called, ok, jump_err = pcall(runtime.deps.jump, context.tabpage,
          { target = copy(value.anchor) }, { require_window = true })
      end
      if not called then
        ok, jump_err = nil, tostring(ok)
      end
      local completed, completion_err = dispatch_runtime(runtime, {
        kind = "jump_completed",
        generation = value.generation,
      })
      if value.follow then
        local dock = runtime.docks[value.review_tab]
        if dock and shows(dock.list_win, runtime.list_buf) then
          pcall(vim.api.nvim_set_current_win, dock.list_win)
        end
      end
      if not completed then
        return nil, completion_err or jump_err
      end
      if not ok and not (value.follow and follow_error_is_expected(jump_err)) then
        return nil, tostring(jump_err or "jump failed")
      end
    elseif value.kind == "scope_reset" or value.kind == "detail" then
      -- Durable reset is already complete; detail was synchronized above.
    elseif value.kind ~= "render" and value.kind ~= "notes_changed"
        and value.kind ~= "dock" and value.kind ~= "revalidate_dock"
        and value.kind ~= "review_closed" then
      return nil, "unknown browser effect: " .. tostring(value.kind)
    end
  end
  return snapshot(runtime)
end

local mutation_events = {
  save_new = true,
  save_edit = true,
  delete = true,
  resolve = true,
}

--- The review origin stamped on a saved add is the dock's current review
--- origin, or absent when the compose happens outside a review (home browser).
--- The runtime's stored scope is only the project identity plus the origin of
--- whichever review last opened or reopened the runtime; a second review of the
--- same project docks into the same runtime without replacing that value, so
--- borrowing it would stamp the wrong branch on cross-review compose adds.
--- The origin for a home-browser compose: the project's CURRENT worktree
--- origin, re-resolved at save time so a branch switch or new commit since the
--- browser opened cannot stamp stale metadata. An unresolvable project root
--- leaves the origin absent (all-nil) rather than borrowing the runtime scope.
local function home_origin(runtime)
  local project_root = runtime.state.scope and runtime.state.scope.project_root or nil
  if not project_root or project_root == "" then
    return scope_origin(nil)
  end
  local called, scope = pcall(scope_mod.resolve, project_root)
  if not called or not scope then
    return scope_origin(nil)
  end
  return scope_origin(scope)
end

local function compose_origin(runtime)
  local pane = active_pane(runtime)
  if pane and not pane.home and pane.review_tab ~= nil then
    local attachment = session.get(pane.review_tab)
    return scope_origin(attachment and attachment.scope or nil)
  end
  return home_origin(runtime)
end

local function prepare_mutation(runtime, event)
  local prepared = copy(event)
  if (event.kind == "save_edit" or event.kind == "resolve") and prepared.now == nil then
    prepared.now = os.time()
  end
  if event.kind ~= "save_new" or not runtime.state.draft or runtime.state.draft.editing_note then
    return prepared
  end

  local draft = runtime.state.draft
  local body = event.body ~= nil and event.body or draft.body
  prepared.origin = compose_origin(runtime)
  local candidate, err = runtime.deps.build_target(runtime.key, body, draft.anchor, {
    id = event.note_id,
    author = event.author,
    now = event.now,
    origin = prepared.origin,
  })
  if not candidate then
    return nil, err
  end
  prepared.note_id = candidate.id
  prepared.author = candidate.author
  prepared.now = candidate.created_at
  return prepared
end

local function dispatch_mutation(runtime, event)
  local prepared, prepare_err = prepare_mutation(runtime, event)
  if not prepared then
    return nil, prepare_err
  end

  -- Pure validation and value construction happen before any durable write.
  local result, err = M.transition(runtime.state, prepared)
  if not result then
    return nil, err
  end
  local generation = runtime.state.generation
  local captured_draft = copy(runtime.state.draft)
  local body = prepared.body ~= nil and prepared.body
    or (captured_draft and captured_draft.body)

  local called, stored, mutation_err
  if event.kind == "save_new" then
    called, stored, mutation_err = pcall(runtime.deps.add_target, runtime.key, body,
      copy(captured_draft.anchor), {
        id = prepared.note_id,
        author = prepared.author,
        now = prepared.now,
        origin = prepared.origin,
      })
  elseif event.kind == "save_edit" then
    called, stored, mutation_err = pcall(runtime.deps.update, runtime.key,
      captured_draft.editing_note.id, body, prepared.now)
  elseif event.kind == "delete" then
    called, stored, mutation_err = pcall(runtime.deps.delete, runtime.key, event.note.id)
  else
    local index = note_index(runtime.state, event.note.id)
    local resolved = index and not runtime.state.ordered_notes[index].resolved or false
    called, stored, mutation_err = pcall(runtime.deps.resolve_note, runtime.key,
      event.note.id, resolved, prepared.now)
  end
  if not called then
    return nil, tostring(stored)
  end
  if stored == nil or stored == false then
    return nil, tostring(mutation_err or "note mutation failed")
  end

  -- A synchronous store cannot interleave today; these guards are the seam for
  -- deferred adapters and prevent stale completion from becoming visible.
  if runtimes[runtime.key] ~= runtime or runtime.state.lifecycle ~= "open"
      or runtime.state.generation ~= generation then
    return nil, "stale browser mutation completion"
  end
  if (event.kind == "save_new" or event.kind == "save_edit")
      and not vim.deep_equal(runtime.state.draft, captured_draft) then
    return nil, "compose draft changed before mutation completed"
  end

  local applied, apply_err = apply_result(runtime, result)
  if not applied then
    return nil, apply_err
  end
  local changed, change_err = dispatch_runtime(runtime, {
    kind = "notes_changed",
    notes = runtime.deps.for_project(runtime.key),
    generation = generation,
  })
  if not changed then
    return nil, change_err
  end
  local refreshed, refresh_err = pcall(runtime.deps.refresh_marks, runtime.key)
  if not refreshed then
    report(runtime, refresh_err)
  end
  return snapshot(runtime)
end

dispatch_runtime = function(runtime, event)
  if mutation_events[event.kind] then
    return dispatch_mutation(runtime, event)
  end

  local result, err = M.transition(runtime.state, event)
  if not result then
    return nil, err
  end

  if event.kind == "clear_confirmed" then
    local ok, cleared, clear_err = pcall(runtime.deps.clear_project, runtime.key)
    if not ok then
      return nil, tostring(cleared)
    end
    if cleared == nil or cleared == false then
      return nil, tostring(clear_err or "clear failed")
    end
    -- The durable project-wide reset is complete; refresh the review marks so
    -- every attached tab of the project drops its rendered note marks too.
    local refreshed, refresh_err = pcall(runtime.deps.refresh_marks, runtime.key)
    if not refreshed then
      report(runtime, refresh_err)
    end
  end
  return apply_result(runtime, result)
end

--- Dispatch an event through the pure transition and execute its effects.
---@param scope table|string
---@param event table
---@return table|nil snapshot
---@return string|nil error
function M.dispatch(scope, event)
  local key = scope_key(scope)
  local runtime = key and runtimes[key] or nil
  if not runtime then
    return failure("no browser for project: " .. tostring(key))
  end
  return dispatch_runtime(runtime, event)
end

--- Return the note at the current list cursor as a deep value copy. Row 1 and
--- the empty-list placeholder return nil; selection never reads storage.
---@param scope table|string
---@param win number|nil defaults to the current window
---@return table|nil note
---@return string|nil error
function M.selected_note(scope, win)
  local key = scope_key(scope)
  local runtime = key and runtimes[key] or nil
  if not runtime or runtime.state.lifecycle ~= "open" then
    return failure("no open browser for project: " .. tostring(key))
  end
  if not win or win == 0 then
    win = vim.api.nvim_get_current_win()
  end
  if not valid_win(win) or vim.api.nvim_win_get_buf(win) ~= runtime.list_buf then
    return failure("window does not show the browser list")
  end
  local ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
  if not ok then
    return failure("cannot read browser cursor")
  end
  local note = runtime.state.ordered_notes[cursor[1] - 1]
  return note and copy(note) or nil
end

--- 'fillchars' for every browser window: the user's global value plus an
--- invisible end-of-buffer placeholder, serialized deterministically.
local function window_fillchars()
  local chars = vim.opt_global.fillchars:get()
  chars.eob = " "
  local parts = {}
  for key, value in pairs(chars) do
    if value ~= nil and tostring(value) ~= "" then
      parts[#parts + 1] = key .. ":" .. tostring(value)
    end
  end
  table.sort(parts)
  return table.concat(parts, ",")
end

local PANEL_WINHL = "Normal:HunkNotesBrowserNormal,NormalNC:HunkNotesBrowserNormal,"
  .. "CursorLine:HunkNotesBrowserCursorLine,"
  .. "WinSeparator:HunkNotesBrowserSeparator,VertSplit:HunkNotesBrowserSeparator"

local ROLE_WINHL = {
  list = PANEL_WINHL,
  preview = PANEL_WINHL .. ",WinBar:HunkNotesBrowserWinBar,WinBarNC:HunkNotesBrowserWinBarNC",
  compose = PANEL_WINHL
    .. ",WinBar:HunkNotesBrowserWinBarDraft,WinBarNC:HunkNotesBrowserWinBarDraft",
  detail = PANEL_WINHL,
}

--- The complete window-local option set for a browser pane role. Pure: the
--- caller supplies the already-merged 'fillchars' value.
---@param role "list"|"preview"|"compose"|"detail"
---@param fillchars string
---@return table
local function window_options(role, fillchars)
  local options = {
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    foldenable = false,
    statuscolumn = "",
    list = false,
    spell = false,
    scrolloff = 0,
    fillchars = fillchars,
    winhighlight = ROLE_WINHL[role],
  }
  if role == "list" then
    options.cursorline = true
    options.wrap = false
    options.linebreak = false
    options.winfixheight = true
  elseif role == "preview" then
    options.cursorline = false
    options.wrap = true
    options.linebreak = true
    options.winfixwidth = true
  elseif role == "compose" then
    options.cursorline = false
    options.wrap = true
    options.linebreak = true
    options.winfixwidth = true
  elseif role == "detail" then
    options.cursorline = false
    options.wrap = true
    options.linebreak = true
    options.winfixheight = true
  end
  return options
end

--- Apply one pane role's complete window-local chrome. Winbar text is never
--- touched here: panel and bar colors come exclusively from 'winhighlight'.
---@param win number
---@param role "list"|"preview"|"compose"|"detail"
local function set_window_options(win, role)
  local options = window_options(role, window_fillchars())
  for name, value in pairs(options) do
    vim.api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
end

--- The compose window role for the browser's current draft state.
---@param runtime table
---@return "preview"|"compose"
local function compose_role(runtime)
  return runtime.state and runtime.state.draft ~= nil and "compose" or "preview"
end

--- Re-apply every compose window's full role chrome after a buffer swap.
--- `nvim_win_set_buf` resets buffer-dependent window-local options (wrap,
--- linebreak, fillchars, statuscolumn, folds, ...) to the new buffer/global
--- values, so a swap must reassert the role. Preview and compose share the
--- same layout values; only their WinBar highlight mapping differs.
---@param runtime table
---@return boolean
local function sync_compose_window_roles(runtime)
  if not runtime or not runtime.state then
    return true
  end
  local role = compose_role(runtime)
  for _, win in ipairs(compose_windows(runtime)) do
    if valid_win(win) then
      set_window_options(win, role)
    end
  end
  return true
end

local function make_buffer(name, modifiable, filetype)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  for option, value in pairs({
    buftype = "nofile",
    swapfile = false,
    bufhidden = "hide",
    modifiable = modifiable,
    filetype = filetype,
  }) do
    vim.api.nvim_set_option_value(option, value, { buf = buf })
  end
  return buf
end

local function detail_target(target)
  if target.kind == "file" then
    return "file " .. target.path
  elseif target.kind == "line" then
    return ("%s line %d %s"):format(target.side, target.line, target.path)
  end
  return ("%s range %d-%d %s"):format(target.side, target.first, target.last, target.path)
end

local NO_NOTE_SELECTED = "No note selected"

local function escape_winbar(text)
  return (tostring(text or ""):gsub("%%", "%%%%"))
end

--- Pure compose-pane header for a live draft or the idle preview selection.
---@param draft table|nil
---@param shown_note table|nil
---@return string
function M.compose_header(draft, shown_note)
  if draft ~= nil then
    local mode = draft.editing_note and "Edit note: " or "New note: "
    return mode .. detail_target(draft.anchor)
  end
  if shown_note ~= nil then
    return "Preview: " .. detail_target(shown_note.target)
  end
  return "Preview"
end

--- Apply the compose header to every compose window. The cached header text
--- keeps repeated cursor movement on the same row O(1); a newly created or
--- re-shown compose window forces an application even when the text matches.
---@param runtime table
---@param shown_note table|nil
---@param force boolean|nil
---@return boolean|nil
---@return string|nil error
sync_compose_winbar = function(runtime, shown_note, force)
  if not runtime or not runtime.state then
    return true
  end
  local text = escape_winbar(M.compose_header(runtime.state.draft, shown_note))
  if not force and runtime.winbar_text == text then
    return true
  end
  for _, win in ipairs(compose_windows(runtime)) do
    if valid_win(win) then
      local ok, err = pcall(vim.api.nvim_set_option_value, "winbar", text, { win = win })
      if not ok then
        return nil, tostring(err)
      end
    end
  end
  runtime.winbar_text = text
  return true
end

local function set_detail_win(runtime, pane, win)
  if pane.home then
    runtime.detail_win = win
  elseif runtime.docks[pane.review_tab] then
    runtime.docks[pane.review_tab].detail_win = win
  end
end

--- Pure detail-pane content: the selected note's target, then every
--- same-target note's header and body, separated by "---" only between
--- matches. Marks are 0-based byte spans; the target value, note ids, authors,
--- and "[resolved]" tags carry their own colors.
---@param selected table|nil
---@param ordered_notes table[]
---@return table { lines: string[], marks: table[] }
function M.build_detail(selected, ordered_notes)
  if selected == nil then
    return {
      lines = { NO_NOTE_SELECTED },
      marks = {
        {
          row = 0,
          col = 0,
          end_col = #NO_NOTE_SELECTED,
          hl_group = "HunkNotesBrowserEmpty",
        },
      },
    }
  end

  local label = "Target: "
  local lines = { label .. detail_target(selected.target) }
  local marks = {
    { row = 0, col = 0, end_col = #label, hl_group = "HunkNotesBrowserMuted" },
    { row = 0, col = #label, end_col = #lines[1], hl_group = "HunkNotesBrowserAccent" },
  }

  local matches = {}
  for _, note in ipairs(ordered_notes or {}) do
    if model.targets_equal(note.target, selected.target) then
      matches[#matches + 1] = note
    end
  end
  -- A blank line separates the target from matches only when there are any.
  if #matches > 0 then
    lines[#lines + 1] = ""
  end
  for index, note in ipairs(matches) do
    if index > 1 then
      lines[#lines + 1] = "---"
      marks[#marks + 1] = {
        row = #lines - 1,
        col = 0,
        end_col = #"---",
        hl_group = "HunkNotesBrowserMuted",
      }
    end
    local head = ("Note %s — %s"):format(note.id, note.author)
    local row = #lines
    lines[#lines + 1] = head .. (note.resolved and " [resolved]" or "")
    local id_end = #("Note " .. tostring(note.id))
    marks[#marks + 1] = { row = row, col = 0, end_col = id_end, hl_group = "HunkNotesBrowserSha" }
    marks[#marks + 1] = {
      row = row,
      col = id_end,
      end_col = #head,
      hl_group = "HunkNotesBrowserMuted",
    }
    if note.resolved then
      marks[#marks + 1] = {
        row = row,
        col = #head,
        end_col = #head + #" [resolved]",
        hl_group = "HunkNotesResolved",
        priority = 200,
      }
    end
    for _, line in ipairs(compose.lines(note.text)) do
      lines[#lines + 1] = line
    end
  end
  return { lines = lines, marks = marks }
end

sync_detail = function(runtime)
  if not runtime.state.detail_visible then
    keyhelp.close_for(runtime.detail_buf)
    for _, pane in ipairs(all_panes(runtime)) do
      close_window(pane.detail_win)
      set_detail_win(runtime, pane, nil)
    end
    if valid_buf(runtime.detail_buf) then
      pcall(vim.api.nvim_buf_delete, runtime.detail_buf, { force = true })
    end
    runtime.detail_buf = nil
    return true
  end

  local pane = active_pane(runtime)
  if not shows(pane.list_win, runtime.list_buf) then
    return true
  end
  local selected, select_err = M.selected_note(runtime.key, pane.list_win)
  if select_err then
    return nil, select_err
  end
  local detail = M.build_detail(selected, runtime.state.ordered_notes)
  local lines = detail.lines

  if not valid_buf(runtime.detail_buf) then
    runtime.detail_buf = make_buffer("hunknotes://" .. runtime.key .. "/"
      .. tostring(runtime.state.generation) .. "/detail", false, "hunknotes-detail")
    runtime.detail_mapped = false
  end
  vim.api.nvim_set_option_value("modifiable", true, { buf = runtime.detail_buf })
  vim.api.nvim_buf_set_lines(runtime.detail_buf, 0, -1, false, lines)
  vim.api.nvim_set_option_value("modifiable", false, { buf = runtime.detail_buf })
  pcall(vim.api.nvim_buf_clear_namespace, runtime.detail_buf, runtime.ns, 0, -1)
  for _, mark in ipairs(detail.marks) do
    pcall(vim.api.nvim_buf_set_extmark, runtime.detail_buf, runtime.ns, mark.row,
      mark.col, {
        end_col = mark.end_col,
        hl_group = mark.hl_group,
        priority = mark.priority,
      })
  end

  if not shows(pane.detail_win, runtime.detail_buf) then
    close_window(pane.detail_win)
    local win = vim.api.nvim_open_win(runtime.detail_buf, false, {
      split = "below",
      win = pane.list_win,
      height = math.min(10, math.max(3, #lines + 1)),
    })
    set_detail_win(runtime, pane, win)
    set_window_options(win, "detail")
  end
  if not runtime.detail_mapped then
    map_buffer(runtime, runtime.detail_buf, runtime.config.keys.close, function()
      M.close(runtime.key)
    end, "General", "Close the notes browser")
    map_buffer(runtime, runtime.detail_buf, runtime.config.keys.help, function()
      local _, err = M.dispatch(runtime.key, { kind = "help", buffer = "detail" })
      report(runtime, err)
    end, "General", "Show this key help")
    map_buffer(runtime, runtime.detail_buf, runtime.config.keys.detail, function()
      local _, err = M.dispatch(runtime.key, { kind = "toggle_detail" })
      report(runtime, err)
    end, "Browser", "Toggle note detail")
    runtime.detail_mapped = true
  end
  return true
end

--- Render the complete text of the note highlighted in the list into the
--- persistent read-only preview buffer. Cache-only: the selection comes from
--- the ordered projection and no durable read or window allocation happens.
---@param runtime table
---@param force boolean|nil re-render even when the cached selection matches
---@return boolean|nil
---@return string|nil error
sync_preview = function(runtime, force)
  if not runtime or not runtime.state or runtime.state.lifecycle ~= "open" then
    return true
  end
  -- The compose window shows the draft while composing; the preview is frozen.
  if runtime.state.draft ~= nil then
    return true
  end
  local buf = runtime.preview_buf
  if not valid_buf(buf) then
    return true
  end

  local pane = active_pane(runtime)
  local selected
  if shows(pane.list_win, runtime.list_buf) then
    local note, select_err = M.selected_note(runtime.key, pane.list_win)
    if select_err then
      return nil, select_err
    end
    selected = note
  end

  local enabled = not runtime.config or runtime.config.preview ~= false
  local shown = enabled and selected or nil
  -- The header always names the highlighted note's target, even when preview
  -- body rendering is disabled; keying on the effective enabled state makes a
  -- false -> true toggle re-render the body without a cursor move.
  local selected_key = selected and (tostring(selected.id) .. ":"
    .. tostring(selected.modified_at or selected.created_at)) or ""
  local key = (enabled and "preview:" or "disabled:") .. selected_key

  -- Repeated cursor movement on the same row is a key comparison only; the
  -- complete text is built and compared when the selection key changes.
  if not force and runtime.preview_note_key == key then
    return true
  end

  -- Every cache miss rewrites the preview's own styling: clearing is safe
  -- because the placeholder mark below is the only mark this namespace paints
  -- in the preview buffer.
  pcall(vim.api.nvim_buf_clear_namespace, buf, runtime.ns, 0, -1)

  local lines = shown and compose.lines(shown.text) or { NO_NOTE_SELECTED }
  local body = table.concat(lines, "\n")
  if runtime.preview_body ~= body then
    local was_modifiable = vim.api.nvim_get_option_value("modifiable", { buf = buf })
    local ok, set_err = pcall(function()
      vim.api.nvim_set_option_value("modifiable", true, { buf = buf })
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    end)
    local restored, restore_err = pcall(vim.api.nvim_set_option_value,
      "modifiable", was_modifiable, { buf = buf })
    if not ok then
      return nil, tostring(set_err)
    end
    if not restored then
      return nil, tostring(restore_err)
    end
  end
  if shown == nil then
    pcall(vim.api.nvim_buf_set_extmark, buf, runtime.ns, 0, 0, {
      end_col = #NO_NOTE_SELECTED,
      hl_group = "HunkNotesBrowserEmpty",
    })
  end
  runtime.preview_note_key = key
  runtime.preview_body = body
  local _, winbar_err = sync_compose_winbar(runtime, selected, force)
  if winbar_err then
    return nil, winbar_err
  end
  return true
end

local function ensure_buffers(runtime)
  if not valid_buf(runtime.list_buf) then
    local suffix = "/" .. tostring(runtime.state.generation)
    runtime.list_buf = make_buffer("hunknotes://" .. runtime.key .. suffix .. "/list", false, "hunknotes-browser")
  end
  if not valid_buf(runtime.preview_buf) then
    local suffix = "/" .. tostring(runtime.state.generation)
    runtime.preview_buf = make_buffer("hunknotes://" .. runtime.key .. suffix .. "/preview", false, "hunknotes-preview")
    runtime.preview_note_key = nil
    runtime.preview_body = nil
  end
  -- A live draft's buffer is a leak-net-guarded display copy; the body lives in
  -- pure state. If a window close or engine churn wiped it, rebuild it before a
  -- pane is opened so the draft is never stranded behind an invalid handle.
  if runtime.state and runtime.state.draft and not valid_buf(runtime.compose_buf) then
    local buf, err = create_draft_buffer(runtime, runtime.state.draft, "hide")
    if not buf then
      return nil, err
    end
    runtime.compose_buf = buf
  end
  return true
end

open_home = function(runtime, enter)
  local buffers_ok, buffers_err = ensure_buffers(runtime)
  if not buffers_ok then
    return nil, buffers_err
  end
  if not shows(runtime.list_win, runtime.list_buf) then
    local height = math.max(3, math.min(runtime.height, math.floor(vim.o.lines * 0.4)))
    runtime.list_win = vim.api.nvim_open_win(runtime.list_buf, enter == true, {
      split = "below",
      win = -1,
      height = height,
    })
    set_window_options(runtime.list_win, "list")
  elseif enter then
    vim.api.nvim_set_current_win(runtime.list_win)
  end

  local target = display_buf(runtime)
  if valid_win(runtime.compose_win) then
    swap_window(runtime.compose_win, target)
  else
    local width = math.max(20, math.min(runtime.compose_width, math.floor(vim.o.columns * 0.5)))
    runtime.compose_win = vim.api.nvim_open_win(target, false, {
      split = "right",
      win = runtime.list_win,
      width = width,
    })
    set_window_options(runtime.compose_win, compose_role(runtime))
  end
  sync_compose_window_roles(runtime)
  if runtime.compose_buf then
    mark_draft_visible(runtime)
  end
  local _, winbar_err = sync_compose_winbar(runtime, shown_preview_note(runtime), true)
  if winbar_err then
    return nil, winbar_err
  end
  runtime.state.home_visible = true
  return true
end

local function create_home(runtime)
  return open_home(runtime, true)
end

local function dock_context(runtime, review_tab, supplied, previous)
  local attachment = session.get(review_tab)
  local context = supplied or (previous and previous.context) or {
    tabpage = review_tab,
    engine_session_id = attachment and attachment.engine_session_id or nil,
  }
  local captured = note_actions.capture_context(context)
  if note_actions.refresh_context then
    captured = note_actions.refresh_context(captured) or captured
  end
  return captured
end

create_dock = function(runtime, value)
  local review_tab = value.review_tab
  local existing = runtime.docks[review_tab]
  local draft_hidden = draft_not_displayed(runtime)
  local target = display_buf(runtime)
  if not draft_hidden and existing and shows(existing.list_win, runtime.list_buf)
      and shows(existing.compose_win, target) then
    if runtime.compose_buf then
      mark_draft_visible(runtime)
    end
    return existing
  end
  if not vim.api.nvim_tabpage_is_valid(review_tab) then
    return nil, "review tab is no longer valid: " .. tostring(review_tab)
  end
  local buffers_ok, buffers_err = ensure_buffers(runtime)
  if not buffers_ok then
    return nil, buffers_err
  end
  target = display_buf(runtime)

  local height = math.max(3, math.min(runtime.height, math.floor(vim.o.lines * 0.4)))
  local opened, list_win_or_err = pcall(function()
    local function open_list()
      return vim.api.nvim_open_win(runtime.list_buf, false, {
        split = "below",
        win = -1,
        height = height,
      })
    end
    if vim.api.nvim_get_current_tabpage() == review_tab then
      return open_list()
    end
    local anchor = vim.api.nvim_tabpage_get_win(review_tab)
    return vim.api.nvim_win_call(anchor, open_list)
  end)
  if not opened then
    return nil, tostring(list_win_or_err)
  end
  local list_win = list_win_or_err

  local width = math.max(20, math.min(runtime.compose_width, math.floor(vim.o.columns * 0.5)))
  local compose_opened, compose_win_or_err = pcall(vim.api.nvim_open_win, target, false, {
    split = "right",
    win = list_win,
    width = width,
  })
  if not compose_opened then
    close_window(list_win)
    return nil, tostring(compose_win_or_err)
  end

  local attachment = session.get(review_tab)
  local dock = {
    review_tab = review_tab,
    list_win = list_win,
    compose_win = compose_win_or_err,
    context = dock_context(runtime, review_tab, value.context, existing),
    session_generation = value.session_generation
      or (existing and existing.session_generation)
      or (attachment and attachment.generation) or nil,
  }
  runtime.docks[review_tab] = dock
  set_window_options(list_win, "list")
  set_window_options(dock.compose_win, compose_role(runtime))
  sync_compose_window_roles(runtime)
  if runtime.compose_buf then
    mark_draft_visible(runtime)
  end
  local _, winbar_err = sync_compose_winbar(runtime, shown_preview_note(runtime), true)
  if winbar_err then
    close_window(dock.compose_win)
    close_window(list_win)
    runtime.docks[review_tab] = nil
    return nil, winbar_err
  end
  return dock
end

revalidate_dock = function(runtime, value)
  local review_tab = value.review_tab
  local existing = runtime.docks[review_tab]
  local draft_hidden = draft_not_displayed(runtime)
  local target = display_buf(runtime)
  if not draft_hidden and existing and shows(existing.list_win, runtime.list_buf)
      and shows(existing.compose_win, target) then
    if runtime.compose_buf then
      mark_draft_visible(runtime)
    end
    existing.context = dock_context(runtime, review_tab, value.context, existing)
    existing.session_generation = value.session_generation or existing.session_generation
    return existing
  end

  local context = dock_context(runtime, review_tab, value.context, existing)
  local generation = value.session_generation or (existing and existing.session_generation)
  close_dock(runtime, review_tab)
  local rebuilt, rebuild_err = create_dock(runtime, {
    review_tab = review_tab,
    context = context,
    session_generation = generation,
  })
  if not rebuilt and existing then
    -- close_dock already removed the runtime map and windows; reconcile the
    -- pure projection so the next compose can recreate the dock. Do not run
    -- the review_closed effect: the windows/map are already gone.
    local reconciled = M.transition(runtime.state, {
      kind = "review_closed",
      review_tab = review_tab,
    })
    if reconciled then
      runtime.state = reconciled.state
    end
  end
  return rebuilt, rebuild_err
end

--- Focus the already-live draft without replacing its body. Prefer the dock
--- that requested compose, then the home compose window, then any window
--- already displaying the draft buffer; a window left on the preview is
--- swapped back to the draft.
local function focus_live_draft(runtime, review_tab)
  if not runtime or not runtime.state or not runtime.state.draft then
    return nil, "no compose draft"
  end
  if not valid_buf(runtime.compose_buf) then
    local _, build_err = ensure_buffers(runtime)
    if build_err then
      return nil, build_err
    end
  end
  local buf = runtime.compose_buf
  if not valid_buf(buf) then
    return nil, "compose draft buffer is not open"
  end
  -- Never move focus, reset the cursor, or re-enter Insert mode when the
  -- author is already in the live draft.
  local current = vim.api.nvim_get_current_win()
  if valid_win(current) and vim.api.nvim_win_get_buf(current) == buf then
    return true
  end

  local win
  local dock = review_tab and runtime.docks and runtime.docks[review_tab]
  if dock and valid_win(dock.compose_win) then
    win = dock.compose_win
  elseif valid_win(runtime.compose_win) then
    win = runtime.compose_win
  else
    for _, candidate in ipairs(vim.fn.win_findbuf(buf)) do
      if valid_win(candidate) then
        win = candidate
        break
      end
    end
  end
  if not win then
    return nil, "compose window is not open"
  end

  -- A focus move can trigger a cross-window/cross-tab BufLeave. Suppress the
  -- draft's save-on-leave seam so preserving the draft never saves or closes it.
  local function focus()
    if not valid_win(win) then
      return nil, "compose window is not open"
    end
    if vim.api.nvim_win_get_buf(win) ~= buf then
      local swapped = swap_window(win, buf)
      if not swapped then
        return nil, "could not show the live compose draft"
      end
      mark_draft_visible(runtime)
      sync_compose_window_roles(runtime)
      local _, winbar_err = sync_compose_winbar(runtime, nil, true)
      if winbar_err then
        return nil, winbar_err
      end
    end
    -- Re-check after the swap and before focus: the draft may have been
    -- cancelled or the window repointed by a callback.
    if not runtime.state or not runtime.state.draft or runtime.compose_buf ~= buf
        or not valid_buf(buf) or not valid_win(win)
        or vim.api.nvim_win_get_buf(win) ~= buf then
      return nil, "compose draft is no longer displayable"
    end
    vim.api.nvim_set_current_win(win)
    if not valid_win(win) or vim.api.nvim_win_get_buf(win) ~= buf then
      return nil, "compose window no longer shows the live draft"
    end
    vim.cmd("startinsert")
    return true
  end

  local focused, focus_err = without_leave_save(runtime, focus)
  if not focused then
    return nil, focus_err
  end
  return true
end

--- Open (or reopen) the project browser docked in `review_tab` and start a
--- new compose draft at `target`. An already-live draft is preserved and
--- focused instead of overwritten. Docking must be enabled: an undocked home
--- browser is never created by a diff-pane compose request.
---@param scope table canonical scope value
---@param review_tab number review tabpage
---@param target table line/range/file target
---@param opts table|nil ({ config, context, session_generation, ... open deps })
---@return table|nil snapshot
---@return string|nil error
function M.compose_from_diff(scope, review_tab, target, opts)
  opts = opts or {}
  local scope_err = validate_scope(scope)
  if scope_err then
    return nil, scope_err
  end
  if type(review_tab) ~= "number"
      or not vim.api.nvim_tabpage_is_valid(review_tab) then
    return nil, "invalid review tab"
  end
  local canonical = model.normalize_target(target)
  if not canonical then
    return nil, "invalid compose target"
  end

  local browser_config = make_config(opts)
  if browser_config.dock == false then
    return nil, "browser docking is disabled"
  end

  local key = scope_key(scope)
  local runtime = runtimes[key]
  local context = opts.context
  local session_generation = opts.session_generation
  local dock_opts = {
    config = opts.config,
    context = context,
    session_generation = session_generation,
  }

  if runtime and runtime.state and runtime.state.draft ~= nil then
    local dock = runtime.docks and runtime.docks[review_tab]
    local has_window = valid_win(runtime.compose_win)
      or (dock and valid_win(dock.compose_win))
      or (valid_buf(runtime.compose_buf) and #vim.fn.win_findbuf(runtime.compose_buf) > 0)
    if not has_window then
      -- A review close preserves the draft hidden. Give it a pane in the
      -- requesting review (or home) so it can be focused, without creating a
      -- second draft.
      local _, host_err
      if runtime.state.home_visible then
        _, host_err = M.dock(scope, review_tab, dock_opts)
      else
        _, host_err = M.review_opened(scope, review_tab, dock_opts)
      end
      if host_err then
        report(runtime, host_err)
      end
    end
    local focused, focus_err = focus_live_draft(runtime, review_tab)
    if focused then
      runtime.state.list_has_focus = false
    elseif focus_err then
      report(runtime, focus_err)
    end
    return nil, "browser already has a compose draft"
  end

  if not runtime or not runtime.state or runtime.state.lifecycle ~= "open" then
    -- Refuse a review tab already owned by another project before opening the
    -- home browser: a failed handoff must not leave an orphan home split.
    for owner_key, owner_runtime in pairs(runtimes) do
      if owner_key ~= key and owner_runtime.state
          and dock_index(owner_runtime.state, review_tab) then
        return nil, "review tab already has a dock for project: " .. tostring(owner_key)
      end
    end
    local opened, open_err = M.open(scope, nil, opts)
    if not opened then
      return nil, open_err
    end
    runtime = runtimes[key]
    local docked, dock_err = M.review_opened(scope, review_tab, dock_opts)
    if not docked then
      -- Roll back the home browser this call created. No note data is touched.
      pcall(M.close, scope)
      return nil, dock_err
    end
  else
    local dock = runtime.docks[review_tab]
    if dock then
      -- Revalidate through the same seam used by engine window changes: a
      -- dock whose list/compose window was closed out of band is rebuilt in
      -- place (same review tab, no second dock) before a draft is dispatched.
      local revalidated, revalidate_err = revalidate_dock(runtime, {
        review_tab = review_tab,
        context = context,
        session_generation = session_generation,
      })
      if not revalidated then
        return nil, revalidate_err
      end
    else
      local docked, dock_err
      if runtime.state.home_visible then
        docked, dock_err = M.dock(scope, review_tab, dock_opts)
      else
        docked, dock_err = M.review_opened(scope, review_tab, dock_opts)
      end
      if not docked then
        return nil, dock_err
      end
    end
  end

  return dispatch_runtime(runtime, {
    kind = "compose_at_cursor",
    target = canonical,
    review_tab = review_tab,
    generation = runtime.state.generation,
  })
end

map_buffer = function(runtime, buf, lhs, rhs, section, desc)
  if not lhs or lhs == "" then
    return
  end
  vim.keymap.set("n", lhs, rhs, keyhelp.opts(buf, section, desc, {
    buffer = buf,
    nowait = true,
    noremap = true,
    silent = true,
  }))
end

local function save_draft(runtime, body)
  local draft = runtime.state.draft
  if not draft then
    return nil, "no compose draft"
  end
  return dispatch_runtime(runtime, {
    kind = draft.editing_note and "save_edit" or "save_new",
    body = body,
    generation = runtime.state.generation,
  })
end

--- Close the live draft and re-point every compose window at the preview.
--- focus is "list" for explicit :w/<Esc> closes and "keep" when the author is
--- already navigating away (BufLeave). Idempotent and validity guarded.
---@param runtime table
---@param focus "list"|"keep"
---@return boolean
---@return string|nil error
close_draft = function(runtime, focus)
  local buf = runtime.compose_buf
  if not buf then
    return true
  end
  runtime.compose_buf = nil
  -- A save or abandon is final: clear 'modified' so switching the window away
  -- cannot fail with E37 (No write since last change).
  if valid_buf(buf) then
    pcall(vim.api.nvim_set_option_value, "modified", false, { buf = buf })
  end
  -- Swap before delete: deleting a buffer displayed in a window closes that
  -- window. noautocmd keeps third-party BufLeave/BufEnter handlers out.
  for _, win in ipairs(compose_windows(runtime)) do
    if valid_win(win) and vim.api.nvim_win_get_buf(win) == buf then
      swap_window(win, runtime.preview_buf)
    end
  end
  -- Styling is best-effort here: a failed option must never skip the teardown
  -- below, so its error is reported only after all cleanup has run.
  local styled, style_err = pcall(sync_compose_window_roles, runtime)
  keyhelp.close_for(buf)
  if valid_buf(buf) then
    -- A hidden preserved draft (review close) has bufhidden=hide and needs an
    -- explicit delete; the delete may run during a redraw or leave callback.
    local function delete()
      if valid_buf(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    local scheduled = pcall(runtime.deps.defer, delete, 0)
    if not scheduled then
      delete()
    end
  end
  if focus == "list" then
    pcall(vim.cmd, "stopinsert")
    local pane = active_pane(runtime)
    if valid_win(pane.list_win) then
      pcall(vim.api.nvim_set_current_win, pane.list_win)
    end
  end
  -- Re-render from the list cursor's current row, never the pre-draft note.
  local _, preview_err = sync_preview(runtime, true)
  if preview_err then
    return nil, preview_err
  end
  if not styled then
    return nil, tostring(style_err)
  end
  return true
end

--- Roll back a draft whose compose pane could not be focused. Cancel the pure
--- draft and remove the draft buffer so visible state never keeps a draft with
--- no compose buffer or display window. Best-effort: a stale buffer is deleted
--- even when restoring the winbar fails.
---@param runtime table
---@param previous_buf number|nil buffer present before open_draft
---@return string|nil error from restoring the preview
rollback_compose_draft = function(runtime, previous_buf)
  local buf = runtime.compose_buf
  local canceled = runtime.state and M.transition(runtime.state, {
    kind = "cancel",
    generation = runtime.state.generation,
  })
  if canceled then
    runtime.state = canceled.state
  elseif runtime.state and runtime.state.draft then
    runtime.state.draft = nil
    runtime.state.list_has_focus = true
  end

  if buf ~= nil and buf ~= previous_buf then
    runtime.compose_buf = buf
    pcall(close_draft, runtime, "keep")
    if runtime.compose_buf == buf then
      runtime.compose_buf = nil
    end
    if valid_buf(buf) then
      for _, win in ipairs(compose_windows(runtime)) do
        if valid_win(win) and vim.api.nvim_win_get_buf(win) == buf then
          swap_window(win, runtime.preview_buf)
        end
      end
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  else
    runtime.compose_buf = previous_buf
  end

  pcall(vim.cmd, "stopinsert")
  pcall(sync_compose_window_roles, runtime)
  pcall(sync_compose_winbar, runtime, shown_preview_note(runtime), true)
  local _, preview_err = sync_preview(runtime, true)
  return preview_err
end

--- Save-on-leave: a dirty draft is saved through the same durable path as :w
--- and then closed without redirecting focus. Empty and unchanged drafts close
--- silently with no write. A failed save keeps the draft open and reports.
--- Relax the draft's leak net before returning: BufLeave may be firing because
--- its last window is closing, and bufhidden=wipe would destroy the only copy
--- before the error can be acted on. mark_draft_visible restores the net when
--- a compose window shows the draft again.
local function preserve_failed_draft(buf)
  if valid_buf(buf) then
    pcall(vim.api.nvim_set_option_value, "bufhidden", "hide", { buf = buf })
  end
end

local function handle_draft_leave(runtime, buf)
  if runtime.suppress_leave_save or runtime.compose_buf ~= buf then
    return
  end
  if not runtime.state or not runtime.state.draft then
    return
  end
  if runtime.draft_leaving then
    return
  end
  runtime.draft_leaving = true

  local body, body_err = compose.body(buf)
  if not body then
    runtime.draft_leaving = false
    preserve_failed_draft(buf)
    report(runtime, body_err)
    return
  end
  if runtime.state.draft.body ~= body then
    local _, change_err = dispatch_runtime(runtime, {
      kind = "draft_changed",
      body = body,
      generation = runtime.state.generation,
    })
    if change_err then
      runtime.draft_leaving = false
      preserve_failed_draft(buf)
      report(runtime, change_err)
      return
    end
  end

  local draft = runtime.state.draft
  local dirty = body ~= "" and (draft.editing_note == nil or body ~= draft.editing_note.text)
  local ok, action_err
  runtime.leave_close = true
  runtime.suppress_leave_save = true
  if dirty then
    ok, action_err = save_draft(runtime, body)
  else
    ok, action_err = dispatch_runtime(runtime, {
      kind = "cancel",
      generation = runtime.state.generation,
    })
  end
  runtime.suppress_leave_save = false
  runtime.leave_close = false
  runtime.draft_leaving = false

  if not ok then
    preserve_failed_draft(buf)
    report(runtime, action_err or "could not save note")
    return
  end
  if runtime.state and runtime.state.draft == nil and runtime.compose_buf == buf then
    close_draft(runtime, "keep")
  end
end

--- Create and attach a fresh acwrite draft buffer filled from the pure draft
--- body. The buffer is not displayed and runtime.compose_buf is not changed.
--- bufhidden is "wipe" for an ordinary visible draft and "hide" while a
--- recovered draft waits for a compose pane.
---@param runtime table
---@param draft table
---@param bufhidden "wipe"|"hide"
---@return number|nil buffer
---@return string|nil error
create_draft_buffer = function(runtime, draft, bufhidden)
  local keys = runtime.config.keys or {}
  runtime.draft_seq = (runtime.draft_seq or 0) + 1
  local suffix = "/" .. tostring(runtime.state.generation)
    .. "/draft-" .. tostring(runtime.draft_seq)
  local buf
  local filled, fill_err = pcall(function()
    buf = make_buffer("hunknotes://" .. runtime.key .. suffix, true, "hunknotes-compose")
    -- acwrite makes :w dispatch BufWriteCmd instead of rejecting the buffer.
    vim.api.nvim_set_option_value("buftype", "acwrite", { buf = buf })
    -- bufhidden=wipe is the leak safety net. A deliberate review close
    -- temporarily relaxes it so the live draft survives hidden for re-docking;
    -- recovery rebuilds the display copy when it had already been wiped.
    vim.api.nvim_set_option_value("bufhidden", bufhidden, { buf = buf })
    -- Fill before show: the first displayed frame is already complete.
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, compose.lines(draft.body))
    vim.api.nvim_set_option_value("modified", false, { buf = buf })
  end)
  if not filled then
    if valid_buf(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    return nil, tostring(fill_err)
  end

  compose.attach({
    buf = buf,
    group = runtime.augroup,
    list_win = function()
      return active_pane(runtime).list_win
    end,
    on_save = function(body)
      local from_leave = runtime.leave_close == true
      local result, save_err = without_leave_save(runtime, function()
        return save_draft(runtime, body)
      end)
      if result and not from_leave then
        -- BufWriteCmd restores its invocation window after this callback;
        -- re-assert the list focus once :w has completely returned.
        vim.schedule(function()
          if runtime.state and runtime.state.lifecycle == "open"
              and runtime.state.draft == nil then
            local pane = active_pane(runtime)
            if valid_win(pane.list_win) then
              pcall(vim.api.nvim_set_current_win, pane.list_win)
            end
          end
        end)
      end
      return result, save_err
    end,
    on_body = function(body)
      if runtime.state and runtime.state.draft then
        local _, change_err = dispatch_runtime(runtime, {
          kind = "draft_changed",
          body = body,
          generation = runtime.state.generation,
        })
        report(runtime, change_err)
      end
    end,
    on_leave = function(leaving)
      handle_draft_leave(runtime, leaving)
    end,
    on_cancel = function()
      without_leave_save(runtime, function()
        local _, cancel_err = dispatch_runtime(runtime, {
          kind = "cancel",
          generation = runtime.state.generation,
        })
        report(runtime, cancel_err)
      end)
    end,
    report = function(message)
      report(runtime, message)
    end,
  })
  map_buffer(runtime, buf, keys.close, function()
    M.close(runtime.key)
  end, "General", "Close the notes browser")
  map_buffer(runtime, buf, keys.help, function()
    local _, err = M.dispatch(runtime.key, { kind = "help", buffer = "compose" })
    report(runtime, err)
  end, "General", "Show this key help")
  return buf
end

--- Create a fresh acwrite draft buffer, fill it before showing it, attach its
--- buffer-local behavior, then swap every compose window to it under
--- noautocmd. The previous draft (if any) is closed by its own exit path.
---@param runtime table
---@param pane table active browser pane
---@return number|nil buffer
---@return string|nil error
open_draft = function(runtime, pane)
  local draft = runtime.state.draft
  if not draft then
    return nil, "no compose draft"
  end
  if not pane or not valid_win(pane.compose_win) then
    return nil, "compose window is not open"
  end

  local buf, create_err = create_draft_buffer(runtime, draft, "wipe")
  if not buf then
    return nil, create_err
  end
  runtime.compose_buf = buf

  for _, win in ipairs(compose_windows(runtime)) do
    swap_window(win, buf)
  end
  sync_compose_window_roles(runtime)
  local _, winbar_err = sync_compose_winbar(runtime, nil, true)
  if winbar_err then
    return nil, winbar_err
  end
  if not shows(pane.compose_win, buf) then
    return nil, "compose window is not open"
  end
  local focused, focus_err = compose.focus_win(pane.compose_win)
  if not focused then
    return nil, focus_err
  end
  return buf
end

local function selected_event(runtime, kind)
  local note, err = M.selected_note(runtime.key, active_pane(runtime).list_win)
  if err then
    return nil, err
  end
  if not note then
    return nil, "no note selected"
  end
  return dispatch_runtime(runtime, {
    kind = kind,
    note = note,
    generation = runtime.state.generation,
  })
end

local function install_mappings(runtime)
  local keys = runtime.config.keys or {}
  for _, buf in ipairs({ runtime.list_buf, runtime.preview_buf }) do
    map_buffer(runtime, buf, keys.close, function()
      M.close(runtime.key)
    end, "General", "Close the notes browser")
    map_buffer(runtime, buf, keys.help, function()
      local _, err = M.dispatch(runtime.key, {
        kind = "help",
        buffer = buf == runtime.preview_buf and "compose" or "list",
      })
      report(runtime, err)
    end, "General", "Show this key help")
  end
  map_buffer(runtime, runtime.list_buf, keys.reload, function()
    local _, err = M.dispatch(runtime.key, { kind = "reload" })
    report(runtime, err)
  end, "Browser", "Reload notes from storage")
  map_buffer(runtime, runtime.list_buf, keys.add, function()
    local note, select_err = M.selected_note(runtime.key, active_pane(runtime).list_win)
    if select_err then
      report(runtime, select_err)
      return
    end
    if note then
      local _, err = dispatch_runtime(runtime, { kind = "compose_at_note", note = note })
      report(runtime, err)
      return
    end
    -- Capture the real diff target before compose_focus can change windows.
    local target, target_err = runtime.deps.resolve_target(active_pane(runtime).context)
    if not target then
      report(runtime, target_err or "could not resolve diff target")
      return
    end
    local _, err = dispatch_runtime(runtime, { kind = "compose_at_cursor", target = target })
    report(runtime, err)
  end, "Browser", "Add a note at the selected note or diff cursor")
  map_buffer(runtime, runtime.list_buf, keys.edit, function()
    local _, err = selected_event(runtime, "edit")
    report(runtime, err)
  end, "Browser", "Edit the selected note")
  map_buffer(runtime, runtime.list_buf, keys.delete, function()
    local _, err = selected_event(runtime, "request_delete")
    report(runtime, err)
  end, "Browser", "Delete the selected note (with confirmation)")
  map_buffer(runtime, runtime.list_buf, keys.jump, function()
    local _, err = selected_event(runtime, "jump")
    report(runtime, err)
  end, "Browser", "Jump the diff to the selected note")
  map_buffer(runtime, runtime.list_buf, keys.resolve, function()
    local _, err = selected_event(runtime, "resolve")
    report(runtime, err)
  end, "Browser", "Toggle the selected note resolved")
  map_buffer(runtime, runtime.list_buf, keys.detail, function()
    local _, err = M.dispatch(runtime.key, { kind = "toggle_detail" })
    report(runtime, err)
  end, "Browser", "Toggle the selected note and same-target detail")
end

cancel_follow = function(runtime)
  runtime.follow_seq = (runtime.follow_seq or 0) + 1
  if not runtime.state or runtime.state.lifecycle ~= "open" then
    return
  end
  if runtime.state.pending_follow ~= nil or runtime.state.follow_due_at ~= nil then
    local result = M.transition(runtime.state, { kind = "follow_cancelled" })
    if result then
      runtime.state = result.state
    end
  end
end

local function current_dock(runtime)
  local win = vim.api.nvim_get_current_win()
  local tab = vim.api.nvim_get_current_tabpage()
  local dock = runtime.docks and runtime.docks[tab] or nil
  if dock and dock.list_win == win and shows(win, runtime.list_buf) then
    return dock, tab, win
  end
  return nil
end

local function follow_token_current(runtime, token)
  if runtimes[runtime.key] ~= runtime or runtime.disposed
      or runtime.state.lifecycle ~= "open"
      or runtime.state.generation ~= token.browser_generation
      or runtime.follow_seq ~= token.follow_sequence then
    return false
  end
  local dock = runtime.docks[token.review_tab]
  if not dock or dock.list_win ~= token.dock_window
      or not shows(dock.list_win, runtime.list_buf)
      or vim.api.nvim_get_current_win() ~= token.dock_window
      or vim.api.nvim_get_current_tabpage() ~= token.review_tab then
    return false
  end
  if token.session_generation
      and not session.is_current(token.review_tab, token.session_generation) then
    return false
  end
  local attachment = session.get(token.review_tab)
  if attachment and dock.context and dock.context.engine_session_id
      and attachment.engine_session_id ~= dock.context.engine_session_id then
    return false
  end
  if not runtime.config.follow or not note_index(runtime.state, token.note_id) then
    return false
  end
  return true
end

local function run_follow_due(runtime, token)
  if not follow_token_current(runtime, token) then
    -- Never let an old callback cancel a newer arm. A current-but-invalid arm
    -- is consumed so focus/config changes cannot replay it unexpectedly later.
    if runtimes[runtime.key] == runtime and runtime.follow_seq == token.follow_sequence then
      cancel_follow(runtime)
    end
    return
  end
  local now = runtime.deps.now()
  if runtime.state.follow_due_at and now < runtime.state.follow_due_at then
    runtime.deps.defer(function()
      run_follow_due(runtime, token)
    end, math.max(1, runtime.state.follow_due_at - now))
    return
  end
  local _, err = dispatch_runtime(runtime, {
    kind = "follow_due",
    now = now,
    config = runtime.config,
    generation = token.browser_generation,
    list_has_focus = true,
    review_tab = token.review_tab,
    dock_window = token.dock_window,
    session_generation = token.session_generation,
    follow_sequence = token.follow_sequence,
  })
  report(runtime, err)
end

schedule_follow = function(runtime)
  cancel_follow(runtime)
  if runtime.state.lifecycle ~= "open" or not runtime.config.follow
      or runtime.state.follow_suppressed then
    return
  end
  local dock, review_tab, dock_window = current_dock(runtime)
  if not dock then
    return
  end
  local note = M.selected_note(runtime.key, dock_window)
  if not note then
    return
  end
  local now = runtime.deps.now()
  local scheduled, err = dispatch_runtime(runtime, {
    kind = "cursor_moved",
    note = note,
    now = now,
    config = runtime.config,
    list_has_focus = true,
  })
  if not scheduled then
    return
  end

  local attachment = session.get(review_tab)
  local token = {
    scope = runtime.key,
    browser_generation = runtime.state.generation,
    session_generation = dock.session_generation or (attachment and attachment.generation) or nil,
    review_tab = review_tab,
    dock_window = dock_window,
    follow_sequence = runtime.follow_seq,
    note_id = note.id,
  }
  local delay = math.max(0, tonumber(runtime.config.follow_debounce_ms) or 150)
  runtime.deps.defer(function()
    run_follow_due(runtime, token)
  end, delay)
end

execute_follow = function(runtime, value, context)
  local ok, err = runtime.deps.follow(context.tabpage, { target = copy(value.anchor) }, {
    origin_win = value.dock_window,
    require_window = true,
    session_generation = value.session_generation,
  })
  local dock = runtime.docks[value.review_tab]
  if dock and shows(dock.list_win, runtime.list_buf) then
    pcall(vim.api.nvim_set_current_win, dock.list_win)
  end
  return ok, err
end

local function install_autocmds(runtime)
  local generation = runtime.state.generation
  local buf = runtime.list_buf
  runtime.augroup = vim.api.nvim_create_augroup("HunkNotesBrowser" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = runtime.augroup,
    buffer = buf,
    callback = function()
      if runtime.state.detail_visible then
        local _, err = sync_detail(runtime)
        report(runtime, err)
      end
      local _, preview_err = sync_preview(runtime)
      report(runtime, preview_err)
      schedule_follow(runtime)
    end,
  })
  vim.api.nvim_create_autocmd("WinEnter", {
    group = runtime.augroup,
    callback = function()
      if runtime.state.lifecycle ~= "open" then
        return
      end
      -- Switching between two list windows changes the active selection without
      -- firing CursorMoved; the shared preview must follow the newly focused
      -- list. Compose panes and diff windows keep the current preview.
      local win = vim.api.nvim_get_current_win()
      local entered_list = false
      for _, pane in ipairs(all_panes(runtime)) do
        if pane.list_win == win and shows(win, runtime.list_buf) then
          entered_list = true
          break
        end
      end
      if not entered_list then
        return
      end
      if runtime.state.detail_visible then
        local _, detail_err = sync_detail(runtime)
        report(runtime, detail_err)
      end
      local _, preview_err = sync_preview(runtime)
      report(runtime, preview_err)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = runtime.augroup,
    buffer = buf,
    once = true,
    callback = function()
      if runtimes[runtime.key] ~= runtime
          or runtime.list_buf ~= buf
          or runtime.state.lifecycle ~= "open"
          or runtime.state.generation ~= generation then
        return
      end
      runtime.wiping_list = true
      local _, err = dispatch_runtime(runtime, { kind = "wipeout", generation = generation })
      runtime.wiping_list = false
      report(runtime, err)
    end,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    group = runtime.augroup,
    callback = function()
      if runtime.state.lifecycle ~= "open" then
        return
      end
      local resized = vim.v.event.windows or {}
      for _, win in ipairs(list_windows(runtime)) do
        if vim.tbl_contains(resized, win) and runtime.rendered_width ~= list_width(runtime) then
          local _, err = render_list(runtime, runtime.state)
          report(runtime, err)
          return
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = runtime.augroup,
    callback = function(event)
      local closed = tonumber(event.file)
      for review_tab, dock in pairs(runtime.docks or {}) do
        if dock.list_win == closed or dock.compose_win == closed then
          local session_generation = dock.session_generation
          vim.schedule(function()
            if runtimes[runtime.key] ~= runtime or runtime.state.lifecycle ~= "open"
                or runtime.docks[review_tab] ~= dock
                or (not draft_not_displayed(runtime)
                    and shows(dock.list_win, runtime.list_buf)
                    and window_shows_compose(runtime, dock.compose_win)) then
              return
            end
            if session_generation and not session.is_current(review_tab, session_generation) then
              return
            end
            local snapshot = diff.get_session(review_tab)
            if not snapshot or snapshot.kind ~= "diff" then
              return
            end
            local _, err = dispatch_runtime(runtime, {
              kind = "review_window_changed",
              review_tab = review_tab,
              session_generation = session_generation,
            })
            report(runtime, err)
          end)
          return
        end
      end
      if closed == runtime.compose_win then
        vim.schedule(function()
          recover_home_draft(runtime)
        end)
      end
    end,
  })
end

--- Open, focus, or reopen a project's browser. The initial projection comes from
--- store.for_project when notes is nil; only the load effect reads durable
--- storage. opts.load(project_key, callback) supports synchronous or deferred
--- adapters; callback receives (notes|nil, err|nil). opts.context is opaque
--- captured diff context retained for later compose/jump stages, never resolved
--- during render.
---@param scope table canonical scope value (project key plus review origin)
---@param notes table[]|nil cached notes
---@param opts table|nil ({ config, context, load, clear_project, notify, follow, now, defer, height, compose_width })
---@return table|nil snapshot
---@return string|nil error
function M.open(scope, notes, opts)
  opts = opts or {}
  local scope_err = validate_scope(scope)
  if scope_err then
    return failure(scope_err)
  end
  local key = scope_key(scope)
  local runtime = runtimes[key]
  local was_open = runtime and runtime.state.lifecycle == "open"
  local context = opts.context
  if context ~= nil and not was_open then
    context = note_actions.capture_context(context)
  end

  if notes == nil and not was_open then
    notes = store.for_project(key)
  end
  local result, err = M.transition(runtime and runtime.state or nil, {
    kind = "open",
    scope = scope,
    notes = notes or {},
  })
  if not result then
    return nil, err
  end

  if runtime then
    runtime.deps = make_deps(opts, runtime.deps)
    runtime.config = make_config(opts)
    if context ~= nil then
      runtime.context = copy(context)
    end
    runtime.height = opts.height or runtime.height
    runtime.compose_width = opts.compose_width or runtime.compose_width
  else
    runtime = {
      key = key,
      deps = make_deps(opts),
      config = make_config(opts),
      context = copy(context),
      height = opts.height or 15,
      compose_width = opts.compose_width or 40,
      load_seq = 0,
      follow_seq = 0,
      draft_seq = 0,
      suppress_leave_save = false,
      leave_close = false,
      draft_leaving = false,
      docks = {},
      disposed = false,
      ns = vim.api.nvim_create_namespace("HunkNotesBrowser" .. key),
    }
    runtimes[key] = runtime
  end

  if was_open then
    return apply_result(runtime, result)
  end

  runtime.state = result.state
  runtime.disposed = false
  local ok, create_err = pcall(function()
    local created, home_err = create_home(runtime)
    if not created then
      error(home_err or "browser home could not be created")
    end
    local rendered, render_err = render_list(runtime, result.state)
    if not rendered then
      error(render_err)
    end
    install_mappings(runtime)
    install_autocmds(runtime)
  end)
  if not ok then
    dispatch_runtime(runtime, { kind = "dispose" })
    return nil, tostring(create_err)
  end

  if #result.state.ordered_notes > 0 and valid_win(runtime.list_win) then
    pcall(vim.api.nvim_win_set_cursor, runtime.list_win, { 2, 0 })
  end
  return apply_result(runtime, result)
end

local function dock_owner(review_tab)
  for key, runtime in pairs(runtimes) do
    if dock_index(runtime.state, review_tab) then
      return key
    end
  end
  return nil
end

local function review_event(runtime, kind, review_tab, opts)
  opts = opts or {}
  local owner = dock_owner(review_tab)
  if kind ~= "review_window_changed" and owner and owner ~= runtime.key then
    return failure("review tab already has a dock for project: " .. tostring(owner))
  end
  local attachment = session.get(review_tab)
  return dispatch_runtime(runtime, {
    kind = kind,
    review_tab = review_tab,
    config = make_config(opts),
    context = opts.context,
    session_generation = opts.session_generation or (attachment and attachment.generation) or nil,
  })
end

--- Attach a review opened from the home browser. The runtime creates the dock
--- before closing home; explicit M.dock leaves home independently visible.
function M.review_opened(scope, review_tab, opts)
  local runtime = runtimes[scope_key(scope)]
  if not runtime then
    return failure("no browser for project: " .. tostring(scope_key(scope)))
  end
  return review_event(runtime, "review_opened", review_tab, opts)
end

function M.dock(scope, review_tab, opts)
  local runtime = runtimes[scope_key(scope)]
  if not runtime then
    return failure("no browser for project: " .. tostring(scope_key(scope)))
  end
  return review_event(runtime, "dock", review_tab, opts)
end

--- Revalidate only an existing dock; unrelated reviews are silent no-ops.
function M.revalidate(scope, review_tab, opts)
  local runtime = runtimes[scope_key(scope)]
  if not runtime or not dock_index(runtime.state, review_tab) then
    return snapshot(runtime)
  end
  return review_event(runtime, "review_window_changed", review_tab, opts)
end

--- Detach one review without disposing the scope browser or its draft.
function M.review_closed(scope, review_tab)
  local runtime = runtimes[scope_key(scope)]
  if not runtime or not dock_index(runtime.state, review_tab) then
    return snapshot(runtime)
  end
  return dispatch_runtime(runtime, {
    kind = "review_closed",
    review_tab = review_tab,
  })
end

--- A one-shot handoff descriptor when the current window belongs to a visible
--- home browser. Commands resolves its target scope before staging this value.
function M.current_handoff()
  local current = vim.api.nvim_get_current_win()
  local keys = {}
  for key in pairs(runtimes) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local runtime = runtimes[key]
    if runtime.state.lifecycle == "open" and runtime.state.home_visible
        and (current == runtime.list_win or current == runtime.compose_win or current == runtime.detail_win) then
      return { scope = copy(runtime.state.scope), generation = runtime.state.generation }
    end
  end
  return nil
end

--- Externally idempotent close. Pure close-on-closed remains an error, while
--- repeated UI cleanup returns the retained closed snapshot without effects.
---@param scope table|string
---@return table|nil snapshot
function M.close(scope)
  local key = scope_key(scope)
  local runtime = key and runtimes[key] or nil
  if not runtime then
    return nil
  end
  if runtime.state.lifecycle == "closed" then
    return snapshot(runtime)
  end
  return dispatch_runtime(runtime, { kind = "close" })
end

--- Dispose every browser and clear the registry (tests; no storage deletion).
function M.reset()
  local keys = {}
  for key in pairs(runtimes) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    M.close(key)
  end
  runtimes = {}
  keyhelp.close()
end

return M
