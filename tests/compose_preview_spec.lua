-- compose_preview_spec.lua — the persistent read-only preview buffer.
--
-- Covers: complete multiline text, header-row placeholder, following list
-- CursorMoved, freezing while a draft is live, config.browser.preview=false,
-- re-rendering after notes_changed, and set_lines only on a text change.

local browser = require("hunknotes.browser")
local config = require("hunknotes.config")
local h = require("tests.browser_helpers")
local keyhelp = require("hunknotes.util.keyhelp")

local function invoke(buf, lhs)
  local callback = vim.api.nvim_buf_call(buf, function()
    local mapping = vim.fn.maparg(lhs, "n", false, true)
    assert.is_not_nil(mapping.callback)
    return mapping.callback
  end)
  return callback()
end

local function lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

describe("hunknotes compose preview", function()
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

  local function move(opened, row)
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
  end

  before_each(function()
    browser.reset()
    keyhelp.close()
    config.merge({})
    require("hunknotes").setup({})
    scope = h.scope("preview-scope")
  end)

  after_each(function()
    browser.reset()
    keyhelp.close()
  end)

  -- obligation: contract-signature.ComposePreviewRendering.preview_text
  -- obligation: entity-fields.ComposePreview
  -- obligation: entity-optional.ComposePreview.shown_note
  -- obligation: invariant.ComposePreview.PreviewNoteBelongsToProject
  -- obligation: invariant.ComposeWindow.IdleWindowShowsPreviewBuffer
  -- obligation: invariant.OnePreviewPerBrowser
  it("renders the highlighted note's complete multiline text in a read-only buffer", function()
    local note = h.note(scope, "full", 100)
    note.text = "first line\nsecond line\nthird line"
    local opened = open_with_notes({ note })

    assert.is_true(vim.api.nvim_buf_is_valid(opened.preview_buf))
    assert.is_nil(opened.compose_buf)
    assert.are.same(opened.preview_buf, vim.api.nvim_win_get_buf(opened.compose_win))
    assert.are.same("nofile", vim.api.nvim_get_option_value("buftype", { buf = opened.preview_buf }))
    assert.are.same("hide", vim.api.nvim_get_option_value("bufhidden", { buf = opened.preview_buf }))
    assert.are.same("hunknotes-preview",
      vim.api.nvim_get_option_value("filetype", { buf = opened.preview_buf }))
    assert.is_false(vim.api.nvim_get_option_value("modifiable", { buf = opened.preview_buf }))
    assert.are.same({ "first line", "second line", "third line" }, lines(opened.preview_buf))
  end)

  -- obligation: entity-optional.ComposePreview.shown_note
  -- obligation: rule-success.RefreshingComposePreview
  it("follows the list cursor and shows the placeholder on the header row", function()
    local note = h.note(scope, "follow", 100)
    note.text = "one\ntwo"
    local opened = open_with_notes({ note })
    assert.are.same({ "one", "two" }, lines(opened.preview_buf))

    move(opened, 1)
    assert.are.same({ "No note selected" }, lines(opened.preview_buf))

    move(opened, 2)
    assert.are.same({ "one", "two" }, lines(opened.preview_buf))
    assert.is_false(vim.api.nvim_get_option_value("modifiable", { buf = opened.preview_buf }))
  end)

  -- obligation: rule-success.RefreshingComposePreview
  -- obligation: invariant.ComposeWindow.DraftWindowShowsDraftBuffer
  it("freezes while a draft is live and resumes from the current row after close", function()
    local older = h.note(scope, "older", 100)
    older.text = "older first\nolder second"
    local newer = h.note(scope, "newer", 200)
    newer.text = "newer text"
    local opened = open_with_notes({ older, newer })
    assert.are.same({ "newer text" }, lines(opened.preview_buf))

    move(opened, 3)
    assert.are.same({ "older first", "older second" }, lines(opened.preview_buf))

    invoke(opened.list_buf, "i")
    local drafting = browser.snapshot(scope)
    assert.is_not_nil(drafting.state.draft)
    assert.are.same(drafting.compose_buf, vim.api.nvim_win_get_buf(drafting.compose_win))

    -- Programmatic list movement while the draft window owns focus: the
    -- preview must not re-render over the frozen draft state.
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    assert.are.same({ "older first", "older second" }, lines(opened.preview_buf))

    invoke(drafting.compose_buf, "<Esc>")
    assert.are.same({ "newer text" }, lines(opened.preview_buf))
    assert.are.same(opened.preview_buf, vim.api.nvim_win_get_buf(opened.compose_win))
  end)

  -- obligation: config-default.preview_enabled
  -- obligation: rule-failure.RefreshingComposePreview.1
  it("renders the placeholder at rest when browser.preview is disabled", function()
    local note = h.note(scope, "disabled", 100)
    note.text = "hidden preview"
    local opened = open_with_notes({ note }, { config = { preview = false } })

    assert.are.same({ "No note selected" }, lines(opened.preview_buf))
    move(opened, 2)
    assert.are.same({ "No note selected" }, lines(opened.preview_buf))
    assert.are.same(opened.preview_buf, vim.api.nvim_win_get_buf(opened.compose_win))
  end)

  -- obligation: rule-success.RefreshingPreviewAfterNotesChanged
  it("re-renders the shown note after a project-wide notes change", function()
    local note = h.note(scope, "refresh", 100)
    note.text = "before"
    local opened = open_with_notes({ note })
    assert.are.same({ "before" }, lines(opened.preview_buf))

    local changed = vim.deepcopy(note)
    changed.text = "after first\nafter second"
    changed.modified_at = 300
    local result, err = browser.dispatch(scope, {
      kind = "notes_changed",
      notes = { changed },
      generation = opened.state.generation,
    })
    assert.is_nil(err)
    assert.is_not_nil(result)
    assert.are.same({ "after first", "after second" }, lines(opened.preview_buf))
  end)

  -- obligation: rule-success.RefreshingPreviewAfterNotesChanged
  it("re-renders when notes_changed carries new text with an unchanged timestamp", function()
    local note = h.note(scope, "stale-key", 100)
    note.text = "before"
    local opened = open_with_notes({ note })
    assert.are.same({ "before" }, lines(opened.preview_buf))

    local changed = vim.deepcopy(note)
    changed.text = "after first\nafter second"
    -- created_at and modified_at stay identical: the preview must trust the
    -- notes change, not only the id + timestamp cache key.
    local result, err = browser.dispatch(scope, {
      kind = "notes_changed",
      notes = { changed },
      generation = opened.state.generation,
    })
    assert.is_nil(err)
    assert.is_not_nil(result)
    assert.are.same({ "after first", "after second" }, lines(opened.preview_buf))
  end)

  it("skips set_lines when the highlighted note and text are unchanged", function()
    local older = h.note(scope, "older", 100)
    older.text = "older text"
    local newer = h.note(scope, "newer", 200)
    newer.text = "newer text"
    local opened = open_with_notes({ older, newer })

    local original_set_lines = vim.api.nvim_buf_set_lines
    local writes = 0
    local ok, err = pcall(function()
      vim.api.nvim_buf_set_lines = function(buf, ...)
        if buf == opened.preview_buf then
          writes = writes + 1
        end
        return original_set_lines(buf, ...)
      end
      move(opened, 2)
      vim.wait(10)
      assert.are.same(0, writes)
      move(opened, 3)
      vim.wait(10)
      assert.are.same(1, writes)
      assert.are.same({ "older text" }, lines(opened.preview_buf))
    end)
    vim.api.nvim_buf_set_lines = original_set_lines
    assert.is_true(ok, err)
  end)

  it("carries General browser mappings but no compose mappings", function()
    local opened = open_with_notes({ h.note(scope, "keys", 100) })
    local sections = keyhelp.sections(opened.preview_buf)
    assert.are.same({ "General" }, vim.tbl_map(function(section)
      return section.name
    end, sections))

    local descs = {}
    for _, section in ipairs(sections) do
      for _, row in ipairs(section.rows) do
        descs[#descs + 1] = row.desc
      end
    end
    assert.is_true(vim.tbl_contains(descs, "Close the notes browser"))
    assert.is_true(vim.tbl_contains(descs, "Show this key help"))
  end)
end)
