local browser = require("hunknotes.browser")
local config = require("hunknotes.config")
local h = require("tests.browser_helpers")
local model = require("hunknotes.model")
local session = require("hunknotes.session")
local store = require("hunknotes.store")

describe("hunknotes browser Stage 5 dock runtime", function()
  local scope
  local snapshots
  local opened
  local notes

  local function new_review(id, side)
    vim.cmd("tabnew")
    local tab = vim.api.nvim_get_current_tabpage()
    local left = vim.api.nvim_create_buf(false, true)
    local right = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(left, 0, -1, false, { "a1", "a2", "a3", "a4" })
    vim.api.nvim_buf_set_lines(right, 0, -1, false, { "b1", "b2", "b3", "b4" })
    vim.api.nvim_win_set_buf(0, side == "left" and left or right)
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
    for _, dock in ipairs(browser.snapshot(scope).docks) do
      if dock.review_tab == tab then
        return dock
      end
    end
    return nil
  end

  local function preview_lines()
    return vim.api.nvim_buf_get_lines(opened.preview_buf, 0, -1, false)
  end

  before_each(function()
    browser.reset()
    session.reset()
    store.reset()
    config.merge({})
    snapshots = {}
    scope = h.scope("dock-runtime")
    notes = {
      h.note(scope, "newer", 200),
      h.note(scope, "older", 100, model.target_line("other.lua", "right", 2)),
    }
    package.loaded["diffbandit"] = {
      get_session = function(tab)
        return snapshots[tab or vim.api.nvim_get_current_tabpage()]
      end,
      goto_file = function()
        return true
      end,
    }
    opened = assert(browser.open(scope, notes, {
      load = function(_, callback)
        callback(vim.deepcopy(notes), nil)
      end,
    }))
  end)

  after_each(function()
    browser.reset()
    session.reset()
    store.reset()
    package.loaded["diffbandit"] = nil
    vim.cmd("silent! tabonly")
  end)

  it("shares buffers across home and two docks and selects by the actual current window", function()
    local tab1 = new_review("review-1", "left")
    local tab2 = new_review("review-2", "right")

    local docked1, err1 = browser.dock(scope, tab1)
    assert.is_nil(err1)
    local docked2, err2 = browser.dock(scope, tab2)
    assert.is_nil(err2)

    assert.is_true(docked2.state.home_visible)
    assert.are.same(2, #docked2.state.docks)
    assert.are.same(opened.list_buf, docked1.list_buf)
    assert.are.same(opened.list_buf, docked2.list_buf)
    assert.are.same(opened.preview_buf, docked2.preview_buf)
    assert.is_nil(docked2.compose_buf)
    assert.are.not_same(dock_snapshot(tab1).list_win, dock_snapshot(tab2).list_win)

    vim.api.nvim_set_current_win(dock_snapshot(tab1).list_win)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    assert.are.same("newer", browser.selected_note(scope, 0).id)
    vim.api.nvim_set_current_win(dock_snapshot(tab2).list_win)
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    assert.are.same("older", browser.selected_note(scope, 0).id)

    assert.are.same(tab2, vim.api.nvim_get_current_tabpage())
    assert.are.same(opened.list_buf, vim.api.nvim_win_get_buf(dock_snapshot(tab1).list_win))
  end)

  it("refreshes the shared preview when focus enters another dock list", function()
    local tab1 = new_review("preview-1", "left")
    local tab2 = new_review("preview-2", "right")
    assert(browser.dock(scope, tab1))
    assert(browser.dock(scope, tab2))
    local dock1 = dock_snapshot(tab1)
    local dock2 = dock_snapshot(tab2)

    vim.api.nvim_set_current_win(dock1.list_win)
    vim.api.nvim_win_set_cursor(dock1.list_win, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    assert.are.same({ "note newer" }, preview_lines())

    vim.api.nvim_set_current_win(dock2.list_win)
    vim.api.nvim_win_set_cursor(dock2.list_win, { 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    assert.are.same({ "note older" }, preview_lines())

    -- A window switch changes the focused selection but fires no CursorMoved.
    vim.api.nvim_set_current_win(dock1.list_win)
    assert.are.same("newer", browser.selected_note(scope, dock1.list_win).id)
    assert.are.same({ "note newer" }, preview_lines())
  end)

  it("does not let another project claim an already-docked review tab", function()
    local tab = new_review("owned-tab", "left")
    assert(browser.dock(scope, tab))
    local other = h.scope("other-dock-runtime")
    local other_opened = assert(browser.open(other, {}, {
      load = function(_, callback) callback({}, nil) end,
    }))

    local result, err = browser.dock(other, tab)
    assert.is_nil(result)
    assert.matches("already has a dock", err)
    assert.is_true(browser.snapshot(scope).state.home_visible)
    assert.is_true(browser.snapshot(other).state.home_visible)
    assert.are.same({}, browser.snapshot(other).state.docks)
    assert.is_true(vim.api.nvim_buf_is_valid(other_opened.list_buf))
  end)

  it("creates a handoff dock before closing home and focuses its list", function()
    local tab = new_review("handoff", "left")
    local home_buf = opened.list_buf
    local docked, err = browser.review_opened(scope, tab)

    assert.is_nil(err)
    assert.is_false(docked.state.home_visible)
    assert.are.same(1, #docked.state.docks)
    assert.are.same(home_buf, docked.list_buf)
    assert.are.same(dock_snapshot(tab).list_win, vim.api.nvim_get_current_win())
    assert.are.same(home_buf, vim.api.nvim_get_current_buf())
    assert.is_false(vim.api.nvim_win_is_valid(opened.list_win))
    assert.is_true(vim.api.nvim_buf_is_valid(home_buf))
  end)

  it("leaves home and pure state intact when dock creation fails", function()
    local tab = new_review("failed-handoff", "right")
    local original_open_win = vim.api.nvim_open_win
    vim.api.nvim_open_win = function()
      error("injected dock failure")
    end
    local result, err = browser.review_opened(scope, tab)
    vim.api.nvim_open_win = original_open_win

    assert.is_nil(result)
    assert.matches("injected dock failure", err)
    local current = browser.snapshot(scope)
    assert.is_true(current.state.home_visible)
    assert.are.same({}, current.state.docks)
    assert.is_true(vim.api.nvim_win_is_valid(opened.list_win))
    assert.are.same(opened.list_buf, vim.api.nvim_win_get_buf(opened.list_win))
  end)

  it("re-docks only invalid windows and refreshes the captured source side", function()
    local tab, snapshot = new_review("churn", "left")
    local attachment = session.get(tab)
    assert(browser.dock(scope, tab, {
      context = {
        tabpage = tab,
        engine_session_id = attachment.engine_session_id,
        bufnr = snapshot.left_buf,
        side = "left",
      },
      session_generation = attachment.generation,
    }))
    local first = dock_snapshot(tab)
    local generation = browser.snapshot(scope).state.generation

    local same = assert(browser.revalidate(scope, tab))
    assert.are.same(first.list_win, same.docks[1].list_win)

    vim.api.nvim_win_close(first.list_win, true)
    local replacement_snapshot = vim.deepcopy(snapshot)
    replacement_snapshot.left_buf = vim.api.nvim_create_buf(false, true)
    replacement_snapshot.right_buf = vim.api.nvim_create_buf(false, true)
    snapshots[tab] = replacement_snapshot
    local revalidated, err = browser.revalidate(scope, tab)
    assert.is_nil(err)
    local second = dock_snapshot(tab)
    assert.are_not.same(first.list_win, second.list_win)
    assert.are.same(opened.list_buf, vim.api.nvim_win_get_buf(second.list_win))
    assert.are.same(replacement_snapshot.left_buf, second.context.bufnr)
    assert.are.same("left", second.context.side)
    assert.are.same(generation, revalidated.state.generation)

    local again = assert(browser.revalidate(scope, tab))
    assert.are.same(second.list_win, again.docks[1].list_win)
  end)

  it("review close preserves the shared buffers, notes, generation, and unsaved draft", function()
    local tab = new_review("close", "left")
    local docked = assert(browser.review_opened(scope, tab))
    local generation = docked.state.generation
    vim.api.nvim_set_current_win(dock_snapshot(tab).list_win)
    assert(browser.dispatch(scope, { kind = "compose_at_note", note = notes[1] }))
    local draft = browser.snapshot(scope).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "unsaved", "body" })
    assert(browser.dispatch(scope, { kind = "draft_changed", body = "unsaved\nbody" }))

    local closed, err = browser.review_closed(scope, tab)
    assert.is_nil(err)
    assert.are.same("open", closed.state.lifecycle)
    assert.are.same(generation, closed.state.generation)
    assert.are.same({}, closed.state.docks)
    assert.are.same("unsaved\nbody", closed.state.draft.body)
    assert.are.same(draft, closed.compose_buf)
    assert.are.same({ "unsaved", "body" }, vim.api.nvim_buf_get_lines(draft, 0, -1, false))
    assert.is_true(vim.api.nvim_buf_is_valid(opened.list_buf))
    assert.is_true(vim.api.nvim_buf_is_valid(draft))
    assert.are.same(2, #closed.state.ordered_notes)
    assert.is_false(closed.state.home_visible)

    local reopened = assert(browser.dock(scope, tab))
    assert.are.same(opened.list_buf, reopened.list_buf)
    assert.are.same(draft, reopened.compose_buf)
    assert.are.same("unsaved\nbody", reopened.state.draft.body)
  end)
end)
