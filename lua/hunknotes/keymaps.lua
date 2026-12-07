--- hunknotes.keymaps — buffer-local mappings for a diff session, with
--- save/restore of displaced mappings so detach leaves no trace.

local M = {}

-- tabpage -> { { bufnr, mode, lhs, expanded_lhs, displaced } }
local state = {}

--- Look up a buffer-local mapping for `lhs` in `mode` via maparg, with the
--- buffer made current so buffer-local maps are found. Handles `<leader>` and
--- `<localleader>` expansion (maparg expands both at lookup time). Returns the
--- maparg dict, or nil when absent.
---@param bufnr number
---@param mode string
---@param lhs string
---@return table|nil
local function buf_map(bufnr, mode, lhs)
  local m = vim.api.nvim_buf_call(bufnr, function()
    return vim.fn.maparg(lhs, mode, false, true)
  end)
  if m.lhs == nil then
    return nil
  end
  return m
end

--- Set up mappings for a tabpage on the snapshot's content buffers.
--- `specs` is a list of { mode, lhs, rhs, desc }.
---@param tabpage number
---@param snapshot table ({ left_buf, right_buf })
---@param specs table[]
function M.setup(tabpage, snapshot, specs)
  M.clear(tabpage)
  local recs = {}
  for _, bufnr in ipairs({ (snapshot or {}).left_buf, (snapshot or {}).right_buf }) do
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      for _, spec in ipairs(specs or {}) do
        local displaced = buf_map(bufnr, spec.mode, spec.lhs)
        vim.keymap.set(spec.mode, spec.lhs, spec.rhs, {
          buffer = bufnr,
          desc = spec.desc,
          nowait = true,
        })
        -- Record the literal lhs after expansion: <localleader> must not be
        -- re-expanded at deletion time if maplocalleader changed meanwhile.
        local installed = buf_map(bufnr, spec.mode, spec.lhs)
        recs[#recs + 1] = {
          bufnr = bufnr,
          mode = spec.mode,
          lhs = spec.lhs,
          expanded_lhs = installed and installed.lhs or spec.lhs,
          displaced = displaced,
        }
      end
    end
  end
  state[tabpage] = recs
end

--- Remove our mappings and restore displaced ones for a tabpage.
---@param tabpage number
function M.clear(tabpage)
  local recs = state[tabpage]
  if not recs then
    return
  end
  for _, rec in ipairs(recs) do
    if vim.api.nvim_buf_is_valid(rec.bufnr) then
      pcall(vim.keymap.del, rec.mode, rec.expanded_lhs or rec.lhs, { buffer = rec.bufnr })
      local d = rec.displaced
      if d then
        if d.callback ~= nil then
          pcall(vim.keymap.set, d.mode, d.lhs, d.callback, { buffer = rec.bufnr, desc = d.desc })
        else
          pcall(vim.api.nvim_buf_set_keymap, rec.bufnr, d.mode, d.lhs, d.rhs or "",
            { noremap = d.noremap == 1 })
        end
      end
    end
  end
  state[tabpage] = nil
end

--- Remove every mapping (tests).
function M.reset()
  for tabpage in pairs(state) do
    M.clear(tabpage)
  end
end

return M
