--- hunknotes.hooks — engine event handlers (attach / refresh / detach).

local browser = require("hunknotes.browser")
local diff = require("hunknotes.diff")
local session = require("hunknotes.session")
local store = require("hunknotes.store")
local marks = require("hunknotes.marks")
local keymaps = require("hunknotes.keymaps")
local config = require("hunknotes.config")
local commands = require("hunknotes.commands")
local scope_mod = require("hunknotes.scope")

local M = {}

--- Build the buffer-local mapping specs for a diff session. The right-hand
--- sides call the same command handlers as the `:HunkNotes` commands.
---@return table[]
local function keymap_specs()
  local k = config.get().keymaps
  return {
    {
      mode = "n",
      lhs = k.add,
      desc = "HunkNotes: add note",
      rhs = function()
        commands.add(nil)
      end,
    },
    {
      mode = "v",
      lhs = k.add,
      desc = "HunkNotes: add range note",
      rhs = function()
        -- The visual marks are not set yet while the mapping runs; capture the
        -- selection directly, then leave visual mode before prompting.
        local first, last = vim.fn.line("v"), vim.fn.line(".")
        vim.cmd("normal! "
          .. vim.api.nvim_replace_termcodes("<Esc>", true, false, true))
        commands.add({
          first = math.min(first, last),
          last = math.max(first, last),
        })
      end,
    },
    {
      mode = "n",
      lhs = k.file,
      desc = "HunkNotes: add file note",
      rhs = function()
        commands.file()
      end,
    },
  }
end

local function refresh(tabpage, snapshot)
  local att = session.get(tabpage)
  if not att then
    return
  end
  marks.refresh(tabpage, snapshot, store.for_project(att.storage_scope))
end

local function detach(tabpage)
  local attachment = session.get(tabpage)
  if attachment and attachment.scope then
    local _, err = browser.review_closed(attachment.scope, tabpage)
    if err then
      vim.notify("hunknotes: " .. tostring(err), vim.log.levels.ERROR)
    end
  end
  keymaps.clear(tabpage)
  marks.clear(tabpage)
  session.detach(tabpage)
end

--- Attach to a freshly opened session (kind "diff" only): resolve the scope,
--- load persisted notes, set up mappings, and render.
---@param snapshot table engine snapshot
function M.on_session_open(snapshot)
  if not snapshot or snapshot.kind ~= "diff" then
    return
  end
  local tabpage = snapshot.tabpage
  -- Command openers stage the scope before opening; reviews opened directly
  -- through DiffBandit resolve the worktree scope from the engine snapshot.
  local scope = session.take_pending_scope()
  if scope == nil then
    if not snapshot.git_root then
      vim.notify("hunknotes: not a git repository", vim.log.levels.ERROR)
      return
    end
    local err
    scope, err = scope_mod.resolve(snapshot.git_root)
    if scope == nil then
      vim.notify("hunknotes: " .. (err or "failed to resolve note scope"), vim.log.levels.ERROR)
      return
    end
  end
  local previous = session.get(tabpage)
  if previous and previous.engine_session_id ~= snapshot.id and previous.scope then
    browser.review_closed(previous.scope, tabpage)
  end
  session.capture(tabpage, snapshot, scope)
  local att = session.get(tabpage)
  local loaded, lerr = store.load(att.storage_scope)
  if loaded == nil then
    vim.notify("hunknotes: " .. (lerr or "failed to load notes"), vim.log.levels.ERROR)
  end
  keymaps.setup(tabpage, snapshot, keymap_specs())
  refresh(tabpage, snapshot)

  local handoff = session.get_pending_handoff()
  local handoff_key = handoff and handoff.scope and (handoff.scope.identity or handoff.scope.key) or nil
  local current = handoff_key == att.storage_scope and browser.snapshot(scope) or nil
  if current and current.state.generation == handoff.generation then
    -- The dock must exist before home closes. A matching failed attempt is
    -- consumed; unrelated scopes and stale generations cannot consume it.
    local docked, dock_err = browser.review_opened(scope, tabpage, {
      session_generation = att.generation,
      context = {
        tabpage = tabpage,
        engine_session_id = att.engine_session_id,
        bufnr = snapshot.right_buf or snapshot.left_buf,
      },
    })
    session.take_pending_handoff()
    if not docked then
      vim.notify("hunknotes: " .. tostring(dock_err), vim.log.levels.ERROR)
    end
  end
end

--- Re-read the session's buffers and re-render marks + keymaps.
---@param data table ({ tabpage, ... })
local function rerender(data)
  if not data then
    return
  end
  local attachment = session.get(data.tabpage)
  if not attachment or (data.id and attachment.engine_session_id ~= data.id) then
    return
  end
  local snapshot = diff.get_session(data.tabpage)
  if not snapshot or snapshot.kind ~= "diff"
      or snapshot.id ~= attachment.engine_session_id then
    return
  end
  keymaps.setup(data.tabpage, snapshot, keymap_specs())
  refresh(data.tabpage, snapshot)
  if attachment.scope then
    local _, err = browser.revalidate(attachment.scope, data.tabpage, {
      session_generation = attachment.generation,
    })
    if err then
      vim.notify("hunknotes: " .. tostring(err), vim.log.levels.ERROR)
    end
  end
end

--- Engine: the active file changed. Fires with path = nil when the queue
--- empties; same-entry reloads do NOT fire it (precise file events).
---@param data table ({ tabpage, ... })
function M.on_file_changed(data)
  rerender(data)
end

--- Engine: the file queue was rebuilt (stage/unstage/undo). When the active
--- file is unchanged, FileChanged does not fire and this is the only signal
--- to re-render. Safe to run right after on_file_changed: the engine emits
--- FileChanged before QueueChanged, and the refresh is idempotent.
---@param data table ({ tabpage, ... })
function M.on_queue_changed(data)
  rerender(data)
end

--- Detach when the engine closes the session.
---@param data table ({ tabpage, ... })
function M.on_session_close(data)
  if not data then
    return
  end
  local attachment = session.get(data.tabpage)
  if attachment and data.id and attachment.engine_session_id ~= data.id then
    return
  end
  detach(data.tabpage)
end

--- Fallback for tab close: detach any attachment whose tab no longer exists.
function M.on_tab_closed()
  for _, tabpage in ipairs(session.attached_tabs()) do
    if not vim.api.nvim_tabpage_is_valid(tabpage) then
      detach(tabpage)
    end
  end
end

return M
