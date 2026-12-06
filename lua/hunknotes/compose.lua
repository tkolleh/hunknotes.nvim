--- hunknotes.compose — thin Neovim adapter for a browser-owned draft.
---
--- The browser owns draft identity, target, and completion. This module only
--- translates buffer lines to/from a multiline body, installs :w/<Esc> actions,
--- and moves focus. Save/cancel behavior is injected to avoid a browser cycle.

local keyhelp = require("hunknotes.util.keyhelp")

local M = {}

local function valid_buf(buf)
  return buf ~= nil and vim.api.nvim_buf_is_valid(buf)
end

local function valid_win(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

--- Convert a multiline body to buffer lines without dropping trailing newlines.
---@param body string|nil
---@return string[]
function M.lines(body)
  return vim.split(body or "", "\n", { plain = true })
end

--- Read the complete multiline body from a compose buffer.
---@param buf number
---@return string|nil body
---@return string|nil error
function M.body(buf)
  if not valid_buf(buf) then
    return nil, "compose buffer is invalid"
  end
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function set_body(buf, body)
  if not valid_buf(buf) then
    return nil, "compose buffer is invalid"
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, M.lines(body))
  vim.api.nvim_set_option_value("modified", false, { buf = buf })
  return true
end

--- Enter insert mode in an existing compose split without changing its body.
---@param win number
---@return boolean|nil
---@return string|nil error
function M.focus_win(win)
  if not valid_win(win) then
    return nil, "compose window is not open"
  end
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  vim.cmd("startinsert")
  return true
end

--- Show a draft and enter insert mode in its existing compose split.
---@param buf number
---@param win number
---@param draft table ({ body = string })
---@return boolean|nil
---@return string|nil error
function M.focus(buf, win, draft)
  local ok, err = set_body(buf, draft and draft.body or "")
  if not ok then
    return nil, err
  end
  return M.focus_win(win)
end

--- Clear the compose buffer and restore normal-mode focus to the list.
---@param buf number
---@param list_win number
function M.restore(buf, list_win)
  vim.cmd("stopinsert")
  if valid_buf(buf) then
    set_body(buf, "")
  end
  if valid_win(list_win) then
    pcall(vim.api.nvim_set_current_win, list_win)
  end
end

--- Install compose-local actions. :w saves through BufWriteCmd; normal-mode
--- <Esc> cancels. on_save(body) returns a truthy snapshot or nil, err. A
--- BufLeave handler is installed only when on_leave is supplied; it is the
--- browser's save-on-leave seam and never runs for explicit close paths.
---@param opts table ({ buf, group, on_save, on_cancel, on_body, on_leave, report, list_win: number|fun():number, should_restore: fun():boolean })
function M.attach(opts)
  local buf = opts.buf
  local function report_later(err)
    vim.schedule(function()
      opts.report(err)
    end)
  end
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = opts.group,
    buffer = buf,
    desc = "HunkNotes: save the current draft",
    callback = function()
      local body, err = M.body(buf)
      if not body then
        report_later(err)
        return
      end
      local saved, save_err = opts.on_save(body)
      if saved then
        -- close_draft may have already deleted the draft buffer; a write
        -- callback must tolerate that and never resurrect it.
        if valid_buf(buf) then
          vim.api.nvim_set_option_value("modified", false, { buf = buf })
        end
        -- BufWriteCmd restores its invocation context after this callback;
        -- restore the list once :w has completely returned.
        vim.schedule(function()
          if valid_buf(buf) and (not opts.should_restore or opts.should_restore()) then
            local list_win = type(opts.list_win) == "function" and opts.list_win() or opts.list_win
            M.restore(buf, list_win)
          end
        end)
      else
        report_later(save_err or "could not save note")
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = opts.group,
    buffer = buf,
    callback = function()
      local body = M.body(buf)
      if body and opts.on_body then
        opts.on_body(body)
      end
    end,
  })
  if opts.on_leave then
    vim.api.nvim_create_autocmd("BufLeave", {
      group = opts.group,
      buffer = buf,
      desc = "HunkNotes: save or close the draft when leaving it",
      callback = function()
        opts.on_leave(buf)
      end,
    })
  end
  vim.keymap.set("n", "<Esc>", function()
    opts.on_cancel()
  end, keyhelp.opts(buf, "Compose", "Cancel the draft and restore the note list", {
    buffer = buf,
    nowait = true,
    noremap = true,
    silent = true,
  }))
end

return M
