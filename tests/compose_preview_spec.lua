-- compose_preview_spec.lua — the persistent read-only preview buffer.
--
-- Covers: complete multiline text, header-row placeholder, following list
-- CursorMoved, freezing while a draft is live, config.browser.preview=false,
-- re-rendering after notes_changed, and set_lines only on a text change.

local browser = require("hunknotes.browser")
local config = require("hunknotes.config")
local h = require("tests.browser_helpers")
local keyhelp = require("hunknotes.util.keyhelp")
local model = require("hunknotes.model")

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

local function winbar(win)
  return vim.api.nvim_get_option_value("winbar", { win = win })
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
    vim.cmd("silent! tabonly")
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
  it("keeps the selected target header while the preview body is disabled", function()
    local older = h.note(scope, "disabled-older", 100,
      model.target_line("a.lua", "left", 2))
    older.text = "hidden older"
    local newer = h.note(scope, "disabled-newer", 200,
      model.target_range("b.lua", "right", 3, 6))
    newer.text = "hidden preview"
    local opened = open_with_notes({ older, newer }, { config = { preview = false } })

    assert.are.same("Preview: right range 3-6 b.lua", winbar(opened.compose_win))
    assert.are.same({ "No note selected" }, lines(opened.preview_buf))
    move(opened, 3)
    assert.are.same("Preview: left line 2 a.lua", winbar(opened.compose_win))
    assert.are.same({ "No note selected" }, lines(opened.preview_buf))
    move(opened, 1)
    assert.are.same("Preview", winbar(opened.compose_win))
    assert.are.same({ "No note selected" }, lines(opened.preview_buf))
    assert.are.same(opened.preview_buf, vim.api.nvim_win_get_buf(opened.compose_win))
  end)

  -- obligation: config-default.preview_enabled
  it("re-renders the selected body when preview is enabled without a cursor move", function()
    local note = h.note(scope, "toggle-preview", 100)
    note.text = "revealed after toggle"
    local opened = open_with_notes({ note }, { config = { preview = false } })
    assert.are.same("Preview: left line 4 a.lua", winbar(opened.compose_win))
    assert.are.same({ "No note selected" }, lines(opened.preview_buf))
    local selected_before = browser.selected_note(scope, opened.list_win)
    assert.is_not_nil(selected_before)

    local reopened, err = browser.open(scope, { note }, { config = { preview = true } })
    assert.is_nil(err)
    assert.is_not_nil(reopened)
    -- The same row stays selected: the effective enabled state alone must
    -- invalidate the preview cache and write the body back.
    local selected_after = browser.selected_note(scope, reopened.list_win)
    assert.are.same(selected_before.id, selected_after.id)
    assert.are.same({ "revealed after toggle" }, lines(reopened.preview_buf))
    assert.are.same("Preview: left line 4 a.lua", winbar(reopened.compose_win))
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

  -- obligation: contract-signature.ComposePaneHeader.compose_header
  -- contract invariant: ComposePaneHeader.DraftHeaderShowsModeAndTarget
  -- contract invariant: ComposePaneHeader.IdleHeaderShowsPreviewAndTarget
  it("builds the compose pane header for every draft and preview state", function()
    local file = model.target_file("lua/foo.lua")
    local line = model.target_line("lua/foo.lua", "right", 12)
    local range = model.target_range("lua/foo.lua", "left", 10, 14)

    assert.are.same("New note: file lua/foo.lua",
      browser.compose_header({ anchor = file }, nil))
    assert.are.same("New note: right line 12 lua/foo.lua",
      browser.compose_header({ anchor = line }, nil))
    assert.are.same("New note: left range 10-14 lua/foo.lua",
      browser.compose_header({ anchor = range }, nil))
    assert.are.same("Edit note: left range 10-14 lua/foo.lua",
      browser.compose_header({ anchor = range, editing_note = { target = range } }, nil))
    assert.are.same("Preview: right line 12 lua/foo.lua",
      browser.compose_header(nil, { target = line }))
    assert.are.same("Preview", browser.compose_header(nil, nil))
  end)

  -- contract invariant: ComposePaneHeader.IdleHeaderShowsPreviewAndTarget
  -- obligation: rule-success.RefreshingComposePreview
  it("updates the live winbar on list cursor movement", function()
    local older = h.note(scope, "older", 100, model.target_line("lua/older.lua", "left", 2))
    older.text = "older"
    local newer = h.note(scope, "newer", 200, model.target_range("lua/newer.lua", "right", 3, 6))
    newer.text = "newer"
    local opened = open_with_notes({ older, newer })

    assert.are.same("Preview: right range 3-6 lua/newer.lua", winbar(opened.compose_win))
    move(opened, 3)
    assert.are.same("Preview: left line 2 lua/older.lua", winbar(opened.compose_win))
    move(opened, 1)
    assert.are.same("Preview", winbar(opened.compose_win))
  end)

  -- obligation: rule-success.RefreshingPreviewAfterNotesChanged
  -- contract invariant: ComposePaneHeader.IdleHeaderShowsPreviewAndTarget
  it("updates the live winbar after a notes change", function()
    local note = h.note(scope, "changed", 100, model.target_line("lua/before.lua", "left", 2))
    note.text = "before"
    local opened = open_with_notes({ note })
    assert.are.same("Preview: left line 2 lua/before.lua", winbar(opened.compose_win))

    local changed = vim.deepcopy(note)
    changed.target = model.target_range("lua/after.lua", "right", 4, 8)
    changed.modified_at = 300
    assert.is_not_nil(browser.dispatch(scope, {
      kind = "notes_changed",
      notes = { changed },
      generation = opened.state.generation,
    }))
    assert.are.same("Preview: right range 4-8 lua/after.lua", winbar(opened.compose_win))
  end)

  -- contract invariant: ComposePaneHeader.HeaderEscapesStatuslineSyntax
  it("escapes % on the live winbar while the pure header stays literal", function()
    local note = h.note(scope, "percent", 100,
      model.target_line("lua/100%/foo.lua", "left", 2))
    note.text = "percent"
    local opened = open_with_notes({ note })

    assert.are.same("Preview: left line 2 lua/100%/foo.lua",
      browser.compose_header(nil, note))
    assert.are.same("Preview: left line 2 lua/100%%/foo.lua", winbar(opened.compose_win))

    invoke(opened.list_buf, "i")
    local drafting = browser.snapshot(scope)
    assert.is_not_nil(drafting.state.draft)
    assert.are.same("New note: left line 2 lua/100%%/foo.lua",
      winbar(drafting.compose_win))

    invoke(drafting.compose_buf, "<Esc>")
    vim.wait(20)
    assert.are.same("Preview: left line 2 lua/100%%/foo.lua", winbar(opened.compose_win))
  end)

  -- contract invariant: ComposePaneHeader.IdleHeaderShowsPreviewAndTarget
  -- obligation: rule-success.DockingBrowserToReview
  it("synchronizes the winbar across home and multiple dock compose windows", function()
    local older = h.note(scope, "home-older", 100, model.target_line("lua/a.lua", "left", 2))
    older.text = "older"
    local newer = h.note(scope, "home-newer", 200, model.target_range("lua/b.lua", "right", 3, 6))
    newer.text = "newer"
    local opened = open_with_notes({ older, newer })

    vim.cmd("tabnew")
    local first_tab = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local second_tab = vim.api.nvim_get_current_tabpage()
    assert(browser.dock(scope, first_tab))
    assert(browser.dock(scope, second_tab))

    local function dock_for(tab)
      for _, dock in ipairs(browser.snapshot(scope).docks) do
        if dock.review_tab == tab then
          return dock
        end
      end
      return nil
    end

    local first = assert(dock_for(first_tab))
    local second = assert(dock_for(second_tab))
    local function all_winbars()
      return {
        winbar(opened.compose_win),
        winbar(first.compose_win),
        winbar(second.compose_win),
      }
    end

    vim.api.nvim_set_current_win(second.list_win)
    vim.api.nvim_win_set_cursor(second.list_win, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    assert.are.same({
      "Preview: right range 3-6 lua/b.lua",
      "Preview: right range 3-6 lua/b.lua",
      "Preview: right range 3-6 lua/b.lua",
    }, all_winbars())

    vim.api.nvim_set_current_win(first.list_win)
    vim.api.nvim_win_set_cursor(first.list_win, { 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    assert.are.same({
      "Preview: left line 2 lua/a.lua",
      "Preview: left line 2 lua/a.lua",
      "Preview: left line 2 lua/a.lua",
    }, all_winbars())

    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    assert.are.same({ "Preview", "Preview", "Preview" }, all_winbars())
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
