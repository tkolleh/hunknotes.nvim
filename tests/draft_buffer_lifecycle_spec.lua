-- draft_buffer_lifecycle_spec.lua — ephemeral draft buffers and exit paths.
--
-- Covers: fresh acwrite buffers per interaction, bufhidden=wipe, swap-before-
-- delete preserving every compose window, empty :w, save-on-leave for dirty
-- drafts (and silent close for empty/unchanged ones), failed leave saves,
-- q/list-wipeout abandonment, and draft survival across review close.

local browser = require("hunknotes.browser")
local config = require("hunknotes.config")
local h = require("tests.browser_helpers")
local keyhelp = require("hunknotes.util.keyhelp")
local session = require("hunknotes.session")
local storage = require("hunknotes.storage")
local store = require("hunknotes.store")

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

describe("hunknotes draft buffer lifecycle", function()
  local scope
  local messages
  local snapshots

  local function open_with_notes(notes, opts)
    opts = opts or {}
    store.reset()
    for _, note in ipairs(notes or {}) do
      assert(store.add(scope.key, note))
    end
    opts.load = opts.load or function(_, callback)
      callback(store.for_project(scope.key), nil)
    end
    opts.notify = opts.notify or function(message)
      messages[#messages + 1] = message
    end
    local opened, err = browser.open(scope, store.for_project(scope.key), opts)
    assert.is_nil(err)
    assert.is_not_nil(opened)
    return opened
  end

  local function destination(opened)
    vim.api.nvim_set_current_win(opened.list_win)
    vim.cmd("below split")
    local win = vim.api.nvim_get_current_win()
    vim.cmd("enew")
    vim.api.nvim_set_current_win(opened.list_win)
    return win
  end

  local function new_review(id)
    vim.cmd("tabnew")
    local tab = vim.api.nvim_get_current_tabpage()
    local left = vim.api.nvim_create_buf(false, true)
    local right = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(left, 0, -1, false, { "a1", "a2", "a3", "a4" })
    vim.api.nvim_buf_set_lines(right, 0, -1, false, { "b1", "b2", "b3", "b4" })
    vim.api.nvim_win_set_buf(0, left)
    local snapshot = {
      id = id,
      tabpage = tab,
      kind = "diff",
      git_root = "/repo",
      left_buf = left,
      right_buf = right,
      left_relpath = "a.lua",
      right_relpath = "a.lua",
    }
    snapshots[tab] = snapshot
    session.capture(tab, snapshot, scope)
    return tab, snapshot
  end

  local function dock_snapshot(tab)
    for _, dock in ipairs(browser.snapshot(scope).docks or {}) do
      if dock.review_tab == tab then
        return dock
      end
    end
    return nil
  end

  before_each(function()
    browser.reset()
    session.reset()
    store.reset()
    keyhelp.close()
    config.merge({})
    require("hunknotes").setup({})
    scope = h.scope("draft-lifecycle")
    pcall(storage.clear, scope.key)
    messages = {}
    snapshots = {}
    package.loaded["diffbandit"] = {
      get_session = function(tab)
        return snapshots[tab or vim.api.nvim_get_current_tabpage()]
      end,
      goto_file = function()
        return true
      end,
    }
  end)

  after_each(function()
    browser.reset()
    session.reset()
    store.reset()
    pcall(storage.clear, scope.key)
    package.loaded["diffbandit"] = nil
    vim.cmd("silent! tabonly")
    vim.cmd("silent! only")
  end)

  -- obligation: contract-signature.DraftBufferLifecycle.open_draft
  -- obligation: contract-signature.DraftBufferLifecycle.close_draft
  -- obligation: entity-fields.ComposeDraft
  -- obligation: entity-optional.ComposeDraft.editing_note
  -- obligation: derived.ComposeDraft.is_dirty
  -- obligation: invariant.OneLiveDraftPerBrowser
  it("creates a fresh acwrite draft per compose and wipes it on cancel", function()
    local existing = h.note(scope, "existing", 100)
    existing.text = "existing first\nexisting second"
    local opened = open_with_notes({ existing })

    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local first = browser.snapshot(scope).compose_buf
    assert.is_not_nil(first)
    assert.are.same("acwrite", vim.api.nvim_get_option_value("buftype", { buf = first }))
    assert.are.same("wipe", vim.api.nvim_get_option_value("bufhidden", { buf = first }))
    assert.are.same("hunknotes-compose", vim.api.nvim_get_option_value("filetype", { buf = first }))
    assert.is_true(vim.api.nvim_get_option_value("modifiable", { buf = first }))
    assert.are.same({ "" }, lines(first))
    assert.are.same(first, vim.api.nvim_win_get_buf(browser.snapshot(scope).compose_win))

    invoke(first, "<Esc>")
    vim.wait(20)
    local cancelled = browser.snapshot(scope)
    assert.is_nil(cancelled.state.draft)
    assert.is_nil(cancelled.compose_buf)
    assert.is_false(vim.api.nvim_buf_is_valid(first))
    assert.is_true(vim.api.nvim_win_is_valid(cancelled.compose_win))
    assert.are.same(cancelled.preview_buf, vim.api.nvim_win_get_buf(cancelled.compose_win))
    assert.are.same(1, store.count(scope.key))

    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "e")
    local second = browser.snapshot(scope).compose_buf
    assert.are_not.same(first, second)
    assert.are.same({ "existing first", "existing second" }, lines(second))
  end)

  -- obligation: invariant.ComposeWindow.DraftWindowShowsDraftBuffer
  -- obligation: invariant.ComposeWindow.IdleWindowShowsPreviewBuffer
  -- obligation: entity-fields.ComposeWindow
  -- obligation: entity-optional.ComposeWindow.review_tab
  -- obligation: rule-success.DockingBrowserToReviewWhileDrafting
  -- obligation: rule-entity-creation.DockingBrowserToReviewWhileDrafting.1
  it("swaps before deleting and keeps home plus dock compose windows alive", function()
    local existing = h.note(scope, "existing", 100)
    local opened = open_with_notes({ existing })
    local tab = new_review("draft-windows")
    assert(browser.dock(scope, tab))
    local dock = dock_snapshot(tab)
    assert.is_not_nil(dock)

    vim.api.nvim_set_current_win(dock.list_win)
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    assert.are.same(draft, vim.api.nvim_win_get_buf(opened.compose_win))
    assert.are.same(draft, vim.api.nvim_win_get_buf(dock.compose_win))

    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "kept alive" })
    vim.cmd("write")
    vim.wait(20)

    local saved = browser.snapshot(scope)
    assert.is_nil(saved.compose_buf)
    assert.is_true(vim.api.nvim_win_is_valid(opened.compose_win))
    assert.is_true(vim.api.nvim_win_is_valid(dock.compose_win))
    assert.are.same(saved.preview_buf, vim.api.nvim_win_get_buf(opened.compose_win))
    assert.are.same(saved.preview_buf, vim.api.nvim_win_get_buf(dock.compose_win))
    assert.are.same(2, store.count(scope.key))
  end)

  -- obligation: rule-failure.SavingNewDraft.4
  it("rejects an empty :w and keeps the draft live", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.cmd("write")
    vim.wait(20)

    local after = browser.snapshot(scope)
    assert.is_not_nil(after.state.draft)
    assert.are.same(draft, after.compose_buf)
    assert.are.same(draft, vim.api.nvim_win_get_buf(after.compose_win))
    assert.are.same(1, store.count(scope.key))
    assert.are.same("empty note", messages[#messages])
  end)

  -- obligation: rule-success.LeavingCleanDraftClosesSilently
  it("closes an empty draft on leave without a durable write", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) })
    local dest = destination(opened)
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    assert.is_not_nil(draft)

    vim.api.nvim_set_current_win(dest)
    vim.wait(20)
    local left = browser.snapshot(scope)
    assert.is_nil(left.state.draft)
    assert.is_nil(left.compose_buf)
    assert.are.same(1, store.count(scope.key))
    assert.are.same(dest, vim.api.nvim_get_current_win())
  end)

  -- obligation: rule-success.LeavingCleanDraftClosesSilently (unchanged edit)
  it("closes an unchanged edit on leave without bumping modified_at", function()
    local existing = h.note(scope, "existing", 100)
    existing.text = "unchanged body"
    local opened = open_with_notes({ existing })
    local dest = destination(opened)
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "e")
    assert.is_not_nil(browser.snapshot(scope).compose_buf)

    vim.api.nvim_set_current_win(dest)
    vim.wait(20)
    local left = browser.snapshot(scope)
    assert.is_nil(left.state.draft)
    local persisted = store.for_project(scope.key)[1]
    assert.are.same("unchanged body", persisted.text)
    assert.is_nil(persisted.modified_at)
    assert.are.same(dest, vim.api.nvim_get_current_win())
  end)

  -- obligation: rule-success.LeavingDraftSavesNewNote
  it("saves a dirty add on leave and keeps the author's destination focus", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) })
    local dest = destination(opened)
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "saved on leave", "second line" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    vim.api.nvim_set_current_win(dest)
    vim.wait(30)
    local left = browser.snapshot(scope)
    assert.is_nil(left.state.draft)
    assert.are.same(dest, vim.api.nvim_get_current_win())
    assert.are.same(2, store.count(scope.key))
    local saved = false
    for _, note in ipairs(store.for_project(scope.key)) do
      saved = saved or note.text == "saved on leave\nsecond line"
    end
    assert.is_true(saved)
  end)

  -- obligation: rule-success.LeavingDraftSavesEditedNote
  it("saves a dirty edit on leave and preserves identity", function()
    local existing = h.note(scope, "existing", 100)
    existing.text = "old body"
    local opened = open_with_notes({ existing })
    local dest = destination(opened)
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "e")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "new body" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    vim.api.nvim_set_current_win(dest)
    vim.wait(30)
    local left = browser.snapshot(scope)
    assert.is_nil(left.state.draft)
    local persisted = store.for_project(scope.key)[1]
    assert.are.same("new body", persisted.text)
    assert.are.same(existing.id, persisted.id)
    assert.are.same(existing.created_at, persisted.created_at)
    assert.is_not_nil(persisted.modified_at)
    assert.are.same(dest, vim.api.nvim_get_current_win())
  end)

  -- obligation: rule-failure.LeavingDraftSavesNewNote.1
  it("keeps a dirty draft open and reports a failed leave save", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) }, {
      add_target = function()
        return nil, "injected leave failure"
      end,
    })
    local dest = destination(opened)
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "must stay" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    vim.api.nvim_set_current_win(dest)
    vim.wait(30)
    local left = browser.snapshot(scope)
    assert.is_not_nil(left.state.draft)
    assert.are.same(draft, left.compose_buf)
    assert.are.same(draft, vim.api.nvim_win_get_buf(left.compose_win))
    assert.are.same(1, store.count(scope.key))
    assert.are.same("injected leave failure", messages[#messages])
    assert.are.same(dest, vim.api.nvim_get_current_win())
  end)

  -- obligation: rule-failure.LeavingDraftSavesNewNote.1
  it("keeps a failed leave-save draft when its home compose window closes", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) }, {
      add_target = function()
        return nil, "injected close failure"
      end,
    })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "must survive close" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    vim.api.nvim_win_close(browser.snapshot(scope).compose_win, true)
    vim.wait(50)

    local recovered = browser.snapshot(scope)
    assert.is_not_nil(recovered.state.draft)
    assert.are.same(draft, recovered.compose_buf)
    assert.is_true(vim.api.nvim_buf_is_valid(draft))
    assert.is_true(vim.api.nvim_win_is_valid(recovered.compose_win))
    assert.are.same(draft, vim.api.nvim_win_get_buf(recovered.compose_win))
    assert.are.same({ "must survive close" }, lines(draft))
    assert.are.same("wipe", vim.api.nvim_get_option_value("bufhidden", { buf = draft }))
    assert.is_true(vim.tbl_contains(messages, "injected close failure"))
    for _, message in ipairs(messages) do
      assert.is_nil(message:find("Invalid buffer id", 1, true))
    end
  end)

  -- obligation: rule-failure.LeavingDraftSavesNewNote.1
  it("keeps a failed leave-save draft when its dock compose window closes", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) }, {
      add_target = function()
        return nil, "injected dock close failure"
      end,
    })
    local tab = new_review("draft-close-recovery")
    local handed = assert(browser.review_opened(scope, tab))
    local dock = handed.docks[1]
    assert.is_not_nil(dock)

    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "dock draft survives" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    vim.api.nvim_win_close(dock.compose_win, true)
    vim.wait(80)

    local recovered = browser.snapshot(scope)
    local redocked = dock_snapshot(tab)
    assert.is_not_nil(redocked)
    assert.is_not_nil(recovered.state.draft)
    assert.are.same(draft, recovered.compose_buf)
    assert.is_true(vim.api.nvim_buf_is_valid(draft))
    assert.are.same(draft, vim.api.nvim_win_get_buf(redocked.compose_win))
    assert.are.same({ "dock draft survives" }, lines(draft))
    assert.is_true(vim.tbl_contains(messages, "injected dock close failure"))
    for _, message in ipairs(messages) do
      assert.is_nil(message:find("Invalid buffer id", 1, true))
    end
  end)

  -- obligation: rule-failure.LeavingDraftSavesNewNote.1
  it("rebuilds a failed draft after a non-current home compose close", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) }, {
      add_target = function()
        return nil, "injected close failure"
      end,
    })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "must survive close" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    vim.api.nvim_win_close(browser.snapshot(scope).compose_win, true)
    vim.wait(50)
    local recovered = browser.snapshot(scope)
    assert.is_true(vim.api.nvim_win_is_valid(recovered.compose_win))
    assert.are.same(recovered.compose_buf, vim.api.nvim_win_get_buf(recovered.compose_win))

    -- A non-current window close skips BufLeave and wipes the display copy.
    local message_count = #messages
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_close(recovered.compose_win, true)
    vim.wait(50)

    local rebuilt = browser.snapshot(scope)
    assert.is_not_nil(rebuilt.state.draft)
    assert.are.same("must survive close", rebuilt.state.draft.body)
    assert.is_true(vim.api.nvim_buf_is_valid(rebuilt.compose_buf))
    assert.is_true(vim.api.nvim_win_is_valid(rebuilt.compose_win))
    assert.are.same(rebuilt.compose_buf, vim.api.nvim_win_get_buf(rebuilt.compose_win))
    assert.are.same({ "must survive close" }, lines(rebuilt.compose_buf))
    assert.are.same(message_count, #messages)
  end)

  -- obligation: rule-failure.LeavingDraftSavesNewNote.1
  it("rebuilds a failed draft after a non-current dock compose close", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) }, {
      add_target = function()
        return nil, "injected dock close failure"
      end,
    })
    local tab = new_review("draft-close-recovery-2")
    local handed = assert(browser.review_opened(scope, tab))
    local dock = handed.docks[1]
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "dock draft survives" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    vim.api.nvim_win_close(dock.compose_win, true)
    vim.wait(80)
    local recovered = browser.snapshot(scope)
    local redocked = dock_snapshot(tab)
    assert.is_not_nil(redocked)
    assert.are.same(draft, recovered.compose_buf)
    assert.are.same(draft, vim.api.nvim_win_get_buf(redocked.compose_win))

    local message_count = #messages
    vim.api.nvim_set_current_win(redocked.list_win)
    vim.api.nvim_win_close(redocked.compose_win, true)
    vim.wait(80)

    local rebuilt = browser.snapshot(scope)
    local replacement = dock_snapshot(tab)
    assert.is_not_nil(replacement)
    assert.is_not_nil(rebuilt.state.draft)
    assert.are.same("dock draft survives", rebuilt.state.draft.body)
    assert.is_true(vim.api.nvim_buf_is_valid(rebuilt.compose_buf))
    assert.are.same(rebuilt.compose_buf, vim.api.nvim_win_get_buf(replacement.compose_win))
    assert.are.same({ "dock draft survives" }, lines(rebuilt.compose_buf))
    assert.are.same(message_count, #messages)
    for _, message in ipairs(messages) do
      assert.is_nil(message:find("Invalid buffer id", 1, true))
    end
  end)

  -- obligation: rule-success.ClosingReviewPreservesNotesBrowser
  it("reopens home after the last dock displaying a failed draft closes", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) }, {
      add_target = function()
        return nil, "injected stranded failure"
      end,
    })
    local tab = new_review("draft-stranded")
    assert(browser.dock(scope, tab))
    local dock = dock_snapshot(tab)

    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "stranded draft" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })
    assert.are.same(draft, vim.api.nvim_win_get_buf(opened.compose_win))

    -- Leaving the draft fails the save; the dock still displays the draft.
    vim.api.nvim_set_current_win(dock.list_win)
    vim.wait(30)
    assert.is_not_nil(browser.snapshot(scope).state.draft)
    vim.api.nvim_win_close(opened.compose_win, true)
    vim.wait(20)

    local closed = assert(browser.review_closed(scope, tab))
    assert.is_not_nil(closed.state.draft)
    vim.wait(60)

    local recovered = browser.snapshot(scope)
    assert.is_true(vim.api.nvim_buf_is_valid(recovered.compose_buf))
    assert.is_true(vim.api.nvim_win_is_valid(recovered.compose_win))
    assert.are.same(recovered.compose_buf, vim.api.nvim_win_get_buf(recovered.compose_win))
    assert.are.same({ "stranded draft" }, lines(recovered.compose_buf))
    for _, message in ipairs(messages) do
      assert.is_nil(message:find("Invalid buffer id", 1, true))
    end
  end)

  -- obligation: rule-success.CancellingCompose
  it("abandons a dirty draft with <Esc> without saving", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "e")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "discard me" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    invoke(draft, "<Esc>")
    local left = browser.snapshot(scope)
    assert.is_nil(left.state.draft)
    assert.are.same(1, store.count(scope.key))
    assert.are.same("note existing", store.for_project(scope.key)[1].text)
    assert.are.same(opened.list_win, vim.api.nvim_get_current_win())
  end)

  -- obligation: rule-success.ClosingNotesBrowser
  -- obligation: rule-success.DisposingNotesBrowser
  it("abandons a dirty draft when q closes the browser", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "abandon on close" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    invoke(draft, "q")
    local closed = browser.snapshot(scope)
    assert.are.same("closed", closed.state.lifecycle)
    assert.is_nil(closed.state.draft)
    assert.is_false(vim.api.nvim_buf_is_valid(draft))
    assert.are.same(1, store.count(scope.key))
  end)

  -- obligation: rule-success.WipingOutNotesBrowserList
  it("abandons a dirty draft when the list buffer is wiped out", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "abandon on wipeout" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    vim.api.nvim_buf_delete(opened.list_buf, { force = true })
    local closed = browser.snapshot(scope)
    assert.are.same("closed", closed.state.lifecycle)
    assert.is_false(vim.api.nvim_buf_is_valid(draft))
    assert.are.same(1, store.count(scope.key))
  end)

  -- obligation: rule-success.ClosingReviewPreservesNotesBrowser
  it("preserves a live draft hidden across review close and re-docks it", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) })
    local tab = new_review("draft-preserved")
    local handed = assert(browser.review_opened(scope, tab))
    local dock = handed.docks[1]
    assert.is_not_nil(dock)

    vim.api.nvim_set_current_win(dock.list_win)
    invoke(opened.list_buf, "i")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "survives review close" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })

    local closed = assert(browser.review_closed(scope, tab))
    assert.is_not_nil(closed.state.draft)
    assert.are.same("survives review close", closed.state.draft.body)
    assert.are.same(draft, closed.compose_buf)
    assert.is_true(vim.api.nvim_buf_is_valid(draft))
    assert.are.same("hide", vim.api.nvim_get_option_value("bufhidden", { buf = draft }))
    assert.are.same({}, vim.fn.win_findbuf(draft))
    assert.are.same(1, store.count(scope.key))

    local redocked = assert(browser.dock(scope, tab))
    assert.are.same(draft, redocked.compose_buf)
    local replacement = dock_snapshot(tab)
    assert.is_not_nil(replacement)
    assert.are.same(draft, vim.api.nvim_win_get_buf(replacement.compose_win))
    assert.are.same("wipe", vim.api.nvim_get_option_value("bufhidden", { buf = draft }))
    assert.are.same("survives review close", redocked.state.draft.body)
  end)

  -- contract invariant: ComposePaneHeader.DraftHeaderShowsModeAndTarget
  -- contract invariant: ComposePaneHeader.IdleHeaderShowsPreviewAndTarget
  it("switches the compose winbar from Preview to New/Edit and restores it", function()
    local existing = h.note(scope, "existing", 100)
    existing.text = "existing body"
    local opened = open_with_notes({ existing })
    local function preview_header()
      local current = browser.snapshot(scope)
      local selected = browser.selected_note(scope, current.list_win)
      return browser.compose_header(nil, selected)
    end

    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    assert.are.same("Preview: left line 4 a.lua", winbar(opened.compose_win))

    invoke(opened.list_buf, "i")
    local drafting = browser.snapshot(scope)
    assert.are.same("New note: left line 4 a.lua", winbar(drafting.compose_win))
    vim.api.nvim_buf_set_lines(drafting.compose_buf, 0, -1, false, { "saved from compose" })
    vim.cmd("write")
    vim.wait(30)
    local saved = browser.snapshot(scope)
    assert.is_nil(saved.state.draft)
    assert.are.same(preview_header(), winbar(saved.compose_win))
    assert.matches("^Preview", winbar(saved.compose_win))
    assert.are.same(2, store.count(scope.key))

    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "e")
    local editing = browser.snapshot(scope)
    assert.are.same("Edit note: left line 4 a.lua", winbar(editing.compose_win))
    invoke(editing.compose_buf, "<Esc>")
    vim.wait(20)
    local abandoned = browser.snapshot(scope)
    assert.is_nil(abandoned.state.draft)
    assert.are.same(preview_header(), winbar(abandoned.compose_win))
    assert.matches("^Preview", winbar(abandoned.compose_win))
  end)

  -- contract invariant: ComposePaneHeader.IdleHeaderShowsPreviewAndTarget
  -- obligation: rule-success.LeavingDraftSavesNewNote
  it("restores the preview winbar after a BufLeave save without stealing focus", function()
    local opened = open_with_notes({ h.note(scope, "existing", 100) })
    local dest = destination(opened)
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })

    invoke(opened.list_buf, "i")
    local drafting = browser.snapshot(scope)
    assert.are.same("New note: left line 4 a.lua", winbar(drafting.compose_win))
    vim.api.nvim_buf_set_lines(drafting.compose_buf, 0, -1, false, { "left via compose" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = drafting.compose_buf })

    vim.api.nvim_set_current_win(dest)
    vim.wait(30)
    local left = browser.snapshot(scope)
    assert.is_nil(left.state.draft)
    assert.are.same(dest, vim.api.nvim_get_current_win())
    local selected = browser.selected_note(scope, left.list_win)
    assert.are.same(browser.compose_header(nil, selected), winbar(left.compose_win))
    assert.matches("^Preview", winbar(left.compose_win))
    assert.are.same(2, store.count(scope.key))
  end)
end)
