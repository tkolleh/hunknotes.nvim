local browser = require("hunknotes.browser")
local config = require("hunknotes.config")
local h = require("tests.browser_helpers")
local keyhelp = require("hunknotes.util.keyhelp")

local function immediate_loader(notes, on_load)
  return function(_, callback)
    if on_load then
      on_load()
    end
    callback(vim.deepcopy(notes), nil)
  end
end

local function open_with_notes(scope, notes, opts)
  opts = opts or {}
  opts.load = opts.load or immediate_loader(notes)
  local opened, err = browser.open(scope, notes, opts)
  assert.is_nil(err)
  assert.is_not_nil(opened)
  return opened
end

local function find_extmark(buf, ns, row, group)
  local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  for _, mark in ipairs(marks) do
    if mark[2] == row and mark[4] and mark[4].hl_group == group then
      return mark
    end
  end
  return nil
end

describe("hunknotes.browser Neovim runtime", function()
  local scope

  before_each(function()
    browser.reset()
    keyhelp.close()
    config.merge({})
    require("hunknotes").setup({})
    scope = h.scope("runtime-scope")
  end)

  after_each(function()
    browser.reset()
    keyhelp.close()
  end)

  it("creates list and preview splits with positional, value-copy selection", function()
    local older = h.note(scope, "older", 100)
    local newer = h.note(scope, "newer", 200)
    local opened = open_with_notes(scope, { older, newer })

    assert.is_true(vim.api.nvim_buf_is_valid(opened.list_buf))
    assert.is_true(vim.api.nvim_buf_is_valid(opened.preview_buf))
    assert.is_nil(opened.compose_buf)
    assert.is_true(vim.api.nvim_win_is_valid(opened.list_win))
    assert.is_true(vim.api.nvim_win_is_valid(opened.compose_win))
    assert.is_false(vim.api.nvim_get_option_value("modifiable", { buf = opened.list_buf }))
    assert.is_false(vim.api.nvim_get_option_value("modifiable", { buf = opened.preview_buf }))
    assert.are.same("nofile", vim.api.nvim_get_option_value("buftype", { buf = opened.preview_buf }))
    assert.are.same("hunknotes-preview",
      vim.api.nvim_get_option_value("filetype", { buf = opened.preview_buf }))
    assert.are.same("hide", vim.api.nvim_get_option_value("bufhidden", { buf = opened.list_buf }))
    assert.are.same("hide", vim.api.nvim_get_option_value("bufhidden", { buf = opened.preview_buf }))
    assert.are.same(opened.preview_buf, vim.api.nvim_win_get_buf(opened.compose_win))
    assert.are.same({ "note newer" }, vim.api.nvim_buf_get_lines(opened.preview_buf, 0, -1, false))

    local lines = vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false)
    assert.are.same("HunkNotes (2)", lines[1])
    local width = vim.api.nvim_win_get_width(opened.list_win)
    assert.are.same(browser.row_text(newer, width), lines[2])
    assert.are.same(browser.row_text(older, width), lines[3])
    assert.are.same(2, vim.api.nvim_win_get_cursor(opened.list_win)[1])

    local selected, select_err = browser.selected_note(scope, opened.list_win)
    assert.is_nil(select_err)
    assert.are.same("newer", selected.id)
    selected.text = "caller mutation"
    local again = browser.selected_note(scope, opened.list_win)
    assert.are.same("note newer", again.text)

    vim.api.nvim_win_set_cursor(opened.list_win, { 1, 0 })
    assert.is_nil(browser.selected_note(scope, opened.list_win))
    vim.api.nvim_win_set_cursor(opened.list_win, { 3, 0 })
    assert.are.same("older", browser.selected_note(scope, opened.list_win).id)
  end)

  it("does not load or fully render on CursorMoved or BufEnter", function()
    local note = h.note(scope, "a", 100)
    local loads = 0
    local opened = open_with_notes(scope, { note }, {
      load = immediate_loader({ note }, function()
        loads = loads + 1
      end),
    })
    assert.are.same(1, loads)

    local before = vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false)
    local tick = vim.api.nvim_buf_get_changedtick(opened.list_buf)
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    vim.api.nvim_exec_autocmds("BufEnter", { buffer = opened.list_buf })
    vim.wait(20)

    assert.are.same(1, loads)
    assert.are.same(before, vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false))
    assert.are.same(tick, vim.api.nvim_buf_get_changedtick(opened.list_buf))
  end)

  it("focuses an existing browser without new buffers or a durable reload", function()
    local note = h.note(scope, "a", 100)
    local loads = 0
    local opts = {
      load = immediate_loader({ note }, function()
        loads = loads + 1
      end),
    }
    local opened = open_with_notes(scope, { note }, opts)
    vim.api.nvim_set_current_win(opened.compose_win)

    local focused, err = browser.open(scope, nil, opts)
    assert.is_nil(err)
    assert.are.same(opened.list_buf, focused.list_buf)
    assert.are.same(opened.preview_buf, focused.preview_buf)
    assert.is_nil(focused.compose_buf)
    assert.are.same(opened.list_win, vim.api.nvim_get_current_win())
    assert.are.same(1, loads)
  end)

  it("truncates complete rows by display width, including Unicode and tiny widths", function()
    local note = h.note(scope, "unicode", 100)
    note.text = "first\nsecond 界🙂"
    local row = browser.row_text(note, 80)
    assert.is_nil(row:find("\n", 1, true))
    assert.is_not_nil(row:find("first second", 1, true))
    assert.are.same("", browser.row_text(note, 0))
    assert.are.same(".", browser.row_text(note, 1))
    assert.are.same("..", browser.row_text(note, 2))
    assert.are.same("...", browser.row_text(note, 3))

    for _, width in ipairs({ 4, 5, 12, 25, 40 }) do
      local truncated = browser.row_text(note, width)
      assert.is_true(vim.fn.strdisplaywidth(truncated) <= width)
      assert.is_true(vim.fn.strchars(truncated) > 0)
    end
  end)

  it("renders each note's own origin sha in the list even when it differs from the viewer scope", function()
    local scope = h.scope()
    local mine = h.note(scope, "mine", 300)
    local other_branch = h.note(scope, "other-branch", 200)
    other_branch.branch_name = "feature"
    other_branch.commit_sha = "7777aaa"
    other_branch.commit_oid = string.rep("7", 40)
    local no_origin = h.note(scope, "no-origin", 100)
    no_origin.branch_name = nil
    no_origin.commit_sha = nil
    no_origin.commit_oid = nil
    local opened = open_with_notes(scope, { mine, other_branch, no_origin })

    local lines = vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false)
    assert.is_not_nil(lines[2]:find(scope.commit_sha, 1, true))
    assert.is_not_nil(lines[3]:find("7777aaa", 1, true))
    assert.is_nil(lines[3]:find(scope.commit_sha, 1, true))
    assert.is_not_nil(lines[4]:find("(?)", 1, true))
  end)

  it("paints resolved rows with byte-correct HunkNotesResolved extmarks", function()
    local note = h.note(scope, "resolved", 100)
    note.text = "é🙂 resolved"
    note.resolved = true
    local opened = open_with_notes(scope, { note })
    local lines = vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false)
    local mark = find_extmark(opened.list_buf, opened.ns, 1, "HunkNotesResolved")

    assert.is_not_nil(mark)
    assert.are.same(0, mark[3])
    assert.are.same(#lines[2], mark[4].end_col)
    local hl = vim.api.nvim_get_hl(0, { name = "HunkNotesResolved", link = false })
    assert.is_true(hl.strikethrough)
  end)

  it("guards stale loads within a generation and preserves projection on failure", function()
    local cached = h.note(scope, "cached", 100)
    local fresh = h.note(scope, "fresh", 200)
    local replacement = h.note(scope, "replacement", 300)
    local callbacks = {}
    local messages = {}
    local opened = open_with_notes(scope, { cached }, {
      load = function(_, callback)
        callbacks[#callbacks + 1] = callback
      end,
      notify = function(message)
        messages[#messages + 1] = message
      end,
    })
    assert.are.same(1, opened.load_seq)

    local reloaded, reload_err = browser.dispatch(scope, { kind = "reload" })
    assert.is_nil(reload_err)
    assert.are.same(2, reloaded.load_seq)
    callbacks[1]({ replacement }, nil)
    assert.are.same("cached", browser.snapshot(scope).state.ordered_notes[1].id)

    callbacks[2]({ fresh }, nil)
    assert.are.same("fresh", browser.snapshot(scope).state.ordered_notes[1].id)

    browser.dispatch(scope, { kind = "reload" })
    callbacks[3](nil, "read failed")
    assert.are.same("fresh", browser.snapshot(scope).state.ordered_notes[1].id)
    assert.is_not_nil(vim.api.nvim_buf_get_lines(opened.list_buf, 1, 2, false)[1]:find("note fresh", 1, true))
    assert.are.same("read failed", messages[#messages])
  end)

  it("shares idempotent close and BufWipeout disposal and invalidates old loads", function()
    local note = h.note(scope, "a", 100)
    local callbacks = {}
    local opts = {
      load = function(_, callback)
        callbacks[#callbacks + 1] = callback
      end,
    }
    local first = open_with_notes(scope, { note }, opts)
    assert.are.same(1, first.state.generation)
    local old_list = first.list_buf
    local old_preview = first.preview_buf

    local closed = browser.close(scope)
    assert.are.same("closed", closed.state.lifecycle)
    assert.are.same(2, closed.state.generation)
    assert.is_false(vim.api.nvim_buf_is_valid(old_list))
    assert.is_false(vim.api.nvim_buf_is_valid(old_preview))
    assert.are.same(2, browser.close(scope).state.generation)

    local reopened = browser.open(scope, { note }, opts)
    assert.are.same(3, reopened.state.generation)
    assert.is_true(vim.api.nvim_buf_is_valid(reopened.list_buf))
    callbacks[1]({ h.note(scope, "stale", 999) }, nil)
    assert.are.same("a", browser.snapshot(scope).state.ordered_notes[1].id)

    local list_to_wipe = reopened.list_buf
    local preview_to_wipe = reopened.preview_buf
    vim.api.nvim_buf_delete(list_to_wipe, { force = true })
    local wiped = browser.snapshot(scope)
    assert.are.same("closed", wiped.state.lifecycle)
    assert.are.same(4, wiped.state.generation)
    assert.is_false(vim.api.nvim_buf_is_valid(preview_to_wipe))
    assert.are.same(4, browser.close(scope).state.generation)
  end)

  it("restores read-only state and the old projection after a render error", function()
    local cached = h.note(scope, "cached", 100)
    local changed = h.note(scope, "changed", 200)
    local opened = open_with_notes(scope, { cached })
    local before = vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false)
    local original_set_extmark = vim.api.nvim_buf_set_extmark
    local fail_once = true
    vim.api.nvim_buf_set_extmark = function(...)
      if fail_once then
        fail_once = false
        error("paint failed")
      end
      return original_set_extmark(...)
    end

    local result, err = browser.dispatch(scope, { kind = "notes_changed", notes = { changed } })
    vim.api.nvim_buf_set_extmark = original_set_extmark

    assert.is_nil(result)
    assert.is_not_nil(err:find("paint failed", 1, true))
    assert.are.same("cached", browser.snapshot(scope).state.ordered_notes[1].id)
    assert.are.same(before, vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false))
    assert.is_false(vim.api.nvim_get_option_value("modifiable", { buf = opened.list_buf }))
  end)

  it("commits confirmed reset only after durable success", function()
    local note = h.note(scope, "keep", 100)
    local should_clear = false
    local opened = open_with_notes(scope, { note }, {
      clear_project = function()
        if not should_clear then
          return nil, "clear failed"
        end
        return true
      end,
    })

    local failed, clear_err = browser.dispatch(scope, { kind = "clear_confirmed" })
    assert.is_nil(failed)
    assert.are.same("clear failed", clear_err)
    assert.are.same("keep", browser.snapshot(scope).state.ordered_notes[1].id)

    should_clear = true
    local cleared, success_err = browser.dispatch(scope, { kind = "clear_confirmed" })
    assert.is_nil(success_err)
    assert.are.same({}, cleared.state.ordered_notes)
    assert.are.same("No notes", vim.api.nvim_buf_get_lines(opened.list_buf, 1, 2, false)[1])
  end)

  it("shows only live mappings in keyhelp, including remaps and disabled keys", function()
    local opened = open_with_notes(scope, {})
    local helped, help_err = browser.dispatch(scope, { kind = "help" })
    assert.is_nil(help_err)
    assert.is_not_nil(helped)
    assert.is_true(keyhelp.is_open())
    keyhelp.close()

    vim.keymap.del("n", "R", { buffer = opened.list_buf })
    vim.keymap.set("n", "X", function() end, keyhelp.opts(opened.list_buf,
      "Browser", "Reload notes from storage", { buffer = opened.list_buf }))
    local sections = keyhelp.sections(opened.list_buf)
    local found_x, found_r, found_add = false, false, false
    for _, section in ipairs(sections) do
      for _, row in ipairs(section.rows) do
        found_x = found_x or row.keys == "X"
        found_r = found_r or row.keys == "R"
        found_add = found_add or row.desc:find("Add note", 1, true) ~= nil
      end
    end
    assert.is_true(found_x)
    assert.is_false(found_r)
    assert.is_false(found_add)

    vim.keymap.del("n", "X", { buffer = opened.list_buf })
    for _, section in ipairs(keyhelp.sections(opened.list_buf)) do
      for _, row in ipairs(section.rows) do
        assert.are_not.same("Reload notes from storage", row.desc)
      end
    end
  end)

  it("dispatches detail state and exposes the required browser defaults", function()
    local opened = open_with_notes(scope, {})
    assert.is_false(opened.state.detail_visible)
    local toggled, err = browser.dispatch(scope, { kind = "toggle_detail" })
    assert.is_nil(err)
    assert.is_true(toggled.state.detail_visible)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    assert.is_nil(browser.selected_note(scope, opened.list_win))

    assert.is_true(config.defaults.browser.dock)
    assert.is_true(config.defaults.browser.follow)
    assert.are.same(150, config.defaults.browser.follow_debounce_ms)
    assert.is_true(config.defaults.browser.preview)
  end)

  it("rejects future events instead of returning plausible stubs", function()
    local result, err = browser.transition(h.open(scope), { kind = "compose_at_note" })
    assert.is_nil(result)
    assert.is_not_nil(err)
    assert.is_true(err ~= "")
  end)
end)
