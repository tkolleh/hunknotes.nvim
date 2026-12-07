--- hunknotes.commands — user command handlers.
---
--- Commands and keymaps call the same actions (hunknotes.notes and the
--- compose pane); this module only owns command routing and error reporting.

local browser = require("hunknotes.browser")
local diff = require("hunknotes.diff")
local duckdb = require("hunknotes.duckdb")
local marks = require("hunknotes.marks")
local notes = require("hunknotes.notes")
local session = require("hunknotes.session")
local store = require("hunknotes.store")
local scope_mod = require("hunknotes.scope")

local M = {}

local open_scoped

local function current_tab()
  return vim.api.nvim_get_current_tabpage()
end

--- Resolve and stage the worktree scope before opening through the engine.
function M.open()
  open_scoped(function(root)
    return scope_mod.resolve(root)
  end, function()
    return diff.open_worktree()
  end)
end

--- Open/focus the scope browser. Inside a review this creates or focuses its
--- dock; outside a review it opens the independent home browser. Bare
--- :HunkNotes uses this entry point; :HunkNotes open remains the review opener.
function M.browser()
  local tab = current_tab()
  local attachment = session.get(tab)
  if not attachment or not attachment.scope then
    local root, root_err = scope_mod.git_root(vim.fn.getcwd())
    if not root then
      vim.notify("hunknotes: " .. (root_err or "not a git repository"), vim.log.levels.ERROR)
      return
    end
    local scope, scope_err = scope_mod.resolve(root)
    if not scope then
      vim.notify("hunknotes: " .. (scope_err or "could not resolve note scope"), vim.log.levels.ERROR)
      return
    end
    local opened, err = browser.open(scope)
    if not opened then
      vim.notify("hunknotes: " .. tostring(err), vim.log.levels.ERROR)
    end
    return opened
  end

  local scope = attachment.scope
  local previous = browser.snapshot(scope)
  local had_home = previous and previous.state.home_visible or false
  local opened, err = browser.open(scope, nil, {
    context = {
      tabpage = tab,
      engine_session_id = attachment.engine_session_id,
    },
  })
  if not opened then
    vim.notify("hunknotes: " .. tostring(err), vim.log.levels.ERROR)
    return
  end
  for _, dock in ipairs(opened.state.docks or {}) do
    if dock.review_tab == tab then
      return opened
    end
  end

  local result, dock_err
  if had_home then
    result, dock_err = browser.dock(scope, tab)
  else
    -- browser.open created the initial home; transfer that new presence rather
    -- than leaving a second copy behind in the review tab.
    result, dock_err = browser.review_opened(scope, tab)
  end
  if not result then
    vim.notify("hunknotes: " .. tostring(dock_err), vim.log.levels.ERROR)
  end
  return result
end

--- Report DuckDB executable/query health without opening a scope database.
function M.diagnostics()
  local report, err = duckdb.diagnostics()
  if not report then
    vim.notify("hunknotes: " .. (err or "DuckDB diagnostics failed"), vim.log.levels.ERROR)
    return
  end
  vim.notify("hunknotes: " .. report.version .. "; health query OK", vim.log.levels.INFO)
end

--- Resolve the active diff pane's target and open it in the project browser's
--- compose pane. The target is resolved before the browser can change focus;
--- a non-diff buffer or unattached tab is reported without opening a browser.
---@param opts table ({ range?: { first, last }, file?: boolean })
local function compose_from_diff(opts)
  opts = opts or {}
  local tab = current_tab()
  local att = session.get(tab)
  if not att or not att.scope then
    vim.notify("hunknotes: no hunknotes attachment", vim.log.levels.ERROR)
    return
  end
  local active = diff.get_session(tab)
  if not active then
    vim.notify("hunknotes: no active DiffBandit session", vim.log.levels.ERROR)
    return
  end
  if active.kind ~= "diff" then
    vim.notify("hunknotes: active DiffBandit session is not a diff review", vim.log.levels.ERROR)
    return
  end
  if active.id ~= att.engine_session_id then
    vim.notify("hunknotes: captured DiffBandit session is no longer active", vim.log.levels.ERROR)
    return
  end
  local resolved, err = notes.resolve(tab, opts.range, opts.file)
  if not resolved then
    vim.notify("hunknotes: " .. (err or "could not resolve diff target"), vim.log.levels.ERROR)
    return
  end
  local source_buf = vim.api.nvim_get_current_buf()
  local snapshot, compose_err = browser.compose_from_diff(att.scope, tab, resolved, {
    context = {
      tabpage = tab,
      engine_session_id = att.engine_session_id,
      bufnr = source_buf,
    },
    session_generation = att.generation,
  })
  if not snapshot then
    vim.notify("hunknotes: " .. tostring(compose_err), vim.log.levels.ERROR)
  end
end

--- Add a line note, or a range note when `range` is given.
---@param range table|nil ({ first, last })
function M.add(range)
  compose_from_diff({ range = range })
end

--- Add a file note.
function M.file()
  compose_from_diff({ file = true })
end

--- Clear (reset) the current project's notes after confirmation. Default No.
--- The clear is project-wide: it deletes every note of the project across
--- every branch and commit. Visible notes and marks change only after the
--- durable reset succeeds.
function M.clear()
  local att = session.get(current_tab())
  if not att then
    vim.notify("hunknotes: no active review", vim.log.levels.ERROR)
    return
  end
  local label = att.scope_label or att.storage_scope
  local choice = vim.fn.confirm(
    ("Clear ALL hunknotes for %s? This deletes every note of the project across every branch and commit."):format(label),
    "&No\n&Yes", 1)
  if choice ~= 2 then
    return
  end
  local current = browser.snapshot(att.scope)
  local ok, err
  if current and current.state.lifecycle == "open" then
    -- The browser transition performs the sole durable reset and publishes the
    -- empty projection; scope_reset is only its completion notification. The
    -- browser refreshes marks after the durable reset.
    ok, err = browser.dispatch(att.scope, {
      kind = "clear_confirmed",
      generation = current.state.generation,
    })
  else
    ok, err = store.clear_project(att.storage_scope)
    if ok then
      -- No browser holds a projection, but diff panes still render marks from
      -- the cache: refresh every attached tab of the project after success.
      for _, tabpage in ipairs(session.attached_tabs()) do
        local tab_att = session.get(tabpage)
        if tab_att and tab_att.storage_scope == att.storage_scope then
          marks.refresh(tabpage, diff.get_session(tabpage), store.for_project(att.storage_scope))
        end
      end
    end
  end
  if not ok then
    vim.notify("hunknotes: " .. (err or "clear failed"), vim.log.levels.ERROR)
  end
end

--- Export the current scope's notes as Markdown to the clipboard.
function M.export()
  local markdown, err = notes.export_markdown(current_tab())
  if not markdown then
    vim.notify("hunknotes: " .. (err or "export failed"), vim.log.levels.ERROR)
    return
  end
  if vim.fn.has("clipboard") == 0 then
    vim.notify("hunknotes: clipboard not available", vim.log.levels.ERROR)
    return
  end
  vim.fn.setreg("+", markdown)
  vim.notify("hunknotes: exported to clipboard", vim.log.levels.INFO)
end

--- Close the review (the DiffBandit session) without deleting notes.
function M.close()
  local ok = diff.close()
  if not ok then
    vim.notify("hunknotes: no active review", vim.log.levels.ERROR)
  end
end

--- Shared review opener: resolve and stage the complete scope before opening so
--- SessionOpen captures the same identity as the requested review.
---@param resolve_scope fun(root: string): table|nil, string|nil
---@param open_review fun(): table|nil, string|nil
open_scoped = function(resolve_scope, open_review)
  if not diff.available() then
    vim.notify("hunknotes: DiffBandit is not installed", vim.log.levels.ERROR)
    return
  end
  local root, rerr = scope_mod.git_root(vim.fn.getcwd())
  if not root then
    vim.notify("hunknotes: " .. (rerr or "not a git repository"), vim.log.levels.ERROR)
    return
  end
  local scope, serr = resolve_scope(root)
  if not scope then
    vim.notify("hunknotes: " .. (serr or "invalid revision"), vim.log.levels.ERROR)
    return
  end
  local handoff = browser.current_handoff()
  local scope_key = scope.identity or scope.key
  local handoff_key = handoff and handoff.scope and (handoff.scope.identity or handoff.scope.key) or nil
  if handoff and handoff_key == scope_key then
    handoff.scope = vim.deepcopy(scope)
    session.set_pending_handoff(handoff)
  else
    handoff = nil
  end

  session.set_pending_scope(scope)
  local _, err = open_review()
  if handoff then
    -- Matching SessionOpen consumes it; failure or a mismatched open must not
    -- leave a token that can redirect a later review.
    session.clear_pending_handoff(handoff)
  end
  if err then
    session.take_pending_scope() -- clear the staged scope if no session opened
    vim.notify("hunknotes: " .. tostring(err), vim.log.levels.ERROR)
  end
end

--- Open a single-commit review (rev vs its parent).
---@param rev string
function M.commit(rev)
  open_scoped(function(root) return scope_mod.for_commit(root, rev) end,
    function() return diff.open_commit(rev) end)
end

--- Open a direct (tip-to-tip) range review.
---@param base string
---@param tip string
function M.range(base, tip)
  open_scoped(function(root) return scope_mod.for_range(root, base, tip) end,
    function() return diff.open_range(base, tip) end)
end

--- Open a merge-base range review (fork-point to tip).
---@param base string
---@param tip string
function M.merge_base(base, tip)
  open_scoped(function(root) return scope_mod.for_merge_base(root, base, tip) end,
    function() return diff.open_merge_base(base, tip) end)
end

return M
