--- hunknotes.config — defaults and configuration.
---
--- Diff-pane keymaps use the <localleader>h namespace. "h" is the plugin's
--- initial. A d tail collides when maplocalleader matches mapleader (a common
--- setup): <leader>d* is busy with debuggers/DAP, diff viewers, todo lists,
--- and more. The expanded prefix key itself must not be one DiffBandit maps
--- buffer-locally with nowait in its panes: a bare press of such a key fires
--- DiffBandit's action and eats the ha/hf tail. The fatal single-key pane maps
--- are <Space>, q, u, C, and L (log-docked reviews); <Space> is the one that
--- bites in practice, because mapleader=" " setups often set
--- maplocalleader=" " too. leader and localleader need NOT differ — only the
--- expanded prefix key matters (both "\" and "," are safe).
--- <localleader> expands at map DEFINITION time, so set maplocalleader
--- before a review opens.

local M = {}

M.defaults = {
  keymaps = {
    add = "<localleader>ha", -- add a line note (or a range note in visual mode)
    file = "<localleader>hf", -- add a file note
  },
  highlight = "HunkNotesMark",
  mark = "📝",
  browser = {
    -- Dock reviews and follow only the actual focused dock list by default.
    dock = true,
    follow = true,
    follow_debounce_ms = 150,
    preview = true,
    keys = {
      close = "q",
      reload = "R",
      help = "g?",
      add = "i",
      edit = "e",
      delete = "d",
      jump = "<CR>",
      resolve = "<Space>",
      detail = "p",
    },
  },
}

local current = vim.deepcopy(M.defaults)

--- Merge user options over the defaults and record the effective config.
---@param opts? table
---@return table effective config
function M.merge(opts)
  current = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return current
end

--- The effective config (defaults until merge() is called).
---@return table
function M.get()
  return current
end

return M
