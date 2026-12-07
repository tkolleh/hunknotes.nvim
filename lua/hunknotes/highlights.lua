--- hunknotes.highlights — derive the plugin's highlight groups from the theme.
---
--- The module is quiet: requiring it builds pure functions only. Reading the
--- active colorscheme (`snapshot`) and writing groups (`apply`) happen behind
--- setup() and the ColorScheme autocmd.
---
--- Every colour is derived from the live colorscheme so hunknotes blends into
--- whatever theme the user runs. Derived colours are intentionally quiet:
--- faint surface tints, muted secondary text, and one accent from Identifier.
--- Groups are first written with `default = true`, so a user's own definition
--- (or a colorscheme's) wins over the derived one; later refreshes overwrite
--- only groups that still match hunknotes' previous write.

local M = {}

--- Convert a colour to an {r, g, b} triple.
---@param color? number|string packed 24-bit number or "#rrggbb"
---@return integer|nil r
---@return integer|nil g
---@return integer|nil b
function M.color_to_rgb(color)
  if type(color) == "number" then
    return math.floor(color / 65536) % 256, math.floor(color / 256) % 256, color % 256
  end
  if type(color) == "string" and color:match("^#%x%x%x%x%x%x$") then
    return tonumber(color:sub(2, 3), 16), tonumber(color:sub(4, 5), 16), tonumber(color:sub(6, 7), 16)
  end
  return nil
end

--- Convert a colour to a packed 24-bit number.
---@param color? number|string
---@return integer|nil
local function color_to_number(color)
  if type(color) == "number" then
    return color
  end
  local r, g, b = M.color_to_rgb(color)
  if not r then
    return nil
  end
  return (r * 65536) + (g * 256) + b
end

--- Blend `base` toward `target`. The amount is clamped to [0, 1]: 0 returns
--- the base and 1 the target. Components round to the nearest integer.
---@param base number|string
---@param target number|string
---@param amount? number
---@return integer packed 24-bit colour
function M.blend_color(base, target, amount)
  local br, bg, bb = M.color_to_rgb(base)
  local tr, tg, tb = M.color_to_rgb(target)
  if not br or not tr then
    -- Preserve whichever side is a real colour rather than emitting a string.
    return color_to_number(base) or color_to_number(target) or 0
  end
  amount = math.max(0, math.min(1, tonumber(amount) or 0))
  local function mix(a, b)
    return math.floor(a + ((b - a) * amount) + 0.5)
  end
  return (mix(br, tr) * 65536) + (mix(bg, tg) * 256) + mix(bb, tb)
end

--- Normalized Euclidean RGB distance in [0, 1]: 0 identical, 1 black-vs-white.
--- Uses DiffBandit's normalized Euclidean formula so the contrast math is
--- consistent; the threshold and reference surface are hunknotes-specific.
---@param a? number|string
---@param b? number|string
---@return number
function M.color_delta(a, b)
  local ar, ag, ab = M.color_to_rgb(a)
  local br, bg, bb = M.color_to_rgb(b)
  if not ar or not br then
    return 1
  end
  local dr = (ar - br) / 255
  local dg = (ag - bg) / 255
  local db = (ab - bb) / 255
  return math.sqrt((dr * dr) + (dg * dg) + (db * db)) / math.sqrt(3)
end

--- Normalize a highlight colour: absent and the explicit "NONE" sentinel both
--- mean "leave this attribute to the terminal".
---@param value any
---@return integer|nil
local function normalize_color(value)
  if value == nil or value == "NONE" then
    return nil
  end
  return color_to_number(value)
end

-- Only the attributes the derivation reads. Keeping the snapshot to these
-- fields makes its shape explicit and lets derive() be tested without an
-- editor.
local SNAPSHOT_GROUPS = {
  { key = "normal", group = "Normal", fields = { "fg", "bg" } },
  { key = "line_nr", group = "LineNr", fields = { "fg" } },
  { key = "cursor_line", group = "CursorLine", fields = { "bg" } },
  { key = "identifier", group = "Identifier", fields = { "fg" } },
  { key = "comment", group = "Comment", fields = { "fg" } },
  { key = "mode_msg", group = "ModeMsg", fields = { "fg" } },
  { key = "warning_msg", group = "WarningMsg", fields = { "fg" } },
}

--- Read the colorscheme attributes the derivation depends on.
---
--- This is the module's only read edge. A missing group or a failed lookup
--- yields an empty entry rather than an error, so a minimal headless theme
--- still produces valid groups.
---@return table snapshot
function M.snapshot()
  local out = {}
  for _, spec in ipairs(SNAPSHOT_GROUPS) do
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = spec.group, link = false })
    if not ok or type(hl) ~= "table" then
      hl = {}
    end
    local entry = {}
    for _, field in ipairs(spec.fields) do
      entry[field] = normalize_color(hl[field])
    end
    out[spec.key] = entry
  end
  return out
end

--- Build highlight options, omitting absent colours. nvim_set_hl rejects nil
--- values, so a missing theme colour must drop its key entirely.
---@param attributes table non-colour attributes
---@param fg? integer|string
---@param bg? integer|string
---@return table
local function paint(attributes, fg, bg)
  local out = {}
  for key, value in pairs(attributes) do
    out[key] = value
  end
  if fg ~= nil then
    out.fg = fg
  end
  if bg ~= nil then
    out.bg = bg
  end
  return out
end

--- Derive every hunknotes group from a colorscheme snapshot.
---
--- Pure: reads no editor state and returns a fresh group -> options table
--- (without `default`, which apply() adds). The snapshot may be sparse and any
--- colour may be nil or "NONE"; the snapshot shape is:
---
---   { normal = {fg,bg}, line_nr = {fg}, cursor_line = {bg},
---     identifier = {fg}, comment = {fg}, mode_msg = {fg},
---     warning_msg = {fg} }
---
---@param snapshot? table
---@return table<string, table> groups
function M.derive(snapshot)
  local s = snapshot or {}
  local normal = s.normal or {}
  local line_nr = s.line_nr or {}
  local cursor_line = s.cursor_line or {}
  local identifier = s.identifier or {}
  local comment = s.comment or {}
  local mode_msg = s.mode_msg or {}
  local warning_msg = s.warning_msg or {}

  local normal_fg = normalize_color(normal.fg)
  local normal_bg = normalize_color(normal.bg)

  -- The neutral used for every grey-ish wash: the gutter colour reads as
  -- secondary against both dark and light pages; fall back to Normal's fg and
  -- finally to a mid grey.
  local neutral_fg = normalize_color(line_nr.fg) or normal_fg or 0x808080

  -- Surface: a faint 8% wash of the neutral over the page background. The
  -- browser's rows, headers, and winbars sit on it so they read as one panel.
  -- A transparent Normal has no page colour, so the surface stays transparent
  -- too and dependent groups fall back to colorscheme links.
  local surface_bg = normal_bg == nil and "NONE" or M.blend_color(normal_bg, neutral_fg, 0.08)

  -- Cursor line: adopt the theme's CursorLine background only when it is
  -- visibly distinct from the surface (delta >= 0.04). Otherwise nudge the
  -- surface 12% toward Normal's foreground so the cursor row still reads.
  -- With no foreground reference there is no safe tint, so link the real
  -- CursorLine group.
  local cursorline
  if surface_bg == "NONE" then
    cursorline = { link = "CursorLine" }
  else
    local cursor_bg = normalize_color(cursor_line.bg)
    if cursor_bg ~= nil and M.color_delta(cursor_bg, surface_bg) >= 0.04 then
      cursorline = { bg = cursor_bg }
    elseif normal_fg ~= nil then
      cursorline = { bg = M.blend_color(surface_bg, normal_fg, 0.12) }
    else
      cursorline = { link = "CursorLine" }
    end
  end

  -- Separator: a 28% neutral stroke over the surface, quieter than
  -- WinSeparator on most themes but still readable between panes.
  local separator
  if surface_bg == "NONE" then
    separator = { link = "WinSeparator" }
  else
    separator = { fg = M.blend_color(surface_bg, neutral_fg, 0.28), bg = surface_bg }
  end

  -- Accent: identifiers (the theme's "named thing" colour). Draft: the
  -- mode-message colour (the "inserting" cue), then warning, then accent.
  local accent_fg = normalize_color(identifier.fg) or normal_fg
  local draft_fg = normalize_color(mode_msg.fg) or normalize_color(warning_msg.fg) or accent_fg
  local muted_fg = normalize_color(comment.fg)

  return {
    HunkNotesMark = { link = "DiagnosticInfo" },

    -- Resolved notes stay in place but recede: struck through and dimmed,
    -- with no colours of their own so the underlying diff tint shows through.
    HunkNotesResolved = { strikethrough = true, dim = true },

    HunkNotesBrowserNormal = paint({}, normal_fg, surface_bg),
    HunkNotesBrowserCursorLine = cursorline,
    HunkNotesBrowserSeparator = separator,
    HunkNotesBrowserHeader = paint({ bold = true }, accent_fg, surface_bg),
    HunkNotesBrowserHint = { link = "HunkNotesBrowserMuted" },
    HunkNotesBrowserTarget = { link = "Label" },
    HunkNotesBrowserSha = { link = "Constant" },
    HunkNotesBrowserMuted = paint({}, muted_fg, "NONE"),
    HunkNotesBrowserAccent = paint({ bold = true }, accent_fg, "NONE"),
    HunkNotesBrowserEmpty = paint({ italic = true }, muted_fg, "NONE"),
    HunkNotesBrowserWinBar = paint({ bold = true }, accent_fg, surface_bg),
    HunkNotesBrowserWinBarNC = paint({}, muted_fg, surface_bg),
    HunkNotesBrowserWinBarDraft = paint({ bold = true }, draft_fg, surface_bg),

    HunkNotesHelpNormal = { link = "NormalFloat" },
    HunkNotesHelpBorder = { link = "FloatBorder" },
    HunkNotesHelpTitle = { link = "FloatTitle" },
    HunkNotesHelpSection = { link = "Title" },
    HunkNotesHelpKey = { link = "Special" },
    HunkNotesHelpFooter = { link = "Comment" },
  }
end

--- Derive and install every hunknotes highlight group.
---
--- Idempotent and override-safe: `default = true` means an existing group
--- (the user's, or one a colorscheme set) is never clobbered. A colorscheme
--- reload clears groups and fires ColorScheme, so setup() and the autocmd both
--- call this to re-derive against the new theme.
--
--- `default = true` alone cannot refresh hunknotes' own groups when a
--- colorscheme leaves custom groups untouched (Monrovia does): the old
--- definition would look identical to a user override and survive forever.
--- Track the signature of every group we write, and overwrite only when the
--- current definition is still ours (or was cleared). A definition that
--- differs from our last write is a user/colorscheme override and is kept.
local SIGNATURE_KEYS = {
  "fg", "bg", "sp", "link",
  "bold", "italic", "underline", "undercurl",
  "underdouble", "underdotted", "underdashed",
  "strikethrough", "dim", "reverse", "standout", "nocombine",
}

local applied = {}

--- Reduce highlight options to the attributes the derivation manages, so the
--- comparison ignores nvim_get_hl's derived cterm table and `default` marker.
---@param opts table
---@return table
local function signature(opts)
  local out = {}
  for _, key in ipairs(SIGNATURE_KEYS) do
    local value = opts[key]
    if value ~= nil and value ~= "NONE" then
      out[key] = value
    end
  end
  return out
end

--- The live definition of a group in the same shape as signature(). Links are
--- read with link=true so our link groups compare by target, not by resolved
--- attributes. An absent or fully cleared group yields an empty table.
---@param group string
---@return table
local function current_signature(group)
  local ok_link, linked = pcall(vim.api.nvim_get_hl, 0, { name = group, link = true })
  if ok_link and type(linked) == "table" and linked.link ~= nil then
    -- A link can carry extra attributes (bold, underline, ...). Include them
    -- so a user definition that adds one is still recognized as foreign.
    local out = { link = linked.link }
    for _, key in ipairs(SIGNATURE_KEYS) do
      local value = linked[key]
      if key ~= "link" and value ~= nil and value ~= "NONE" then
        out[key] = value
      end
    end
    return out
  end
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = group, link = false })
  if not ok or type(hl) ~= "table" then
    return {}
  end
  return signature(hl)
end

local function is_empty(value)
  return next(value) == nil
end

function M.apply()
  local groups = M.derive(M.snapshot())
  for group, opts in pairs(groups) do
    local wanted = signature(opts)
    local previous = applied[group]
    local current = current_signature(group)
    local clear = is_empty(current)
    local ours = previous ~= nil and vim.deep_equal(current, previous)
    if previous == nil or clear or ours then
      -- default=true is the override-safety net on first definition (and
      -- after a colorscheme's hi clear); refreshing our own group must
      -- overwrite, or a theme switch would never take effect.
      vim.api.nvim_set_hl(0, group, vim.tbl_extend("force", vim.deepcopy(opts), {
        default = previous == nil or clear,
      }))
      applied[group] = wanted
    end
  end
end

return M
