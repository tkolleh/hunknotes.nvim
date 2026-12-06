local browser = require("hunknotes.browser")
local config = require("hunknotes.config")
local h = require("tests.browser_helpers")
local model = require("hunknotes.model")
local note_actions = require("hunknotes.notes")
local session = require("hunknotes.session")
local storage = require("hunknotes.storage")
local store = require("hunknotes.store")

describe("hunknotes browser Stage 5 follow runtime", function()
  local scope
  local snapshots
  local opened
  local notes
  local tab
  local clock
  local tasks
  local task_sequence
  local follow_calls
  local follow_impl
  local notifications
  local goto_calls
  local engine_goto

  local function advance(ms)
    clock.now = clock.now + ms
    local ready = {}
    for index = #tasks, 1, -1 do
      if tasks[index].due <= clock.now then
        ready[#ready + 1] = table.remove(tasks, index)
      end
    end
    table.sort(ready, function(a, b)
      return a.sequence < b.sequence
    end)
    for _, task in ipairs(ready) do
      task.callback()
    end
  end

  local function dock()
    return assert(browser.dock(scope, tab))
  end

  local function dock_window()
    return browser.snapshot(scope).docks[1].list_win
  end

  local function move(row)
    vim.api.nvim_set_current_win(dock_window())
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
  end

  before_each(function()
    browser.reset()
    session.reset()
    store.reset()
    config.merge({})
    snapshots = {}
    scope = h.scope("follow-runtime")
    notes = {
      h.note(scope, "newer", 200),
      h.note(scope, "older", 100, model.target_line("other.lua", "right", 2)),
    }
    clock = { now = 1000 }
    tasks = {}
    task_sequence = 0
    follow_calls = {}
    notifications = {}
    goto_calls = 0
    follow_impl = function(tabpage, note, opts)
      follow_calls[#follow_calls + 1] = { tabpage = tabpage, note = note, opts = opts }
      return true
    end
    package.loaded["diffbandit"] = {
      get_session = function(tabpage)
        return snapshots[tabpage or vim.api.nvim_get_current_tabpage()]
      end,
      goto_file = function(tabpage, path)
        goto_calls = goto_calls + 1
        if engine_goto then
          return engine_goto(tabpage, path)
        end
        return true
      end,
    }
    opened = assert(browser.open(scope, notes, {
      load = function(_, callback)
        callback(vim.deepcopy(notes), nil)
      end,
      now = function()
        return clock.now
      end,
      defer = function(callback, delay)
        task_sequence = task_sequence + 1
        tasks[#tasks + 1] = {
          callback = callback,
          delay = delay,
          due = clock.now + delay,
          sequence = task_sequence,
        }
      end,
      follow = function(...)
        if follow_impl then
          return follow_impl(...)
        end
        return note_actions.follow(...)
      end,
      notify = function(message)
        notifications[#notifications + 1] = message
      end,
    }))

    vim.cmd("tabnew")
    tab = vim.api.nvim_get_current_tabpage()
    local left = vim.api.nvim_create_buf(false, true)
    local right = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(left, 0, -1, false, { "a1", "a2", "a3", "a4" })
    vim.api.nvim_buf_set_lines(right, 0, -1, false, { "b1", "b2", "b3", "b4" })
    vim.api.nvim_win_set_buf(0, left)
    local left_win = vim.api.nvim_get_current_win()
    vim.cmd("vsplit")
    vim.api.nvim_win_set_buf(0, right)
    vim.api.nvim_set_current_win(left_win)
    local snapshot = {
      id = "follow-review",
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
  end)

  after_each(function()
    browser.reset()
    session.reset()
    store.reset()
    package.loaded["diffbandit"] = nil
    vim.cmd("silent! tabonly")
  end)

  it("uses the 150 ms scheduler seam and completes with list focus", function()
    dock()
    move(2)
    assert.are.same(1, #tasks)
    assert.are.same(150, tasks[1].delay)
    assert.are.same("newer", browser.snapshot(scope).state.pending_follow.id)

    advance(149)
    assert.are.same(0, #follow_calls)
    advance(1)
    assert.are.same(1, #follow_calls)
    assert.are.same(tab, follow_calls[1].tabpage)
    assert.are.same(dock_window(), follow_calls[1].opts.origin_win)
    assert.is_false(browser.snapshot(scope).state.follow_suppressed)
    assert.are.same(dock_window(), vim.api.nvim_get_current_win())
  end)

  it("re-arms the same token if a scheduler wakes before its monotonic deadline", function()
    dock()
    move(2)
    local early = table.remove(tasks, 1)
    early.callback()

    assert.are.same(0, #follow_calls)
    assert.are.same(1, #tasks)
    assert.are.same(150, tasks[1].delay)
    assert.are.same("newer", browser.snapshot(scope).state.pending_follow.id)
    advance(150)
    assert.are.same(1, #follow_calls)
  end)

  it("newer movement supersedes every older timer token", function()
    dock()
    move(2)
    move(3)
    assert.are.same(2, #tasks)
    advance(150)

    assert.are.same(1, #follow_calls)
    assert.are.same("older", follow_calls[1].note.target.path == "other.lua" and "older" or "newer")
    assert.is_nil(browser.snapshot(scope).state.pending_follow)
  end)

  it("drops stale browser and session generations without navigating", function()
    dock()
    move(2)
    local generation = browser.snapshot(scope).state.generation
    assert.are.same(1, generation)
    browser.close(scope)
    advance(150)
    assert.are.same(0, #follow_calls)

    browser.reset()
    session.reset()
    opened = assert(browser.open(scope, notes, {
      load = function(_, callback) callback(vim.deepcopy(notes), nil) end,
      now = function() return clock.now end,
      defer = function(callback, delay)
        task_sequence = task_sequence + 1
        tasks[#tasks + 1] = { callback = callback, delay = delay, due = clock.now + delay, sequence = task_sequence }
      end,
      follow = function(...) return follow_impl(...) end,
    }))
    session.capture(tab, snapshots[tab], scope)
    dock()
    move(2)
    session.capture(tab, snapshots[tab], scope)
    advance(150)
    assert.are.same(0, #follow_calls)
  end)

  it("drops a stale dock window and an unfocused due callback", function()
    dock()
    move(2)
    vim.api.nvim_win_close(dock_window(), true)
    advance(150)
    assert.are.same(0, #follow_calls)

    browser.reset()
    session.reset()
    opened = assert(browser.open(scope, notes, {
      load = function(_, callback) callback(vim.deepcopy(notes), nil) end,
      now = function() return clock.now end,
      defer = function(callback, delay)
        task_sequence = task_sequence + 1
        tasks[#tasks + 1] = { callback = callback, delay = delay, due = clock.now + delay, sequence = task_sequence }
      end,
      follow = function(...) return follow_impl(...) end,
    }))
    dock()
    move(2)
    vim.api.nvim_set_current_tabpage(tab)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      if win ~= dock_window() and vim.api.nvim_win_get_buf(win) == snapshots[tab].left_buf then
        vim.api.nvim_set_current_win(win)
        break
      end
    end
    advance(150)
    assert.are.same(0, #follow_calls)
  end)

  it("is silent for home, disabled, and unfocused cursor movement", function()
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = opened.list_buf })
    assert.are.same(0, #tasks)

    dock()
    assert(browser.open(scope, nil, { config = { follow = false } }))
    move(2)
    assert.are.same(0, #tasks)
    assert.is_nil(browser.snapshot(scope).state.pending_follow)
  end)

  it("never loads storage or fully renders the list on CursorMoved", function()
    dock()
    local original_select = storage.select_all
    local original_set_lines = vim.api.nvim_buf_set_lines
    local storage_calls = 0
    local list_writes = 0
    storage.select_all = function()
      storage_calls = storage_calls + 1
      error("unexpected storage read")
    end
    vim.api.nvim_buf_set_lines = function(buf, ...)
      if buf == opened.list_buf then
        list_writes = list_writes + 1
      end
      return original_set_lines(buf, ...)
    end

    local tick = vim.api.nvim_buf_get_changedtick(opened.list_buf)
    move(2)
    storage.select_all = original_select
    vim.api.nvim_buf_set_lines = original_set_lines

    assert.are.same(0, storage_calls)
    assert.are.same(0, list_writes)
    assert.are.same(tick, vim.api.nvim_buf_get_changedtick(opened.list_buf))
    assert.are.same(1, #tasks)
  end)

  it("skips navigation when the target is already current", function()
    follow_impl = nil
    dock()
    local left = snapshots[tab].left_buf
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      if vim.api.nvim_win_get_buf(win) == left then
        vim.api.nvim_win_set_cursor(win, { 4, 0 })
      end
    end
    move(2)
    advance(150)

    assert.are.same(0, goto_calls)
    assert.are.same(dock_window(), vim.api.nvim_get_current_win())
    assert.is_false(browser.snapshot(scope).state.follow_suppressed)
  end)

  it("keeps expected auto-follow misses silent and clears suppression", function()
    follow_impl = function(tabpage, note, opts)
      follow_calls[#follow_calls + 1] = { tabpage = tabpage, note = note, opts = opts }
      return nil, "file not in the review: lua/diffnotes/init.lua"
    end
    dock()
    move(2)
    advance(150)

    assert.are.same(1, #follow_calls)
    assert.are.same(0, #notifications)
    assert.is_false(browser.snapshot(scope).state.follow_suppressed)
    assert.are.same(dock_window(), vim.api.nvim_get_current_win())
    assert.are.same(opened.list_buf, vim.api.nvim_get_current_buf())
  end)

  it("still reports unexpected auto-follow failures", function()
    follow_impl = function(tabpage, note, opts)
      follow_calls[#follow_calls + 1] = { tabpage = tabpage, note = note, opts = opts }
      return nil, "injected unexpected failure"
    end
    dock()
    move(2)
    advance(150)

    assert.are.same(1, #follow_calls)
    assert.are.same("injected unexpected failure", notifications[#notifications])
    assert.is_false(browser.snapshot(scope).state.follow_suppressed)
  end)

  it("navigates the real target pane without replacing or unfocusing the dock list", function()
    follow_impl = nil
    dock()
    engine_goto = function(tabpage, path)
      assert.are.same("other.lua", path)
      local old = snapshots[tabpage]
      local replacement = vim.deepcopy(old)
      replacement.left_buf = vim.api.nvim_create_buf(false, true)
      replacement.right_buf = vim.api.nvim_create_buf(false, true)
      replacement.left_relpath = path
      replacement.right_relpath = path
      vim.api.nvim_buf_set_lines(replacement.right_buf, 0, -1, false, { "n1", "n2", "n3" })
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
        local buf = vim.api.nvim_win_get_buf(win)
        if buf == old.left_buf then
          vim.api.nvim_win_set_buf(win, replacement.left_buf)
        elseif buf == old.right_buf then
          vim.api.nvim_win_set_buf(win, replacement.right_buf)
        end
      end
      snapshots[tabpage] = replacement
      return true
    end

    move(3)
    advance(150)
    assert.are.same(1, goto_calls)
    assert.are.same(dock_window(), vim.api.nvim_get_current_win())
    assert.are.same(opened.list_buf, vim.api.nvim_get_current_buf())
    local right_win
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      if vim.api.nvim_win_get_buf(win) == snapshots[tab].right_buf then
        right_win = win
      end
    end
    assert.is_not_nil(right_win)
    assert.are.same(2, vim.api.nvim_win_get_cursor(right_win)[1])
  end)
end)
