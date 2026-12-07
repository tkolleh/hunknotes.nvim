--- hunknotes.marks — render note marks as extmarks on the diff panes.
---
--- A note's extmark goes on the pane its target names (left_buf or right_buf),
--- at that pane's own line, and only while that note's path is the file the
--- session is currently showing. Left and right render independently; no
--- alignment padding is added and buffer editability is never changed. File
--- notes have no line and are not rendered as a line mark.

local config = require("hunknotes.config")

local M = {}

local ns
local function namespace()
  if not ns then
    ns = vim.api.nvim_create_namespace("hunknotes")
  end
  return ns
end

-- tabpage -> { { bufnr, id }, ... }
local placed = {}

local function clear_tab(tabpage)
  for _, e in ipairs(placed[tabpage] or {}) do
    if vim.api.nvim_buf_is_valid(e.bufnr) then
      pcall(vim.api.nvim_buf_del_extmark, e.bufnr, namespace(), e.id)
    end
  end
  placed[tabpage] = {}
end

--- Refresh the marks for a tabpage from a snapshot and the scope's notes.
--- Only notes whose target path matches the currently shown file render.
---@param tabpage number
---@param snapshot table|nil ({ left_buf, right_buf, left_relpath, right_relpath })
---@param notes table[] notes for the scope
function M.refresh(tabpage, snapshot, notes)
  clear_tab(tabpage)
  if not snapshot then
    return
  end
  local left_path = snapshot.left_relpath or snapshot.left_path
  local right_path = snapshot.right_relpath or snapshot.right_path
  local list = {}
  for _, note in ipairs(notes or {}) do
    local t = note.target
    if t.kind == "line" or t.kind == "range" then
      local bufnr
      if t.side == "left" and t.path == left_path then
        bufnr = snapshot.left_buf
      elseif t.side == "right" and t.path == right_path then
        bufnr = snapshot.right_buf
      end
      if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
        local line = (t.kind == "line") and t.line or t.first
        if line and line >= 1 and line <= vim.api.nvim_buf_line_count(bufnr) then
          local cfg = config.get()
          local icon = cfg.mark or "📝"
          local id = vim.api.nvim_buf_set_extmark(bufnr, namespace(), line - 1, 0, {
            virt_text = { { icon, cfg.highlight } },
            virt_text_pos = "eol",
          })
          list[#list + 1] = { bufnr = bufnr, id = id }
        end
      end
    end
  end
  placed[tabpage] = list
end

--- Remove the marks for a tabpage.
---@param tabpage number
function M.clear(tabpage)
  clear_tab(tabpage)
end

--- Remove every mark (tests).
function M.reset()
  for tabpage in pairs(placed) do
    clear_tab(tabpage)
  end
end

--- The extmark namespace id (for tests).
---@return number
function M.namespace()
  return namespace()
end

return M
