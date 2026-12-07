--- hunknotes.util.keyhelp — live, buffer-local key help.
---
--- Mappings register their section through opts(). Help reads Neovim's actual
--- buffer-local mappings when opened, so remapped, disabled, and contextual
--- keys are shown accurately instead of being copied from a static defaults
--- table. Mutable module state is limited to Neovim UI bookkeeping.

local M = {}

M.PREFIX = "HunkNotes: "
M.SECTIONS = { "General", "Browser", "Compose" }

local section_rank = {}
for index, name in ipairs(M.SECTIONS) do
  section_rank[name] = index
end

local tags = {} -- buf -> desc -> { section, order }
local order_seq = 0
local cleanup_group
local help_ns = vim.api.nvim_create_namespace("HunkNotesKeyHelpWindow")
local open_help

local function ensure_cleanup()
  if cleanup_group then
    return
  end
  cleanup_group = vim.api.nvim_create_augroup("HunkNotesKeyHelp", { clear = true })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = cleanup_group,
    callback = function(args)
      tags[args.buf] = nil
      if open_help and open_help.source_buf == args.buf then
        M.close()
      end
    end,
  })
end

--- Extend mapping options with a HunkNotes description and help section.
---@param buf number|nil
---@param section string|nil
---@param desc string
---@param base table|nil
---@return table opts
function M.opts(buf, section, desc, base)
  local opts = vim.tbl_extend("force", {}, base or {})
  if desc and desc ~= "" then
    opts.desc = M.PREFIX .. desc
    if buf and buf ~= 0 then
      ensure_cleanup()
      tags[buf] = tags[buf] or {}
      if not tags[buf][desc] then
        order_seq = order_seq + 1
        tags[buf][desc] = { section = section or "General", order = order_seq }
      end
    end
  end
  return opts
end

local function display_lhs(lhs)
  return (lhs:gsub(" ", "<Space>"):gsub("<lt>", "<"))
end

--- Read the live normal-mode mappings for buf, grouped into help sections.
---@param buf number
---@return table[] sections
function M.sections(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return {}
  end

  local buf_tags = tags[buf] or {}
  local rows_by_desc = {}
  local rows = {}
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    local desc = map.desc
    if desc and desc:sub(1, #M.PREFIX) == M.PREFIX then
      desc = desc:sub(#M.PREFIX + 1)
      local row = rows_by_desc[desc]
      if row then
        row.keys[#row.keys + 1] = display_lhs(map.lhs)
      else
        local tag = buf_tags[desc] or {}
        row = {
          desc = desc,
          keys = { display_lhs(map.lhs) },
          section = tag.section or "General",
          order = tag.order or math.huge,
        }
        rows_by_desc[desc] = row
        rows[#rows + 1] = row
      end
    end
  end

  table.sort(rows, function(a, b)
    local a_rank = section_rank[a.section] or math.huge
    local b_rank = section_rank[b.section] or math.huge
    if a_rank ~= b_rank then
      return a_rank < b_rank
    end
    if a.section ~= b.section then
      return a.section < b.section
    end
    if a.order ~= b.order then
      return a.order < b.order
    end
    return a.desc < b.desc
  end)

  local sections = {}
  local current
  for _, row in ipairs(rows) do
    if not current or current.name ~= row.section then
      current = { name = row.section, rows = {} }
      sections[#sections + 1] = current
    end
    table.sort(row.keys)
    current.rows[#current.rows + 1] = {
      keys = table.concat(row.keys, ", "),
      desc = row.desc,
    }
  end
  return sections
end

--- Short right-aligned header hint, or nil when help is disabled.
---@param help_key string|nil
---@return string|nil
function M.hint(help_key)
  if not help_key or help_key == "" then
    return nil
  end
  return help_key .. " help"
end

--- Place virtual help text without adding a positional buffer row.
function M.place_hint(buf, ns, row, text, hl)
  if not (text and text ~= "" and buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  pcall(vim.api.nvim_buf_set_extmark, buf, ns, row or 0, 0, {
    virt_text = { { text, hl or "Comment" } },
    virt_text_pos = "right_align",
    hl_mode = "combine",
  })
end

local function build_lines(sections)
  local key_width = 0
  for _, section in ipairs(sections) do
    for _, row in ipairs(section.rows) do
      key_width = math.max(key_width, vim.fn.strdisplaywidth(row.keys))
    end
  end
  key_width = math.min(key_width, 24)

  local lines, marks = {}, {}
  for _, section in ipairs(sections) do
    if #lines > 0 then
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = " " .. section.name
    marks[#marks + 1] = {
      row = #lines - 1,
      col = 1,
      end_col = #lines[#lines],
      hl = "HunkNotesHelpSection",
    }
    for _, row in ipairs(section.rows) do
      local padding = string.rep(" ", math.max(1, key_width - vim.fn.strdisplaywidth(row.keys) + 2))
      lines[#lines + 1] = "   " .. row.keys .. padding .. row.desc .. " "
      marks[#marks + 1] = {
        row = #lines - 1,
        col = 3,
        end_col = 3 + #row.keys,
        hl = "HunkNotesHelpKey",
      }
    end
  end
  if #sections == 0 then
    lines[#lines + 1] = " No HunkNotes keys in this window."
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = " q or <Esc> closes this window."
  marks[#marks + 1] = {
    row = #lines - 1,
    col = 0,
    end_col = #lines[#lines],
    hl = "HunkNotesHelpFooter",
  }
  return lines, marks
end

--- Apply the help window's local styling. Styling is best-effort: a failed
--- option must not turn an opened window into an error.
---@param win number
local function style_window(win)
  local options = {
    cursorline = true,
    wrap = false,
    statuscolumn = "",
    signcolumn = "no",
    foldcolumn = "0",
    winhighlight = "Normal:HunkNotesHelpNormal,FloatBorder:HunkNotesHelpBorder,"
      .. "FloatTitle:HunkNotesHelpTitle,CursorLine:HunkNotesBrowserCursorLine",
  }
  for name, value in pairs(options) do
    pcall(vim.api.nvim_set_option_value, name, value, { scope = "local", win = win })
  end
end

--- Close the currently open help window, if any.
function M.close()
  local help = open_help
  open_help = nil
  if help and help.win and vim.api.nvim_win_is_valid(help.win) then
    pcall(vim.api.nvim_win_close, help.win, true)
  end
end

--- Close help only when it was opened from buf.
---@param buf number
function M.close_for(buf)
  if open_help and open_help.source_buf == buf then
    M.close()
  end
end

--- Open live help for buf (default: current buffer).
---@param buf number|nil
---@param opts table|nil ({ title, help_key })
---@return number|nil window
function M.open(buf, opts)
  opts = opts or {}
  buf = buf or vim.api.nvim_get_current_buf()
  if open_help and open_help.win and vim.api.nvim_win_is_valid(open_help.win) then
    M.close()
    return nil
  end

  local lines, marks = build_lines(M.sections(buf))
  local width = 0
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line))
  end
  width = math.max(30, math.min(width + 1, vim.o.columns - 4))
  local height = math.max(1, math.min(#lines, vim.o.lines - 4))

  local help_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(help_buf, 0, -1, false, lines)
  for _, mark in ipairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, help_buf, help_ns, mark.row, mark.col, {
      end_col = mark.end_col,
      hl_group = mark.hl,
    })
  end
  for name, value in pairs({ modifiable = false, bufhidden = "wipe", filetype = "hunknotes-help" }) do
    pcall(vim.api.nvim_set_option_value, name, value, { buf = help_buf })
  end

  local win_opts = {
    relative = "editor",
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    style = "minimal",
    title = " HunkNotes keys" .. (opts.title and (": " .. opts.title) or "") .. " ",
    title_pos = "center",
    zindex = 250,
  }
  -- Native 'winborder' already applies when it is non-empty; only fall back to
  -- an explicit rounded border for the empty (opt-out) value.
  if vim.o.winborder == "" then
    win_opts.border = "rounded"
  end
  local ok, win = pcall(vim.api.nvim_open_win, help_buf, true, win_opts)
  if not ok then
    pcall(vim.api.nvim_buf_delete, help_buf, { force = true })
    return nil, win
  end

  style_window(win)
  local help = { win = win, buf = help_buf, source_buf = buf }
  open_help = help
  local map_opts = { buffer = help_buf, nowait = true, noremap = true, silent = true }
  for _, lhs in ipairs({ "q", "<Esc>", opts.help_key }) do
    if lhs and lhs ~= "" then
      vim.keymap.set("n", lhs, M.close, map_opts)
    end
  end
  vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, {
    buffer = help_buf,
    once = true,
    callback = function()
      vim.schedule(function()
        if open_help == help then
          M.close()
        end
      end)
    end,
  })
  return win
end

--- True while the help window is valid.
function M.is_open()
  return open_help ~= nil and open_help.win ~= nil and vim.api.nvim_win_is_valid(open_help.win)
end

return M
