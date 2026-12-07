local config = require("hunknotes.config")
local marks = require("hunknotes.marks")
local model = require("hunknotes.model")

describe("hunknotes.marks", function()
  local left_buf, right_buf

  before_each(function()
    config.merge({})
    marks.reset()
    left_buf = vim.api.nvim_create_buf(false, true)
    right_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(left_buf, 0, -1, false, { "a1", "a2", "a3", "a4", "a5" })
    vim.api.nvim_buf_set_lines(right_buf, 0, -1, false, { "b1", "b2", "b3", "b4", "b5" })
  end)

  after_each(function()
    marks.reset()
    config.merge({})
    vim.cmd("silent! only")
  end)

  local function snapshot()
    return { left_buf = left_buf, right_buf = right_buf, left_relpath = "f.lua", right_relpath = "f.lua" }
  end

  local function extmarks(bufnr)
    return vim.api.nvim_buf_get_extmarks(bufnr, marks.namespace(), 0, -1, { details = true })
  end

  local function rows(bufnr)
    local out = {}
    for _, mark in ipairs(extmarks(bufnr)) do
      out[#out + 1] = mark[2]
    end
    return out
  end

  -- obligation: contract-signature.DiffNoteMarkRendering.render_marks
  -- contract invariant: DiffNoteMarkRendering.LineAndRangeNotesMarkTargetLine
  -- obligation: config-default.mark_icon
  it("renders the default memo mark as end-of-line virtual text", function()
    local notes = {
      model.note("1", "alice", "left", model.target_line("f.lua", "left", 2)),
      model.note("2", "bob", "right", model.target_line("f.lua", "right", 4)),
    }
    marks.refresh(1, snapshot(), notes)

    local le = extmarks(left_buf)
    local re = extmarks(right_buf)
    assert.are.same(1, #le)
    assert.are.same(1, #re)
    assert.are.same(1, le[1][2]) -- row 1 == line 2
    assert.are.same(3, re[1][2]) -- row 3 == line 4
    assert.are.same("📝", le[1][4].virt_text[1][1])
    assert.are.same("eol", le[1][4].virt_text_pos)
    assert.are.same("📝", re[1][4].virt_text[1][1])
    assert.are.same("eol", re[1][4].virt_text_pos)
    assert.are.same("HunkNotesMark", le[1][4].virt_text[1][2])
  end)

  -- obligation: config-default.mark_icon
  it("renders a configured mark override", function()
    config.merge({ mark = "*" })
    local notes = {
      model.note("1", "alice", "left", model.target_line("f.lua", "left", 3)),
    }
    marks.refresh(1, snapshot(), notes)

    local le = extmarks(left_buf)
    assert.are.same(1, #le)
    assert.are.same("*", le[1][4].virt_text[1][1])
    assert.are.same("eol", le[1][4].virt_text_pos)
  end)

  -- contract invariant: DiffNoteMarkRendering.LineAndRangeNotesMarkTargetLine
  it("renders a resolved line note on its side", function()
    local resolved = model.note("1", "alice", "resolved", model.target_line("f.lua", "left", 2))
    resolved.resolved = true
    marks.refresh(1, snapshot(), { resolved })

    local le = extmarks(left_buf)
    assert.are.same(1, #le)
    assert.are.same(1, le[1][2])
    assert.are.same("📝", le[1][4].virt_text[1][1])
    assert.are.same("eol", le[1][4].virt_text_pos)
  end)

  it("renders left and right independently at the same line number", function()
    local notes = {
      model.note("1", "alice", "l", model.target_line("f.lua", "left", 3)),
      model.note("2", "bob", "r", model.target_line("f.lua", "right", 3)),
    }
    marks.refresh(1, snapshot(), notes)

    assert.are.same({ 2 }, rows(left_buf))
    assert.are.same({ 2 }, rows(right_buf))
  end)

  -- contract invariant: DiffNoteMarkRendering.LineAndRangeNotesMarkTargetLine
  it("renders a range note on its first line", function()
    local notes = {
      model.note("1", "alice", "r", model.target_range("f.lua", "left", 1, 3)),
    }
    marks.refresh(1, snapshot(), notes)
    assert.are.same({ 0 }, rows(left_buf)) -- row 0 == line 1
  end)

  -- contract invariant: DiffNoteMarkRendering.LineAndRangeNotesMarkTargetLine
  it("marks a range whose first line is in bounds when its end is past the buffer", function()
    local notes = {
      model.note("1", "alice", "r", model.target_range("f.lua", "left", 4, 99)),
    }
    marks.refresh(1, snapshot(), notes)
    assert.are.same({ 3 }, rows(left_buf)) -- row 3 == line 4
  end)

  it("does not render notes for a different file", function()
    local notes = {
      model.note("1", "alice", "other", model.target_line("other.lua", "left", 2)),
      model.note("2", "bob", "r", model.target_line("other.lua", "right", 2)),
    }
    marks.refresh(1, snapshot(), notes)
    assert.are.same({}, rows(left_buf))
    assert.are.same({}, rows(right_buf))
  end)

  -- contract invariant: DiffNoteMarkRendering.FileNotesAndOutOfBoundsLinesAreSkipped
  it("does not render file notes", function()
    local notes = {
      model.note("1", "alice", "f", model.target_file("f.lua")),
    }
    marks.refresh(1, snapshot(), notes)
    assert.are.same({}, rows(left_buf))
    assert.are.same({}, rows(right_buf))
  end)

  -- contract invariant: DiffNoteMarkRendering.FileNotesAndOutOfBoundsLinesAreSkipped
  it("skips lines beyond the buffer end", function()
    local notes = {
      model.note("1", "alice", "l", model.target_line("f.lua", "left", 99)),
      model.note("2", "bob", "r", model.target_range("f.lua", "right", 8, 10)),
    }
    marks.refresh(1, snapshot(), notes)
    assert.are.same({}, rows(left_buf))
    assert.are.same({}, rows(right_buf))
  end)

  it("clear removes all marks for a tab", function()
    local notes = {
      model.note("1", "alice", "l", model.target_line("f.lua", "left", 2)),
      model.note("2", "bob", "r", model.target_line("f.lua", "right", 4)),
    }
    marks.refresh(1, snapshot(), notes)
    marks.clear(1)
    assert.are.same({}, rows(left_buf))
    assert.are.same({}, rows(right_buf))
  end)

  -- contract invariant: DiffNoteMarkRendering.DiffPaneGutterAndOptionsUntouched
  it("leaves the pane window's gutter and alignment options untouched", function()
    local win = vim.api.nvim_open_win(left_buf, true, { split = "right" })
    local before_lines = vim.api.nvim_buf_get_lines(left_buf, 0, -1, false)
    local before = {
      signcolumn = "yes",
      number = true,
      relativenumber = true,
    }
    for name, value in pairs(before) do
      vim.api.nvim_set_option_value(name, value, { win = win })
    end

    local notes = {
      model.note("1", "alice", "l", model.target_line("f.lua", "left", 2)),
      model.note("2", "bob", "r", model.target_line("f.lua", "left", 4)),
    }
    marks.refresh(1, snapshot(), notes)

    for name, value in pairs(before) do
      assert.are.same(value, vim.api.nvim_get_option_value(name, { win = win }))
    end
    assert.are.same(before_lines, vim.api.nvim_buf_get_lines(left_buf, 0, -1, false))
    assert.are.same({ 1, 3 }, rows(left_buf))
    vim.api.nvim_win_close(win, true)
  end)
end)
