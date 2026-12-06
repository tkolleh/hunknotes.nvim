local browser = require("hunknotes.browser")
local config = require("hunknotes.config")
local h = require("tests.browser_helpers")
local model = require("hunknotes.model")
local notes = require("hunknotes.notes")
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

local function save_compose(opened, lines)
  local snapshot = browser.snapshot(opened.state.scope)
  vim.api.nvim_set_current_win(opened.compose_win)
  vim.api.nvim_buf_set_lines(snapshot.compose_buf, 0, -1, false, lines)
  vim.cmd("write")
  vim.wait(20)
end

describe("hunknotes browser Stage 4 runtime", function()
  local scope
  local messages

  before_each(function()
    browser.reset()
    session.reset()
    store.reset()
    config.merge({})
    require("hunknotes").setup({})
    scope = h.scope("stage4-runtime")
    messages = {}
  end)

  after_each(function()
    browser.reset()
    store.reset()
    storage.clear(scope.key)
  end)

  local function open_with_notes(list, opts)
    opts = opts or {}
    store.reset()
    for _, note in ipairs(list) do
      assert.is_not_nil(store.add(scope.key, note))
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

  it("installs real list maps and saves a multiline note through :w", function()
    local existing = h.note(scope, "existing", 100)
    local refreshes = 0
    local opened = open_with_notes({ existing }, {
      refresh_marks = function()
        refreshes = refreshes + 1
      end,
    })

    -- Dock into a captured review so the compose add carries the review
    -- origin (the home-browser path leaves origin absent by design).
    local tab = vim.api.nvim_get_current_tabpage()
    session.capture(tab, {
      id = "stage4-review",
      tabpage = tab,
      kind = "diff",
      git_root = "/repo",
    }, scope)
    assert(browser.dock(scope, tab))
    local dock = browser.snapshot(scope).docks[1]
    assert.is_not_nil(dock)

    for _, lhs in ipairs({ "i", "e", "d", "<CR>", "<Space>", "p" }) do
      local mapping = vim.api.nvim_buf_call(opened.list_buf, function()
        return vim.fn.maparg(lhs, "n", false, true)
      end)
      assert.is_not_nil(mapping.lhs)
      assert.is_not_nil(mapping.callback)
      assert.matches("HunkNotes: ", mapping.desc)
    end

    vim.api.nvim_set_current_win(dock.list_win)
    vim.api.nvim_win_set_cursor(dock.list_win, { 2, 0 })
    invoke(opened.list_buf, "i")
    local drafting = browser.snapshot(scope)
    assert.are.same(existing.target, drafting.state.draft.anchor)
    -- Compose focuses the dock's own compose window.
    local dock_compose = browser.snapshot(scope).docks[1].compose_win
    assert.are.same(dock_compose, vim.api.nvim_get_current_win())

    vim.api.nvim_set_current_win(dock_compose)
    vim.api.nvim_buf_set_lines(drafting.compose_buf, 0, -1, false, { "first line", "second line" })
    vim.cmd("write")
    vim.wait(20)
    local saved = browser.snapshot(scope)
    assert.is_nil(saved.state.draft)
    assert.is_nil(saved.compose_buf)
    assert.are.same(2, store.count(scope.key))
    assert.is_true(vim.wait(100, function()
      return vim.api.nvim_get_current_win() == dock.list_win
    end))
    assert.are.same(saved.preview_buf, vim.api.nvim_win_get_buf(dock_compose))
    assert.are.same(1, refreshes)

    local added = store.for_project(scope.key)[1]
    assert.are.same("first line\nsecond line", added.text)
    assert.are.same(existing.target, added.target)
    assert.are.same(scope.key, added.scope)
    assert.is_nil(added.modified_at)
    assert.is_false(added.resolved)
    -- New notes stamp the dock's review origin on the pure note and the
    -- durable write; origin is informational and never keys storage.
    assert.are.same(scope.branch_name, added.branch_name)
    assert.are.same(scope.commit_oid, added.commit_oid)
    assert.are.same(scope.commit_sha, added.commit_sha)
  end)

  it("captures the fallback diff target before compose takes focus", function()
    local opened
    local calls = 0
    opened = open_with_notes({}, {
      context = { tabpage = 1, engine_session_id = "review-1" },
      resolve_target = function(context)
        calls = calls + 1
        assert.are.same("review-1", context.engine_session_id)
        assert.are.same(opened.list_buf, vim.api.nvim_get_current_buf())
        return model.target_line("b.lua", "right", 7)
      end,
    })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })

    invoke(opened.list_buf, "i")
    assert.are.same(1, calls)
    assert.are.same(model.target_line("b.lua", "right", 7), browser.snapshot(scope).state.draft.anchor)
    assert.are.same(opened.compose_win, vim.api.nvim_get_current_win())
  end)

  it("retains an edit draft on empty save and persists only body and modified_at", function()
    local existing = h.note(scope, "existing", 100)
    existing.text = "old first\nold second"
    local opened = open_with_notes({ existing })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })
    invoke(opened.list_buf, "e")
    local draft = browser.snapshot(scope).compose_buf
    assert.are.same(existing.text, browser.snapshot(scope).state.draft.body)

    save_compose(opened, { "" })
    assert.is_not_nil(browser.snapshot(scope).state.draft)
    assert.are.same(existing.text, store.for_project(scope.key)[1].text)
    assert.is_true(vim.api.nvim_get_option_value("modified", { buf = draft }))
    assert.are.same("hunknotes.browser: empty note", messages[#messages])

    save_compose(opened, { "new first", "new second" })
    local updated = store.for_project(scope.key)[1]
    assert.are.same("new first\nnew second", updated.text)
    assert.are.same(existing.created_at, updated.created_at)
    assert.are.same(existing.target, updated.target)
    assert.is_not_nil(updated.modified_at)
    assert.is_nil(browser.snapshot(scope).state.draft)
    -- Edit preserves origin fields.
    assert.are.same(existing.branch_name, updated.branch_name)
    assert.are.same(existing.commit_oid, updated.commit_oid)
    assert.are.same(existing.commit_sha, updated.commit_sha)
  end)

  it("cancels with normal-mode Esc without calling storage", function()
    local existing = h.note(scope, "existing", 100)
    local update_calls = 0
    local opened = open_with_notes({ existing }, {
      update = function()
        update_calls = update_calls + 1
      end,
    })
    vim.api.nvim_set_current_win(opened.list_win)
    invoke(opened.list_buf, "e")
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "discard me" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft })
    assert.are.same("discard me", browser.snapshot(scope).state.draft.body)

    invoke(draft, "<Esc>")
    assert.are.same(0, update_calls)
    assert.is_nil(browser.snapshot(scope).state.draft)
    assert.are.same(existing.text, store.for_project(scope.key)[1].text)
    assert.are.same(opened.list_win, vim.api.nvim_get_current_win())
  end)

  it("preserves draft, projection, and cache when add/update writes fail", function()
    local existing = h.note(scope, "existing", 100)
    local opened = open_with_notes({ existing }, {
      add_target = function()
        return nil, "injected add failure"
      end,
      update = function()
        return nil, "injected update failure"
      end,
    })

    vim.api.nvim_set_current_win(opened.list_win)
    invoke(opened.list_buf, "i")
    save_compose(opened, { "not durable" })
    assert.is_not_nil(browser.snapshot(scope).state.draft)
    assert.are.same(1, #browser.snapshot(scope).state.ordered_notes)
    assert.are.same(1, store.count(scope.key))
    assert.are.same({ "not durable" },
      vim.api.nvim_buf_get_lines(browser.snapshot(scope).compose_buf, 0, -1, false))
    assert.are.same("injected add failure", messages[#messages])

    browser.dispatch(scope, { kind = "cancel" })
    vim.api.nvim_set_current_win(opened.list_win)
    invoke(opened.list_buf, "e")
    save_compose(opened, { "also not durable" })
    assert.is_not_nil(browser.snapshot(scope).state.draft)
    assert.are.same(existing.text, store.for_project(scope.key)[1].text)
    assert.are.same("injected update failure", messages[#messages])
  end)

  it("rejects duplicate ids before the durable adapter can run", function()
    local existing = h.note(scope, "existing", 100)
    local add_calls = 0
    local opened = open_with_notes({ existing }, {
      add_target = function()
        add_calls = add_calls + 1
      end,
    })
    vim.api.nvim_set_current_win(opened.list_win)
    invoke(opened.list_buf, "i")

    local saved, err = browser.dispatch(scope, {
      kind = "save_new",
      note_id = existing.id,
      author = "alice",
      body = "impostor",
      now = 300,
      generation = opened.state.generation,
    })
    assert.is_nil(saved)
    assert.matches("note already exists", err)
    assert.are.same(0, add_calls)
    assert.are.same(existing.text, store.for_project(scope.key)[1].text)
  end)

  it("keeps failed delete/resolve visible and honors confirmation default No", function()
    local existing = h.note(scope, "existing", 100)
    local opened = open_with_notes({ existing }, {
      confirm = function()
        return 2
      end,
      delete = function()
        return nil, "injected delete failure"
      end,
      resolve_note = function()
        return nil, "injected resolve failure"
      end,
    })
    vim.api.nvim_set_current_win(opened.list_win)

    invoke(opened.list_buf, "d")
    assert.are.same(1, store.count(scope.key))
    assert.are.same(1, #browser.snapshot(scope).state.ordered_notes)
    assert.are.same("injected delete failure", messages[#messages])

    invoke(opened.list_buf, "<Space>")
    assert.is_false(store.for_project(scope.key)[1].resolved)
    assert.is_false(browser.snapshot(scope).state.ordered_notes[1].resolved)
    assert.are.same("injected resolve failure", messages[#messages])

    browser.close(scope)
    store.reset()
    storage.clear(scope.key)
    opened = open_with_notes({ existing }, {
      confirm = function()
        return 1
      end,
    })
    vim.api.nvim_set_current_win(opened.list_win)
    invoke(opened.list_buf, "d")
    assert.are.same(1, store.count(scope.key))
  end)

  it("deletes the confirmed id and clamps the list cursor", function()
    local newer = h.note(scope, "newer", 200)
    local older = h.note(scope, "older", 100)
    local opened = open_with_notes({ newer, older }, {
      confirm = function()
        return 2
      end,
    })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 3, 0 })

    invoke(opened.list_buf, "d")
    assert.are.same({ "newer" }, vim.tbl_map(function(note)
      return note.id
    end, store.for_project(scope.key)))
    assert.are.same(2, vim.api.nvim_win_get_cursor(opened.list_win)[1])
    assert.are.same("newer", browser.selected_note(scope, opened.list_win).id)
  end)

  it("shows the selected note and every same-target sibling in real detail UI", function()
    local shared = model.target_line("a.lua", "left", 4)
    local selected = h.note(scope, "selected", 300, shared)
    selected.text = "selected first\nselected second"
    local sibling = h.note(scope, "sibling", 200, shared)
    local other = h.note(scope, "other", 100, model.target_file("other.lua"))
    local opened = open_with_notes({ selected, sibling, other })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 2, 0 })

    invoke(opened.list_buf, "p")
    local detailed = browser.snapshot(scope)
    assert.is_true(vim.api.nvim_buf_is_valid(detailed.detail_buf))
    assert.is_true(vim.api.nvim_win_is_valid(detailed.detail_win))
    local text = table.concat(vim.api.nvim_buf_get_lines(detailed.detail_buf, 0, -1, false), "\n")
    assert.is_not_nil(text:find("selected first\nselected second", 1, true))
    assert.is_not_nil(text:find("note sibling", 1, true))
    assert.is_nil(text:find("note other", 1, true))

    vim.api.nvim_win_set_cursor(opened.list_win, { 4, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    text = table.concat(vim.api.nvim_buf_get_lines(detailed.detail_buf, 0, -1, false), "\n")
    assert.is_not_nil(text:find("note other", 1, true))
    assert.is_nil(text:find("selected first", 1, true))

    invoke(opened.list_buf, "p")
    assert.is_nil(browser.snapshot(scope).detail_buf)
  end)

  it("completes jump suppression after successful and failed real adapter calls", function()
    local existing = h.note(scope, "existing", 100)
    local calls = {}
    local should_jump = false
    local opened = open_with_notes({ existing }, {
      jump = function(tabpage, note, opts)
        calls[#calls + 1] = { tabpage = tabpage, note = note, opts = opts }
        if should_jump then
          return true
        end
        return nil, "stale location"
      end,
    })
    vim.api.nvim_set_current_win(opened.list_win)

    invoke(opened.list_buf, "<CR>")
    assert.is_false(browser.snapshot(scope).state.follow_suppressed)
    assert.are.same("stale location", messages[#messages])

    should_jump = true
    invoke(opened.list_buf, "<CR>")
    assert.is_false(browser.snapshot(scope).state.follow_suppressed)
    assert.are.same(2, #calls)
    assert.are.same(existing.target, calls[1].note.target)
    assert.is_true(calls[1].opts.require_window)
  end)

  it("does not let post-write focus restoration clear a newer draft", function()
    local existing = h.note(scope, "existing", 100)
    local opened = open_with_notes({ existing })
    vim.api.nvim_set_current_win(opened.list_win)
    invoke(opened.list_buf, "i")
    local first_draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_set_current_win(opened.compose_win)
    vim.api.nvim_buf_set_lines(first_draft, 0, -1, false, { "saved first" })
    vim.cmd("write")

    local next_draft, next_err = browser.dispatch(scope, {
      kind = "compose_at_note",
      note = existing,
      generation = opened.state.generation,
    })
    assert.is_nil(next_err)
    assert.is_not_nil(next_draft.state.draft)
    local second_draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(second_draft, 0, -1, false, { "next draft" })
    vim.wait(30)
    assert.is_not_nil(browser.snapshot(scope).state.draft)
    assert.are.same({ "next draft" }, vim.api.nvim_buf_get_lines(second_draft, 0, -1, false))
  end)

  it("persists resolve toggles without a resolved-specific ordering rule", function()
    local existing = h.note(scope, "existing", 100)
    local opened = open_with_notes({ existing })
    vim.api.nvim_set_current_win(opened.list_win)

    invoke(opened.list_buf, "<Space>")
    local resolved = store.for_project(scope.key)[1]
    assert.is_true(resolved.resolved)
    assert.is_not_nil(resolved.modified_at)
    assert.is_true(browser.snapshot(scope).state.ordered_notes[1].resolved)
    -- Resolve preserves origin fields.
    assert.are.same(existing.branch_name, resolved.branch_name)
    assert.are.same(existing.commit_oid, resolved.commit_oid)
    assert.are.same(existing.commit_sha, resolved.commit_sha)

    invoke(opened.list_buf, "<Space>")
    assert.is_false(store.for_project(scope.key)[1].resolved)
    assert.is_false(browser.snapshot(scope).state.ordered_notes[1].resolved)
    assert.are.same(existing.commit_sha, store.for_project(scope.key)[1].commit_sha)
  end)

  it("preserves selection by note id when an edit changes recency order", function()
    local older = h.note(scope, "older", 100)
    local newer = h.note(scope, "newer", 200)
    local opened = open_with_notes({ older, newer })
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 3, 0 })
    assert.are.same("older", browser.selected_note(scope, opened.list_win).id)

    invoke(opened.list_buf, "e")
    save_compose(opened, { "edited and now recent" })
    assert.are.same("older", browser.snapshot(scope).state.ordered_notes[1].id)
    assert.are.same(2, vim.api.nvim_win_get_cursor(opened.list_win)[1])
    assert.are.same("older", browser.selected_note(scope, opened.list_win).id)
  end)
end)
