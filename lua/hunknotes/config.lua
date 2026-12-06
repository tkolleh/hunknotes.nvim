--- hunknotes.config — defaults and configuration.
---
--- Provisional keymaps: the exact default keymaps are a deferred decision
--- (project plan §7). They avoid DiffBandit's own keys (q, g?, gf, C, gzp, gzg,
--- J, K, p, R, a, t, cc, <<, etc.).

local M = {}

M.defaults = {
  keymaps = {
    add = "<leader>da", -- add a line note (or a range note in visual mode)
    file = "<leader>df", -- add a file note
  },
  highlight = "HunkNotesMark",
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
