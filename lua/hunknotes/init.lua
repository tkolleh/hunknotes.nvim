--- hunknotes.nvim — file, line, and range notes for DiffBandit in Neovim.
---
--- Public entry point. Loading this module is quiet: no mappings, timers,
--- database access, or tab/window creation. `setup()` registers autocmds and is
--- idempotent (a repeated call does not duplicate them).

local M = {}

local config = require("hunknotes.config")
local diff = require("hunknotes.diff")
local highlights = require("hunknotes.highlights")
local hooks = require("hunknotes.hooks")

M.defaults = config.defaults

local function register_autocmds()
  local ev = diff.EVENTS()
  local augroup = vim.api.nvim_create_augroup("HunkNotes", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = augroup,
    pattern = ev.open,
    desc = "hunknotes: attach on session open",
    callback = function(args)
      hooks.on_session_open(args.data)
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = augroup,
    pattern = ev.file_changed,
    desc = "hunknotes: re-render on file change",
    callback = function(args)
      hooks.on_file_changed(args.data)
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = augroup,
    pattern = ev.queue_changed,
    desc = "hunknotes: re-render on file queue rebuild",
    callback = function(args)
      hooks.on_queue_changed(args.data)
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = augroup,
    pattern = ev.close,
    desc = "hunknotes: detach on session close",
    callback = function(args)
      hooks.on_session_close(args.data)
    end,
  })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = augroup,
    desc = "hunknotes: detach orphaned attachments",
    callback = function()
      hooks.on_tab_closed()
    end,
  })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = augroup,
    desc = "hunknotes: refresh highlight groups",
    callback = function()
      highlights.apply()
    end,
  })
end

--- Configure hunknotes. Idempotent: repeated calls do not duplicate autocmds.
---@param opts? table
---@return table M
function M.setup(opts)
  config.merge(opts)
  highlights.apply()
  register_autocmds()
  return M
end

return M
