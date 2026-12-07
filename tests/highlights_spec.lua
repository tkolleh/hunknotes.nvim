local highlights = require("hunknotes.highlights")
local browser = require("hunknotes.browser")
local config = require("hunknotes.config")
local h = require("tests.browser_helpers")
local keyhelp = require("hunknotes.util.keyhelp")
local model = require("hunknotes.model")

-- Synthetic snapshots: the monrovia day/night palettes reduced to the
-- attributes the derivation reads. Neovim resolves monrovia's LineNr to the
-- comment/statuscolumn tone (not fg3), so these are the values setup() sees.
-- The expected packed colours below are hand-computed from these values, so
-- they pin both the blend amounts and the real-theme result.
local DAY = {
  normal = { fg = "#3d2b5a", bg = "#f9f6f2" }, -- fg1 / bg1
  line_nr = { fg = "#524b44" }, -- LineNr -> spec.dim.statuscolumn (comment)
  cursor_line = { bg = "#ebe3da" }, -- bg3
  identifier = { fg = "#287980" }, -- cyan
  comment = { fg = "#524b44" },
  mode_msg = { fg = "#924702" }, -- diag.warn
  warning_msg = { fg = "#AC5402" }, -- yellow
}

local NIGHT = {
  normal = { fg = "#cdcecf", bg = "#192330" }, -- fg1 / bg1
  line_nr = { fg = "#acb4be" }, -- LineNr -> spec.dim.statuscolumn (comment)
  cursor_line = { bg = "#243245" }, -- bg3
  identifier = { fg = "#63cdcf" }, -- cyan
  comment = { fg = "#acb4be" },
  mode_msg = { fg = "#dbc074" }, -- diag.warn
  warning_msg = { fg = "#dbc074" }, -- yellow
}

local PUBLIC_GROUPS = {
  "HunkNotesMark",
  "HunkNotesResolved",
  "HunkNotesBrowserNormal",
  "HunkNotesBrowserCursorLine",
  "HunkNotesBrowserSeparator",
  "HunkNotesBrowserHeader",
  "HunkNotesBrowserHint",
  "HunkNotesBrowserTarget",
  "HunkNotesBrowserSha",
  "HunkNotesBrowserMuted",
  "HunkNotesBrowserAccent",
  "HunkNotesBrowserEmpty",
  "HunkNotesBrowserWinBar",
  "HunkNotesBrowserWinBarNC",
  "HunkNotesBrowserWinBarDraft",
  "HunkNotesHelpNormal",
  "HunkNotesHelpBorder",
  "HunkNotesHelpTitle",
  "HunkNotesHelpSection",
  "HunkNotesHelpKey",
  "HunkNotesHelpFooter",
}

describe("hunknotes.highlights", function()
  describe("colour helpers", function()
    it("parses packed numbers and #rrggbb strings", function()
      assert.are.same({ 0x11, 0x22, 0x33 }, { highlights.color_to_rgb(0x112233) })
      assert.are.same({ 0x11, 0x22, 0x33 }, { highlights.color_to_rgb("#112233") })
      assert.are.same({ 0, 0, 0 }, { highlights.color_to_rgb(0) })
    end)

    it("rejects malformed colours", function()
      assert.is_nil(highlights.color_to_rgb("NONE"))
      assert.is_nil(highlights.color_to_rgb("#fff"))
      assert.is_nil(highlights.color_to_rgb("red"))
      assert.is_nil(highlights.color_to_rgb(nil))
    end)

    it("blends between two colours and clamps the amount", function()
      assert.are.same(0x000000, highlights.blend_color(0x000000, 0xffffff, 0))
      assert.are.same(0xffffff, highlights.blend_color(0x000000, 0xffffff, 1))
      assert.are.same(0x808080, highlights.blend_color(0x000000, 0xffffff, 0.5))
      assert.are.same(0x808080, highlights.blend_color("#000000", "#ffffff", 0.5))
      assert.are.same(0xffffff, highlights.blend_color(0x000000, 0xffffff, 2))
      assert.are.same(0x000000, highlights.blend_color(0x000000, 0xffffff, -1))
    end)

    it("uses DiffBandit's normalized Euclidean distance", function()
      assert.are.same(0, highlights.color_delta(0x112233, 0x112233))
      assert.are.same(1, highlights.color_delta(0x000000, 0xffffff))
      assert.are.same(1, highlights.color_delta(nil, 0xffffff))
      local mid = highlights.color_delta(0x000000, 0x808080)
      assert.is_true(math.abs(mid - (128 / 255)) < 1e-9)
      -- Symmetric.
      assert.are.same(mid, highlights.color_delta(0x808080, 0x000000))
    end)
  end)

  describe("derive", function()
    it("blends an 8% surface over the page background (day)", function()
      local groups = highlights.derive(DAY)
      local normal = groups.HunkNotesBrowserNormal

      assert.are.same(0x3d2b5a, normal.fg)
      -- blend(#f9f6f2, #524b44, 0.08) = #ece8e4
      assert.are.same(0xece8e4, normal.bg)
      assert.are.same(highlights.blend_color(0xf9f6f2, 0x524b44, 0.08), normal.bg)
    end)

    it("blends an 8% surface over the page background (night)", function()
      local groups = highlights.derive(NIGHT)

      assert.are.same(0xcdcecf, groups.HunkNotesBrowserNormal.fg)
      -- blend(#192330, #acb4be, 0.08) = #252f3b
      assert.are.same(0x252f3b, groups.HunkNotesBrowserNormal.bg)
    end)

    it("keeps the theme cursorline when it contrasts with the surface", function()
      local groups = highlights.derive({
        normal = { fg = 0xffffff, bg = 0x000000 },
        line_nr = { fg = 0x808080 },
        cursor_line = { bg = 0xff0000 },
      })

      assert.are.same({ bg = 0xff0000 }, groups.HunkNotesBrowserCursorLine)
    end)

    it("blends 12% toward Normal fg when CursorLine is too close (day)", function()
      local groups = highlights.derive(DAY)

      -- #ebe3da is only ~0.025 away from the #ece8e4 surface, so the guard
      -- nudges the surface toward the normal foreground instead.
      assert.are.same({ bg = 0xd7d1d3 }, groups.HunkNotesBrowserCursorLine)
    end)

    it("blends 12% toward Normal fg when CursorLine is too close (night)", function()
      local groups = highlights.derive(NIGHT)

      assert.are.same({ bg = 0x39424d }, groups.HunkNotesBrowserCursorLine)
    end)

    it("links CursorLine when no foreground tint is available", function()
      local groups = highlights.derive({
        normal = { bg = 0x000000 },
        line_nr = { fg = 0x808080 },
        cursor_line = { bg = 0x0a0a0a }, -- indistinguishable from the surface
      })

      assert.are.same({ link = "CursorLine" }, groups.HunkNotesBrowserCursorLine)
    end)

    it("draws the separator 28% toward the neutral over the surface", function()
      local day = highlights.derive(DAY)
      -- blend(#ece8e4, #524b44, 0.28) = #c1bcb7
      assert.are.same({ fg = 0xc1bcb7, bg = 0xece8e4 }, day.HunkNotesBrowserSeparator)

      local night = highlights.derive(NIGHT)
      -- blend(#252f3b, #acb4be, 0.28) = #4b5460
      assert.are.same({ fg = 0x4b5460, bg = 0x252f3b }, night.HunkNotesBrowserSeparator)
    end)

    it("treats transparent Normal backgrounds as NONE and links the surface", function()
      local groups = highlights.derive({
        normal = { fg = "#cdcecf", bg = "NONE" },
        line_nr = { fg = "NONE" },
        cursor_line = { bg = "#243245" },
      })

      assert.are.same("NONE", groups.HunkNotesBrowserNormal.bg)
      assert.are.same({ link = "CursorLine" }, groups.HunkNotesBrowserCursorLine)
      assert.are.same({ link = "WinSeparator" }, groups.HunkNotesBrowserSeparator)
    end)

    it("tolerates an empty snapshot without nil colours", function()
      local groups = highlights.derive({})

      assert.are.same("NONE", groups.HunkNotesBrowserNormal.bg)
      assert.is_nil(groups.HunkNotesBrowserNormal.fg)
      assert.is_nil(groups.HunkNotesBrowserHeader.fg)
      assert.are.same({ bg = "NONE", bold = true }, groups.HunkNotesBrowserHeader)
    end)

    it("prefers Identifier for the accent and mode/warning for drafts", function()
      assert.are.same(0x287980, highlights.derive(DAY).HunkNotesBrowserHeader.fg)

      local mode = highlights.derive({
        normal = { fg = 0xffffff, bg = 0x000000 },
        identifier = { fg = 0x111111 },
        mode_msg = { fg = 0x222222 },
        warning_msg = { fg = 0x333333 },
      })
      assert.are.same(0x222222, mode.HunkNotesBrowserWinBarDraft.fg)

      local warning = highlights.derive({
        normal = { fg = 0xffffff, bg = 0x000000 },
        identifier = { fg = 0x111111 },
        warning_msg = { fg = 0x333333 },
      })
      assert.are.same(0x333333, warning.HunkNotesBrowserWinBarDraft.fg)

      local accent = highlights.derive({
        normal = { fg = 0xabcdef, bg = 0x000000 },
        identifier = { fg = 0x111111 },
      })
      assert.are.same(0x111111, accent.HunkNotesBrowserWinBarDraft.fg)

      local normal = highlights.derive({ normal = { fg = 0xabcdef, bg = 0x000000 } })
      assert.are.same(0xabcdef, normal.HunkNotesBrowserWinBarDraft.fg)
    end)

    it("keeps muted text colourless when Comment has no fg", function()
      local groups = highlights.derive({ normal = { fg = 0xffffff, bg = 0x000000 } })

      assert.are.same({ bg = "NONE" }, groups.HunkNotesBrowserMuted)
      assert.are.same({ bg = "NONE", italic = true }, groups.HunkNotesBrowserEmpty)
    end)

    it("defines Resolved with dim/strikethrough and no colours", function()
      local opts = highlights.derive(DAY).HunkNotesResolved

      assert.are.same({ strikethrough = true, dim = true }, opts)
      assert.is_nil(opts.fg)
      assert.is_nil(opts.bg)
      assert.is_nil(opts.nocombine)
    end)

    it("uses the documented link targets", function()
      local groups = highlights.derive(DAY)

      assert.are.same({ link = "DiagnosticInfo" }, groups.HunkNotesMark)
      assert.are.same({ link = "HunkNotesBrowserMuted" }, groups.HunkNotesBrowserHint)
      assert.are.same({ link = "Label" }, groups.HunkNotesBrowserTarget)
      assert.are.same({ link = "Constant" }, groups.HunkNotesBrowserSha)
      assert.are.same({ link = "NormalFloat" }, groups.HunkNotesHelpNormal)
      assert.are.same({ link = "FloatBorder" }, groups.HunkNotesHelpBorder)
      assert.are.same({ link = "FloatTitle" }, groups.HunkNotesHelpTitle)
      assert.are.same({ link = "Title" }, groups.HunkNotesHelpSection)
      assert.are.same({ link = "Special" }, groups.HunkNotesHelpKey)
      assert.are.same({ link = "Comment" }, groups.HunkNotesHelpFooter)
    end)

    it("never emits default and never mutates the snapshot", function()
      local snapshot = vim.deepcopy(DAY)
      local groups = highlights.derive(snapshot)

      for _, opts in pairs(groups) do
        assert.is_nil(opts.default)
      end
      assert.are.same(DAY, snapshot)

      -- Each call returns a fresh table.
      groups.HunkNotesBrowserNormal.fg = 0
      assert.are.same(0x3d2b5a, highlights.derive(snapshot).HunkNotesBrowserNormal.fg)
    end)
  end)

  describe("runtime", function()
    local mod = require("hunknotes")

    it("installs every public group", function()
      -- Requiring the module must not touch highlight state.
      assert.are.same(0, vim.fn.hlexists("HunkNotesBrowserNormal"))

      mod.setup({})

      for _, group in ipairs(PUBLIC_GROUPS) do
        assert.are.same(1, vim.fn.hlexists(group), group)
        local ok = pcall(vim.api.nvim_get_hl, 0, { name = group, link = false })
        assert.is_true(ok, group)
      end
    end)

    it("registers one ColorScheme refresh autocmd", function()
      mod.setup({})
      local autocmds = vim.api.nvim_get_autocmds({ group = "HunkNotes", event = "ColorScheme" })

      assert.are.same(1, #autocmds)
      assert.are.same("hunknotes: refresh highlight groups", autocmds[1].desc)
    end)

    it("keeps the cursor line perceptibly distinct from the surface", function()
      mod.setup({})
      local normal = vim.api.nvim_get_hl(0, { name = "HunkNotesBrowserNormal", link = false })
      local cursor = vim.api.nvim_get_hl(0, { name = "HunkNotesBrowserCursorLine", link = false })

      assert.is_not_nil(normal.bg)
      assert.is_not_nil(cursor.bg)
      assert.is_true(highlights.color_delta(cursor.bg, normal.bg) >= 0.04)
    end)

    it("preserves a user override across setup() and ColorScheme", function()
      mod.setup({})
      vim.api.nvim_set_hl(0, "HunkNotesBrowserSha", { fg = 0x123456 })

      mod.setup({})
      vim.api.nvim_exec_autocmds("ColorScheme", {})

      local hl = vim.api.nvim_get_hl(0, { name = "HunkNotesBrowserSha", link = false })
      assert.are.same(0x123456, hl.fg)

      -- A link with extra attributes is also a user definition, not ours.
      vim.api.nvim_set_hl(0, "HunkNotesBrowserSha", { link = "Constant", bold = true })
      mod.setup({})
      local linked = vim.api.nvim_get_hl(0, {
        name = "HunkNotesBrowserSha",
        link = true,
      })
      assert.are.same("Constant", linked.link)
      assert.is_true(linked.bold)

      -- Restore the derived definition for any later assertions.
      vim.api.nvim_set_hl(0, "HunkNotesBrowserSha", { link = "Constant" })
    end)

    it("reports Resolved as dim and struck through", function()
      mod.setup({})
      local hl = vim.api.nvim_get_hl(0, { name = "HunkNotesResolved", link = false })

      assert.is_true(hl.dim)
      assert.is_true(hl.strikethrough)
      assert.is_nil(hl.fg)
      assert.is_nil(hl.bg)
    end)

    it("re-derives its own groups after a theme change but keeps overrides", function()
      mod.setup({})
      local before = vim.api.nvim_get_hl(0, {
        name = "HunkNotesBrowserNormal",
        link = false,
      }).bg
      local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
      assert.is_not_nil(before)

      -- A colorscheme that leaves custom groups untouched still fires
      -- ColorScheme; the plugin must recognize its own prior surface and
      -- overwrite it, not mistake it for a user override.
      vim.api.nvim_set_hl(0, "Normal", { fg = 0xffffff, bg = 0x000000 })
      vim.api.nvim_exec_autocmds("ColorScheme", {})
      local after = vim.api.nvim_get_hl(0, {
        name = "HunkNotesBrowserNormal",
        link = false,
      }).bg
      assert.are_not.same(before, after)
      local cursor = vim.api.nvim_get_hl(0, {
        name = "HunkNotesBrowserCursorLine",
        link = false,
      })
      assert.is_true(highlights.color_delta(cursor.bg, after) >= 0.04)

      -- A user override is still preserved through ColorScheme.
      vim.api.nvim_set_hl(0, "HunkNotesBrowserSha", { fg = 0x123456 })
      vim.api.nvim_exec_autocmds("ColorScheme", {})
      assert.are.same(0x123456,
        vim.api.nvim_get_hl(0, { name = "HunkNotesBrowserSha", link = false }).fg)

      -- A transparent Normal switches the surface and dependent groups to
      -- see-through links without clearing the already-derived groups.
      vim.api.nvim_set_hl(0, "Normal", { fg = normal.fg, bg = "NONE" })
      vim.api.nvim_exec_autocmds("ColorScheme", {})
      assert.is_nil(vim.api.nvim_get_hl(0, {
        name = "HunkNotesBrowserNormal",
        link = false,
      }).bg)
      assert.are.same("CursorLine", vim.api.nvim_get_hl(0, {
        name = "HunkNotesBrowserCursorLine",
        link = true,
      }).link)
      assert.are.same("WinSeparator", vim.api.nvim_get_hl(0, {
        name = "HunkNotesBrowserSeparator",
        link = true,
      }).link)

      vim.api.nvim_set_hl(0, "Normal", normal)
      vim.api.nvim_set_hl(0, "HunkNotesBrowserSha", { link = "Constant" })
      mod.setup({})
    end)
  end)
end)

describe("hunknotes browser styling", function()
  local scope

  local function open_with_notes(notes, opts)
    opts = opts or {}
    opts.load = opts.load or function(_, callback)
      callback(vim.deepcopy(notes), nil)
    end
    local opened, err = browser.open(scope, notes, opts)
    assert.is_nil(err)
    assert.is_not_nil(opened)
    return opened
  end

  local function win_option(name, win)
    return vim.api.nvim_get_option_value(name, { scope = "local", win = win })
  end

  local function find_extmark(buf, ns, row, group)
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      if (row == nil or mark[2] == row) and mark[4] and mark[4].hl_group == group then
        return mark
      end
    end
    return nil
  end

  local function find_hint(buf, ns)
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      local details = mark[4] or {}
      if details.virt_text and details.virt_text[1] then
        return details.virt_text[1]
      end
    end
    return nil
  end

  local function invoke(buf, lhs)
    local callback = vim.api.nvim_buf_call(buf, function()
      local mapping = vim.fn.maparg(lhs, "n", false, true)
      assert.is_not_nil(mapping.callback)
      return mapping.callback
    end)
    return callback()
  end

  local function spans(row, group)
    local found = {}
    for _, span in ipairs(row.spans) do
      if span.hl_group == group then
        found[#found + 1] = span
      end
    end
    return found
  end

  local function marks_for(detail, row, group)
    local found = {}
    for _, mark in ipairs(detail.marks) do
      if mark.row == row and mark.hl_group == group then
        found[#found + 1] = mark
      end
    end
    return found
  end

  local function is_byte_boundary(text, index)
    if index == 0 or index == #text then
      return true
    end
    local ok, utf_index = pcall(vim.str_utfindex, text, index)
    if not ok then
      return false
    end
    local ok_round, round = pcall(vim.str_byteindex, text, utf_index)
    return ok_round and round == index
  end

  before_each(function()
    browser.reset()
    keyhelp.close()
    config.merge({})
    require("hunknotes").setup({})
    scope = h.scope("browser-style")
  end)

  after_each(function()
    browser.reset()
    keyhelp.close()
  end)

  it("builds byte spans for line, range, file, and missing-sha rows", function()
    local line = h.note(scope, "line", 100, model.target_line("a.lua", "left", 4))
    line.text = "line body"
    local row = browser.build_row(line, 80)
    assert.are.same(browser.row_text(line, 80), row.text)
    assert.are.same("4 (3fe8d1w): line body", row.text)
    assert.are.same({
      { col = 0, end_col = 1, hl_group = "HunkNotesBrowserTarget" },
    }, spans(row, "HunkNotesBrowserTarget"))
    assert.are.same({
      { col = 1, end_col = 3, hl_group = "HunkNotesBrowserMuted" },
      { col = 10, end_col = 13, hl_group = "HunkNotesBrowserMuted" },
    }, spans(row, "HunkNotesBrowserMuted"))
    assert.are.same({
      { col = 3, end_col = 10, hl_group = "HunkNotesBrowserSha" },
    }, spans(row, "HunkNotesBrowserSha"))

    local range = h.note(scope, "range", 100, model.target_range("a.lua", "right", 3, 8))
    local range_row = browser.build_row(range, 80)
    assert.are.same({
      { col = 0, end_col = 3, hl_group = "HunkNotesBrowserTarget" },
    }, spans(range_row, "HunkNotesBrowserTarget"))

    local file = h.note(scope, "file", 100, model.target_file("a.lua"))
    local file_row = browser.build_row(file, 80)
    assert.are.same({
      { col = 0, end_col = 1, hl_group = "HunkNotesBrowserMuted" },
    }, { spans(file_row, "HunkNotesBrowserMuted")[1] })
    assert.are.same({}, spans(file_row, "HunkNotesBrowserTarget"))

    local no_sha = h.note(scope, "no-sha", 100)
    no_sha.commit_sha = nil
    local no_sha_row = browser.build_row(no_sha, 80)
    assert.are.same({}, spans(no_sha_row, "HunkNotesBrowserSha"))
    assert.are.same({
      { col = 3, end_col = 4, hl_group = "HunkNotesBrowserMuted" },
    }, { spans(no_sha_row, "HunkNotesBrowserMuted")[2] })
  end)

  it("clips spans safely across truncation, tiny widths, and UTF-8", function()
    local note = h.note(scope, "unicode", 100, model.target_line("a.lua", "left", 4))
    note.commit_sha = "a"
    note.text = "ééééé"
    for _, width in ipairs({ 0, 1, 2, 3, 8, 9, 10, 11, 12, 13, 80 }) do
      local row = browser.build_row(note, width)
      assert.are.same(browser.row_text(note, width), row.text)
      assert.is_true(vim.fn.strdisplaywidth(row.text) <= width)
      for _, span in ipairs(row.spans) do
        assert.is_true(span.col >= 0 and span.end_col <= #row.text)
        assert.is_true(span.col < span.end_col)
        assert.is_true(is_byte_boundary(row.text, span.col))
        assert.is_true(is_byte_boundary(row.text, span.end_col))
      end
    end

    assert.are.same("", browser.build_row(note, 0).text)
    assert.are.same(".", browser.build_row(note, 1).text)
    assert.are.same("..", browser.build_row(note, 2).text)
    assert.are.same("...", browser.build_row(note, 3).text)

    local wide = browser.build_row(note, 11)
    local marker = wide.spans[#wide.spans]
    assert.are.same("HunkNotesBrowserMuted", marker.hl_group)
    assert.are.same(#wide.text - 3, marker.col)
    assert.are.same(#wide.text, marker.end_col)
    assert.is_truthy(wide.text:find("é", 1, true))

    -- A two-cell glyph pins the display-cell-vs-byte span boundary.
    local wide_note = h.note(scope, "wide", 100, model.target_line("a.lua", "left", 4))
    wide_note.commit_sha = "a"
    wide_note.text = "🙂🙂🙂🙂"
    for width = 4, 14 do
      local row = browser.build_row(wide_note, width)
      assert.are.same(browser.row_text(wide_note, width), row.text)
      assert.is_true(vim.fn.strdisplaywidth(row.text) <= width)
      for _, span in ipairs(row.spans) do
        assert.is_true(is_byte_boundary(row.text, span.col))
        assert.is_true(is_byte_boundary(row.text, span.end_col))
      end
    end
    local glyph_row = browser.build_row(wide_note, 12)
    assert.is_truthy(glyph_row.text:find("🙂", 1, true))
    local glyph_marker = glyph_row.spans[#glyph_row.spans]
    assert.are.same("HunkNotesBrowserMuted", glyph_marker.hl_group)
    assert.are.same(#glyph_row.text - 3, glyph_marker.col)
    assert.are.same(#glyph_row.text, glyph_marker.end_col)
  end)

  it("paints header, segment, hint, empty, and resolved extmarks at documented priorities", function()
    local resolved = h.note(scope, "resolved", 100)
    resolved.text = "é🙂 resolved"
    resolved.resolved = true
    local opened = open_with_notes({ resolved })
    local lines = vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false)

    local header = find_extmark(opened.list_buf, opened.ns, 0, "HunkNotesBrowserHeader")
    assert.is_not_nil(header)
    assert.are.same(100, header[4].priority)
    assert.are.same(#lines[1], header[4].end_col)

    local target = find_extmark(opened.list_buf, opened.ns, 1, "HunkNotesBrowserTarget")
    assert.is_not_nil(target)
    assert.are.same(100, target[4].priority)
    local sha = find_extmark(opened.list_buf, opened.ns, 1, "HunkNotesBrowserSha")
    assert.is_not_nil(sha)
    assert.are.same(100, sha[4].priority)

    local struck = find_extmark(opened.list_buf, opened.ns, 1, "HunkNotesResolved")
    assert.is_not_nil(struck)
    assert.are.same(0, struck[3])
    assert.are.same(#lines[2], struck[4].end_col)
    assert.are.same(200, struck[4].priority)

    local hint = find_hint(opened.list_buf, opened.ns)
    assert.are.not_nil(hint)
    assert.are.same("HunkNotesBrowserHint", hint[2])

    browser.reset()
    local empty = open_with_notes({})
    local empty_mark = find_extmark(empty.list_buf, empty.ns, 1, "HunkNotesBrowserEmpty")
    assert.is_not_nil(empty_mark)
    assert.are.same("No notes", vim.api.nvim_buf_get_lines(empty.list_buf, 1, 2, false)[1])
  end)

  it("builds exact detail text and paints target, note, separator, and resolved marks", function()
    local shared = model.target_line("a.lua", "left", 4)
    local selected = h.note(scope, "selected", 300, shared)
    selected.text = "selected first\nselected second"
    selected.resolved = true
    local sibling = h.note(scope, "sibling", 200, shared)
    sibling.text = "sibling body"
    local other = h.note(scope, "other", 100, model.target_file("other.lua"))
    local ordered = browser.order_notes({ selected, sibling, other })

    local detail = browser.build_detail(selected, ordered)
    assert.are.same({
      "Target: left line 4 a.lua",
      "",
      "Note selected — alice [resolved]",
      "selected first",
      "selected second",
      "---",
      "Note sibling — alice",
      "sibling body",
    }, detail.lines)
    assert.are.same({
      { row = 0, col = 0, end_col = #"Target: ", hl_group = "HunkNotesBrowserMuted" },
    }, marks_for(detail, 0, "HunkNotesBrowserMuted"))
    assert.are.same({
      { row = 0, col = #"Target: ", end_col = #detail.lines[1], hl_group = "HunkNotesBrowserAccent" },
    }, marks_for(detail, 0, "HunkNotesBrowserAccent"))
    local selected_head = "Note selected — alice"
    assert.are.same({
      { row = 2, col = 0, end_col = #"Note selected", hl_group = "HunkNotesBrowserSha" },
    }, marks_for(detail, 2, "HunkNotesBrowserSha"))
    assert.are.same({
      { row = 2, col = #"Note selected", end_col = #selected_head, hl_group = "HunkNotesBrowserMuted" },
    }, marks_for(detail, 2, "HunkNotesBrowserMuted"))
    assert.are.same({
      {
        row = 2,
        col = #selected_head,
        end_col = #selected_head + #" [resolved]",
        hl_group = "HunkNotesResolved",
        priority = 200,
      },
    }, marks_for(detail, 2, "HunkNotesResolved"))
    assert.are.same({
      { row = 5, col = 0, end_col = 3, hl_group = "HunkNotesBrowserMuted" },
    }, marks_for(detail, 5, "HunkNotesBrowserMuted"))
    assert.are.same({
      { row = 6, col = 0, end_col = #"Note sibling", hl_group = "HunkNotesBrowserSha" },
    }, marks_for(detail, 6, "HunkNotesBrowserSha"))

    local placeholder = browser.build_detail(nil, ordered)
    assert.are.same({ "No note selected" }, placeholder.lines)
    assert.are.same({
      { row = 0, col = 0, end_col = #"No note selected", hl_group = "HunkNotesBrowserEmpty" },
    }, placeholder.marks)

    local opened = open_with_notes({ selected, sibling, other })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    assert(browser.dispatch(scope, { kind = "toggle_detail" }))
    local detailed = browser.snapshot(scope)
    assert.are.same(detail.lines,
      vim.api.nvim_buf_get_lines(detailed.detail_buf, 0, -1, false))
    assert.is_not_nil(find_extmark(detailed.detail_buf, detailed.ns, 0,
      "HunkNotesBrowserAccent"))
    assert.is_not_nil(find_extmark(detailed.detail_buf, detailed.ns, 2,
      "HunkNotesResolved"))
    assert.are.same(true, win_option("wrap", detailed.detail_win))
    assert.are.same(true, win_option("linebreak", detailed.detail_win))
    assert.are.same(false, win_option("cursorline", detailed.detail_win))
    assert.are.same("", win_option("statuscolumn", detailed.detail_win))
    assert(browser.dispatch(scope, { kind = "toggle_detail" }))
  end)

  it("applies panel chrome, local fillchars, and preview/draft winhighlight", function()
    local saved = {
      fillchars = vim.o.fillchars,
      statuscolumn = vim.o.statuscolumn,
      wrap = vim.o.wrap,
      linebreak = vim.o.linebreak,
      foldenable = vim.o.foldenable,
      scrolloff = vim.o.scrolloff,
      spell = vim.o.spell,
      list = vim.o.list,
      number = vim.o.number,
      relativenumber = vim.o.relativenumber,
      signcolumn = vim.o.signcolumn,
      foldcolumn = vim.o.foldcolumn,
    }
    vim.o.fillchars = "eob:~,fold:·,diff:⣿"
    vim.o.statuscolumn = "%=%l "
    vim.o.wrap = false
    vim.o.linebreak = false
    vim.o.foldenable = true
    vim.o.scrolloff = 5
    vim.o.spell = true
    vim.o.list = true
    vim.o.number = true
    vim.o.relativenumber = true
    vim.o.signcolumn = "yes"
    vim.o.foldcolumn = "1"

    local function assert_role(win)
      assert.are.same(false, win_option("number", win))
      assert.are.same(false, win_option("relativenumber", win))
      assert.are.same("no", win_option("signcolumn", win))
      assert.are.same("0", win_option("foldcolumn", win))
      assert.are.same(false, win_option("foldenable", win))
      assert.are.same("", win_option("statuscolumn", win))
      assert.are.same(false, win_option("list", win))
      assert.are.same(false, win_option("spell", win))
      assert.are.same(0, win_option("scrolloff", win))
      assert.are.same(false, win_option("cursorline", win))
      assert.are.same(true, win_option("wrap", win))
      assert.are.same(true, win_option("linebreak", win))
      assert.are.same(true, win_option("winfixwidth", win))
      local fill = win_option("fillchars", win)
      assert.is_truthy(fill:find("eob: ", 1, true))
      assert.is_truthy(fill:find("fold:·", 1, true))
      assert.is_truthy(fill:find("diff:⣿", 1, true))
    end

    local note = h.note(scope, "chrome", 100)
    note.text = "body"
    local opened = open_with_notes({ note })

    assert.are.same(false, win_option("number", opened.list_win))
    assert.are.same(false, win_option("relativenumber", opened.list_win))
    assert.are.same("no", win_option("signcolumn", opened.list_win))
    assert.are.same("0", win_option("foldcolumn", opened.list_win))
    assert.are.same(false, win_option("foldenable", opened.list_win))
    assert.are.same("", win_option("statuscolumn", opened.list_win))
    assert.are.same("", win_option("statuscolumn", opened.compose_win))
    assert.are.same(false, win_option("list", opened.list_win))
    assert.are.same(false, win_option("spell", opened.list_win))
    assert.are.same(0, win_option("scrolloff", opened.list_win))
    assert.are.same(true, win_option("cursorline", opened.list_win))
    assert.are.same(false, win_option("wrap", opened.list_win))
    assert.are.same(true, win_option("winfixheight", opened.list_win))
    assert.are.same(false, win_option("cursorline", opened.compose_win))
    assert.are.same(true, win_option("wrap", opened.compose_win))
    assert.are.same(true, win_option("linebreak", opened.compose_win))
    assert.are.same(true, win_option("winfixwidth", opened.compose_win))
    assert_role(opened.compose_win)

    local list_hl = win_option("winhighlight", opened.list_win)
    assert.is_truthy(list_hl:find("Normal:HunkNotesBrowserNormal", 1, true))
    assert.is_truthy(list_hl:find("NormalNC:HunkNotesBrowserNormal", 1, true))
    assert.is_truthy(list_hl:find("CursorLine:HunkNotesBrowserCursorLine", 1, true))
    assert.is_truthy(list_hl:find("WinSeparator:HunkNotesBrowserSeparator", 1, true))
    assert.is_truthy(list_hl:find("VertSplit:HunkNotesBrowserSeparator", 1, true))
    assert.is_nil(list_hl:find("WinBar:", 1, true))

    local preview_hl = win_option("winhighlight", opened.compose_win)
    assert.is_truthy(preview_hl:find("WinBar:HunkNotesBrowserWinBar,", 1, true))
    assert.is_truthy(preview_hl:find("WinBarNC:HunkNotesBrowserWinBarNC", 1, true))

    local idle_winbar = win_option("winbar", opened.compose_win)
    assert.are.same("Preview: left line 4 a.lua", idle_winbar)
    assert.is_nil(idle_winbar:find("%#", 1, true))

    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local drafting = browser.snapshot(scope)
    assert.are.same("New note: left line 4 a.lua", win_option("winbar", drafting.compose_win))
    local draft_hl = win_option("winhighlight", drafting.compose_win)
    assert.is_truthy(draft_hl:find("WinBar:HunkNotesBrowserWinBarDraft", 1, true))
    assert.is_truthy(draft_hl:find("WinBarNC:HunkNotesBrowserWinBarDraft", 1, true))
    -- nvim_win_set_buf resets buffer-dependent window options: the draft role
    -- must be re-applied after the swap, not only its WinBar mapping.
    assert_role(drafting.compose_win)

    invoke(drafting.compose_buf, "<Esc>")
    vim.wait(20)
    local closed = browser.snapshot(scope)
    assert.are.same("Preview: left line 4 a.lua", win_option("winbar", closed.compose_win))
    assert.is_truthy(win_option("winhighlight", closed.compose_win)
      :find("WinBar:HunkNotesBrowserWinBar,", 1, true))
    assert_role(closed.compose_win)

    vim.o.fillchars = saved.fillchars
    vim.o.statuscolumn = saved.statuscolumn
    vim.o.wrap = saved.wrap
    vim.o.linebreak = saved.linebreak
    vim.o.foldenable = saved.foldenable
    vim.o.scrolloff = saved.scrolloff
    vim.o.spell = saved.spell
    vim.o.list = saved.list
    vim.o.number = saved.number
    vim.o.relativenumber = saved.relativenumber
    vim.o.signcolumn = saved.signcolumn
    vim.o.foldcolumn = saved.foldcolumn
  end)

  it("marks the preview placeholder only when no note is selected", function()
    local note = h.note(scope, "preview", 100)
    note.text = "preview body"
    local opened = open_with_notes({ note })

    assert.is_nil(find_extmark(opened.preview_buf, opened.ns, 0, "HunkNotesBrowserEmpty"))
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    local placeholder = find_extmark(opened.preview_buf, opened.ns, 0, "HunkNotesBrowserEmpty")
    assert.is_not_nil(placeholder)
    assert.are.same(0, placeholder[3])
    assert.are.same(#"No note selected", placeholder[4].end_col)
    assert.are.same({ "No note selected" },
      vim.api.nvim_buf_get_lines(opened.preview_buf, 0, -1, false))

    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    assert.is_nil(find_extmark(opened.preview_buf, opened.ns, 0, "HunkNotesBrowserEmpty"))
    assert.are.same({ "preview body" },
      vim.api.nvim_buf_get_lines(opened.preview_buf, 0, -1, false))
  end)

  it("styles the keyhelp float and honors native winborder", function()
    open_with_notes({})
    local old_winborder = vim.o.winborder
    local function open_help()
      assert(browser.dispatch(scope, { kind = "help" }))
      assert.is_true(keyhelp.is_open())
      return vim.api.nvim_get_current_win()
    end

    local function check_help(win)
      assert.are.same(true, win_option("cursorline", win))
      assert.are.same(false, win_option("wrap", win))
      assert.are.same("", win_option("statuscolumn", win))
      assert.are.same("no", win_option("signcolumn", win))
      assert.are.same("0", win_option("foldcolumn", win))
      assert.are.same(
        "Normal:HunkNotesHelpNormal,FloatBorder:HunkNotesHelpBorder,"
          .. "FloatTitle:HunkNotesHelpTitle,CursorLine:HunkNotesBrowserCursorLine",
        win_option("winhighlight", win))
      local help_buf = vim.api.nvim_win_get_buf(win)
      local found = {}
      for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(help_buf, -1, 0, -1, { details = true })) do
        if mark[4] and mark[4].hl_group then
          found[mark[4].hl_group] = true
        end
      end
      assert.is_true(found.HunkNotesHelpSection)
      assert.is_true(found.HunkNotesHelpKey)
      assert.is_true(found.HunkNotesHelpFooter)
      assert.is_nil(found.Title)
      assert.is_nil(found.Special)
      assert.is_nil(found.Comment)
    end

    vim.o.winborder = ""
    local rounded = open_help()
    local rounded_border = vim.api.nvim_win_get_config(rounded).border
    assert.are.same("╭", rounded_border[1])
    check_help(rounded)
    keyhelp.close()

    vim.o.winborder = "single"
    local single = open_help()
    local single_border = vim.api.nvim_win_get_config(single).border
    assert.are.same("┌", single_border[1])
    check_help(single)
    keyhelp.close()

    vim.o.winborder = old_winborder
    browser.reset()
    assert.is_false(keyhelp.is_open())
  end)
end)
