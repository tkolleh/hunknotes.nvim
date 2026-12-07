-- diff_compose_spec.lua — diff-pane add/file triggers route into the notes
-- browser's Compose pane.
--
-- A fake DiffBandit snapshot provides left/right pane buffers and paths; the
-- real browser, commands, notes, marks, and store run against it. Covers the
-- StartingComposeFromDiff* rules, docking rejection, live-draft preservation,
-- non-diff rejection, the no-popup command boundary, and uniform exits.

local browser = require("hunknotes.browser")
local commands = require("hunknotes.commands")
local config = require("hunknotes.config")
local h = require("tests.browser_helpers")
local keyhelp = require("hunknotes.util.keyhelp")
local keymaps = require("hunknotes.keymaps")
local marks = require("hunknotes.marks")
local model = require("hunknotes.model")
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

local function winbar(win)
  return vim.api.nvim_get_option_value("winbar", { win = win })
end

--- Run a compose trigger while recording which window the implementation put
--- into Insert mode. Headless Neovim cannot actually hold Insert mode, so the
--- recorded startinsert window is the faithful observable.
local function with_insert_spy(fn)
  local original_cmd = vim.cmd
  local inserts = {}
  vim.cmd = function(...)
    local args = { ... }
    if args[1] == "startinsert" then
      inserts[#inserts + 1] = vim.api.nvim_get_current_win()
    end
    return original_cmd(...)
  end
  local ok, err = pcall(fn)
  vim.cmd = original_cmd
  assert.is_true(ok, err)
  return inserts
end

describe("hunknotes diff-pane compose starts", function()
  local scope
  local messages
  local notifications
  local snapshots
  local original_notify
  local original_input
  local ui
  local input_calls
  local function new_review(id)
    vim.cmd("tabnew")
    local tab = vim.api.nvim_get_current_tabpage()
    local left = vim.api.nvim_create_buf(false, true)
    local right = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(left, 0, -1, false, { "a1", "a2", "a3", "a4", "a5", "a6" })
    vim.api.nvim_buf_set_lines(right, 0, -1, false, { "b1", "b2", "b3", "b4", "b5", "b6" })
    vim.api.nvim_win_set_buf(0, left)
    local snapshot = {
      id = id,
      tabpage = tab,
      kind = "diff",
      git_root = "/repo",
      left_buf = left,
      right_buf = right,
      left_relpath = "old/name.lua",
      right_relpath = "new/name.lua",
      left_path = "/repo/old/name.lua",
      right_path = "/repo/new/name.lua",
    }
    snapshots[tab] = snapshot
    session.capture(tab, snapshot, scope)
    return tab, snapshot
  end

  local function focus_pane(tab, bufnr, line, replace)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      if vim.api.nvim_win_get_buf(win) == bufnr then
        vim.api.nvim_set_current_win(win)
        vim.api.nvim_win_set_cursor(win, { line, 0 })
        return win
      end
    end
    local win = vim.api.nvim_get_current_win()
    if replace then
      vim.api.nvim_win_set_buf(win, bufnr)
      vim.api.nvim_win_set_cursor(win, { line, 0 })
      return win
    end
    error("pane buffer is not visible")
  end

  local function dock_for(opened, tab)
    for _, dock in ipairs(opened.docks or {}) do
      if dock.review_tab == tab then
        return dock
      end
    end
    return nil
  end

  local function assert_opened_and_docked(tab, inserts, expected)
    local opened = assert(browser.snapshot(scope))
    assert.are.same("open", opened.state.lifecycle)
    assert.is_false(opened.state.home_visible)
    assert.are.same(1, #opened.docks)
    local dock = assert(dock_for(opened, tab))
    assert.are.same(tab, dock.review_tab)
    assert.is_not_nil(opened.state.draft)
    assert.are.same(expected, opened.state.draft.anchor)
    assert.are.same(opened.compose_buf, vim.api.nvim_win_get_buf(dock.compose_win))
    assert.are.same(opened.compose_buf, vim.api.nvim_get_current_buf())
    assert.are.same(dock.compose_win, vim.api.nvim_get_current_win())
    local header = browser.compose_header(opened.state.draft, nil)
    assert.matches("^New note: ", header)
    assert.are.same(header, winbar(dock.compose_win))
    -- No orphan home split survives the initial dock handoff.
    assert.is_nil(opened.list_win)
    assert.is_nil(opened.compose_win)
    assert.is_true(#inserts >= 1)
    assert.are.same(dock.compose_win, inserts[#inserts])
    return opened, dock
  end

  local function message_matches(fragment)
    for _, message in ipairs(notifications) do
      if tostring(message.message):find(fragment, 1, true) then
        return true
      end
    end
    return false
  end

  before_each(function()
    browser.reset()
    session.reset()
    store.reset()
    marks.reset()
    keyhelp.close()
    keymaps.reset()
    config.merge({})
    require("hunknotes").setup({})
    scope = h.scope("diff-compose", "main")
    pcall(storage.clear, scope.key)
    messages = {}
    notifications = {}
    snapshots = {}
    input_calls = 0
    original_notify = vim.notify
    ui = vim.ui
    original_input = ui.input
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message = message, level = level }
    end
    ui.input = function()
      input_calls = input_calls + 1
    end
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
    marks.reset()
    keyhelp.close()
    keymaps.reset()
    pcall(storage.clear, scope.key)
    vim.notify = original_notify
    ui.input = original_input
    package.loaded["diffbandit"] = nil
    config.merge({})
    vim.cmd("silent! tabonly")
    vim.cmd("silent! only")
    vim.cmd("silent! stopinsert")
  end)

  -- obligation: rule-success.StartingComposeFromDiffOpensAndDocksBrowser
  it("opens and docks the browser for a left line on a renamed path", function()
    local tab, snapshot = new_review("diff-left")
    focus_pane(tab, snapshot.left_buf, 2)
    local inserts = with_insert_spy(function()
      commands.add()
    end)

    local opened = assert_opened_and_docked(tab, inserts,
      model.target_line("old/name.lua", "left", 2))
    assert.are.same("New note: left line 2 old/name.lua",
      winbar(opened.docks[1].compose_win))
    assert.are.same(1, #vim.fn.win_findbuf(opened.compose_buf))
  end)

  -- obligation: rule-success.StartingComposeFromDiffOpensAndDocksBrowser
  it("opens and docks the browser for a right line on a renamed path", function()
    local tab, snapshot = new_review("diff-right")
    vim.api.nvim_win_set_buf(0, snapshot.right_buf)
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    local inserts = with_insert_spy(function()
      commands.add()
    end)

    local opened = assert_opened_and_docked(tab, inserts,
      model.target_line("new/name.lua", "right", 3))
    assert.are.same("New note: right line 3 new/name.lua",
      winbar(opened.docks[1].compose_win))
  end)

  -- obligation: rule-success.StartingComposeFromDiffOpensAndDocksBrowser
  it("opens and docks the browser for a normalized range", function()
    local tab, snapshot = new_review("diff-range")
    focus_pane(tab, snapshot.left_buf, 4)
    local inserts = with_insert_spy(function()
      commands.add({ first = 6, last = 2 })
    end)

    local opened = assert_opened_and_docked(tab, inserts,
      model.target_range("old/name.lua", "left", 2, 6))
    assert.are.same("New note: left range 2-6 old/name.lua",
      winbar(opened.docks[1].compose_win))
  end)

  -- obligation: rule-success.StartingComposeFromDiffOpensAndDocksBrowser
  it("opens and docks the browser for a file target", function()
    local tab, snapshot = new_review("diff-file")
    vim.api.nvim_win_set_buf(0, snapshot.right_buf)
    local inserts = with_insert_spy(function()
      commands.file()
    end)

    local opened = assert_opened_and_docked(tab, inserts,
      model.target_file("new/name.lua"))
    assert.are.same("New note: file new/name.lua",
      winbar(opened.docks[1].compose_win))
  end)

  -- obligation: rule-success.StartingComposeFromDiffReopensAndDocksBrowser
  it("reopens a closed browser and docks it", function()
    local tab, snapshot = new_review("diff-reopen")
    local opened_home = assert(browser.open(scope, nil))
    assert.is_true(opened_home.state.home_visible)
    local closed = assert(browser.close(scope))
    assert.are.same("closed", closed.state.lifecycle)
    assert.is_nil(browser.snapshot(scope).list_win)

    focus_pane(tab, snapshot.left_buf, 5)
    local inserts = with_insert_spy(function()
      commands.add()
    end)

    local reopened = assert(browser.snapshot(scope))
    assert.are.same("open", reopened.state.lifecycle)
    assert.are.same(closed.state.generation + 1, reopened.state.generation)
    assert.is_false(reopened.state.home_visible)
    assert.are.same(1, #reopened.docks)
    assert.are.same(tab, reopened.docks[1].review_tab)
    assert.is_not_nil(reopened.state.draft)
    assert.are.same(model.target_line("old/name.lua", "left", 5),
      reopened.state.draft.anchor)
    assert.are.same(reopened.compose_buf, vim.api.nvim_win_get_buf(reopened.docks[1].compose_win))
    assert.are.same(reopened.docks[1].compose_win, vim.api.nvim_get_current_win())
    assert.are.same(reopened.docks[1].compose_win, inserts[#inserts])
    assert.is_nil(reopened.list_win)
  end)

  -- guarantee: StartingComposeFromDiffOpensAndDocksBrowser
  it("keeps the compose draft focused after the handoff closes home", function()
    local tab, snapshot = new_review("diff-focus-handoff")
    keymaps.setup(tab, snapshot, {
      {
        mode = "n",
        lhs = "<localleader>ha",
        rhs = function() commands.add(nil) end,
        desc = "HunkNotes: add note",
      },
    })
    focus_pane(tab, snapshot.left_buf, 2)
    local callback = vim.api.nvim_buf_call(snapshot.left_buf, function()
      local mapping = vim.fn.maparg("<localleader>ha", "n", false, true)
      assert.is_not_nil(mapping.callback)
      return mapping.callback
    end)

    local original_set = vim.api.nvim_set_current_win
    local original_close = vim.api.nvim_win_close
    local ops = {}
    vim.api.nvim_set_current_win = function(win)
      ops[#ops + 1] = { kind = "focus", win = win }
      return original_set(win)
    end
    vim.api.nvim_win_close = function(win, force)
      ops[#ops + 1] = { kind = "close", win = win }
      return original_close(win, force)
    end
    local called, call_err = pcall(callback)
    vim.api.nvim_set_current_win = original_set
    vim.api.nvim_win_close = original_close
    assert.is_true(called, call_err)

    local opened = assert(browser.snapshot(scope))
    local dock = assert(dock_for(opened, tab))
    assert.is_not_nil(opened.state.draft)
    assert.are.same(dock.compose_win, vim.api.nvim_get_current_win())
    assert.are.same(opened.compose_buf, vim.api.nvim_get_current_buf())

    -- The dock list must own focus before home's windows close. Otherwise the
    -- close hands focus to an adjacent engine helper window; DiffBandit's
    -- WinEnter handler then defers a move back to a source pane, whose BufLeave
    -- cancels or saves the draft the author just opened.
    local first_close, first_dock_focus
    for index, op in ipairs(ops) do
      if op.kind == "close" and first_close == nil then
        first_close = index
      end
      if op.kind == "focus" and op.win == dock.list_win and first_dock_focus == nil then
        first_dock_focus = index
      end
    end
    assert.is_not_nil(first_close)
    assert.is_not_nil(first_dock_focus)
    assert.is_true(first_dock_focus < first_close)

    vim.wait(80)
    local settled = assert(browser.snapshot(scope))
    assert.are.same(opened.compose_buf, settled.compose_buf)
    assert.is_not_nil(settled.state.draft)
    assert.are.same(dock.compose_win, vim.api.nvim_get_current_win())
    assert.are.same(settled.compose_buf, vim.api.nvim_get_current_buf())
  end)

  -- guarantee: StartingComposeFromDiffDocksOpenBrowser
  it("preserves a live home draft across the review handoff without a write", function()
    local tab = new_review("diff-handoff-draft")
    assert(browser.open(scope, nil))
    local target = model.target_line("old/name.lua", "left", 2)
    assert(browser.dispatch(scope, { kind = "compose_at_cursor", target = target }))
    local drafting = assert(browser.snapshot(scope))
    local draft_buf = drafting.compose_buf
    local home_compose = drafting.compose_win
    assert.is_not_nil(draft_buf)
    vim.api.nvim_buf_set_lines(draft_buf, 0, -1, false, { "survives the handoff" })
    assert(browser.dispatch(scope, {
      kind = "draft_changed",
      body = "survives the handoff",
    }))
    vim.api.nvim_set_current_win(home_compose)

    local docked, err = browser.review_opened(scope, tab)
    assert.is_nil(err)
    assert.is_not_nil(docked)
    vim.wait(50)

    -- The intentional focus move to the new dock list must not read as the
    -- author leaving the home draft: no durable write, no closed draft.
    local after = assert(browser.snapshot(scope))
    assert.are.same(0, store.count(scope.key))
    assert.is_not_nil(after.state.draft)
    assert.are.same("survives the handoff", after.state.draft.body)
    assert.are.same(draft_buf, after.compose_buf)
    assert.is_true(vim.api.nvim_buf_is_valid(draft_buf))
    assert.is_false(after.state.home_visible)
    assert.are.same(1, #after.state.docks)
    assert.are.same(after.docks[1].list_win, vim.api.nvim_get_current_win())
    assert.are.same(draft_buf, vim.api.nvim_win_get_buf(after.docks[1].compose_win))
  end)

  -- obligation: rule-success.StartingComposeFromDiffDocksOpenBrowser
  it("keeps home visible when docking an already-open browser", function()
    local tab, snapshot = new_review("diff-open-home")
    local opened_home = assert(browser.open(scope, nil))
    assert.is_true(opened_home.state.home_visible)
    local home_compose = opened_home.compose_win
    assert.is_true(vim.api.nvim_win_is_valid(home_compose))

    focus_pane(tab, snapshot.left_buf, 3)
    local inserts = with_insert_spy(function()
      commands.add()
    end)

    local opened = assert(browser.snapshot(scope))
    assert.is_true(opened.state.home_visible)
    assert.are.same(1, #opened.docks)
    local dock = assert(dock_for(opened, tab))
    assert.is_not_nil(opened.state.draft)
    assert.are.same(model.target_line("old/name.lua", "left", 3), opened.state.draft.anchor)
    assert.are.same(opened.compose_buf, vim.api.nvim_win_get_buf(home_compose))
    assert.are.same(opened.compose_buf, vim.api.nvim_win_get_buf(dock.compose_win))
    assert.are.same("New note: left line 3 old/name.lua", winbar(home_compose))
    assert.are.same("New note: left line 3 old/name.lua", winbar(dock.compose_win))
    assert.are.same(dock.compose_win, vim.api.nvim_get_current_win())
    assert.are.same(dock.compose_win, inserts[#inserts])
    assert.are.same(2, #vim.fn.win_findbuf(opened.compose_buf))
  end)

  -- obligation: rule-success.StartingComposeFromDiffInDockedBrowser
  it("starts a draft in an existing dock without creating a second dock", function()
    local tab, snapshot = new_review("diff-docked")
    assert(browser.open(scope, nil))
    local handed = assert(browser.review_opened(scope, tab))
    assert.are.same(1, #handed.docks)
    local dock_list = handed.docks[1].list_win

    focus_pane(tab, snapshot.left_buf, 4)
    local inserts = with_insert_spy(function()
      commands.add()
    end)

    local opened = assert(browser.snapshot(scope))
    assert.are.same(1, #opened.docks)
    assert.are.same(dock_list, opened.docks[1].list_win)
    assert.is_not_nil(opened.state.draft)
    assert.are.same(model.target_line("old/name.lua", "left", 4), opened.state.draft.anchor)
    assert.are.same(opened.compose_buf, vim.api.nvim_win_get_buf(opened.docks[1].compose_win))
    assert.are.same(opened.docks[1].compose_win, vim.api.nvim_get_current_win())
    assert.are.same(opened.docks[1].compose_win, inserts[#inserts])
  end)

  -- obligation: rule-failure.StartingComposeFromDiffOpensAndDocksBrowser.2
  -- guarantee: DiffComposeRequiresDocking
  it("rejects diff compose when browser docking is disabled", function()
    config.merge({ browser = { dock = false } })
    local tab, snapshot = new_review("diff-no-dock")
    focus_pane(tab, snapshot.left_buf, 2)

    commands.add()

    assert.is_nil(browser.snapshot(scope))
    assert.are.same(0, store.count(scope.key))
    assert.is_true(message_matches("browser docking is disabled"))
    assert.are.same(0, input_calls)
  end)

  -- guarantee: DiffComposeRespectsLiveDraft
  -- obligation: invariant.OneLiveDraftPerBrowser
  it("preserves a live dirty draft and focuses it instead of starting another", function()
    local tab, snapshot = new_review("diff-conflict")
    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()
    local drafted = assert(browser.snapshot(scope))
    local draft_buf = drafted.compose_buf
    local draft_win = drafted.docks[1].compose_win
    vim.api.nvim_buf_set_lines(draft_buf, 0, -1, false, { "dirty draft", "must survive" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft_buf })
    assert.are.same("dirty draft\nmust survive", browser.snapshot(scope).state.draft.body)

    local result, err = browser.compose_from_diff(scope, tab,
      model.target_line("new/name.lua", "right", 6), {})

    assert.is_nil(result)
    assert.are.same("browser already has a compose draft", err)
    local after = browser.snapshot(scope)
    assert.are.same(draft_buf, after.compose_buf)
    assert.are.same("dirty draft\nmust survive", after.state.draft.body)
    assert.are.same(1, #after.docks)
    assert.are.same(draft_win, vim.api.nvim_get_current_win())
    assert.are.same("New note: left line 2 old/name.lua", winbar(draft_win))
    assert.are.same(0, store.count(scope.key))
    assert.are.same(0, input_calls)
  end)

  -- guarantee: DiffComposeRespectsLiveDraft
  -- obligation: invariant.OneLiveDraftPerBrowser
  it("keeps the live draft focused and its cursor intact across two docks", function()
    local tab_a, snapshot_a = new_review("diff-focus-a")
    local tab_b = new_review("diff-focus-b")
    focus_pane(tab_a, snapshot_a.left_buf, 2)
    commands.add()
    local drafted = assert(browser.snapshot(scope))
    local draft_buf = drafted.compose_buf
    local dock_a = drafted.docks[1]
    vim.api.nvim_buf_set_lines(draft_buf, 0, -1, false, { "keep", "me" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft_buf })
    vim.api.nvim_win_set_cursor(dock_a.compose_win, { 2, 0 })
    vim.api.nvim_set_current_win(dock_a.compose_win)
    assert(browser.dock(scope, tab_b))
    assert.are.same(dock_a.compose_win, vim.api.nvim_get_current_win())

    local before = store.count(scope.key)
    local result, err = browser.compose_from_diff(scope, tab_b,
      model.target_line("new/name.lua", "right", 6), {})

    assert.is_nil(result)
    assert.are.same("browser already has a compose draft", err)
    local after = assert(browser.snapshot(scope))
    assert.are.same(draft_buf, after.compose_buf)
    assert.are.same("keep\nme", after.state.draft.body)
    assert.are.same(2, #after.docks)
    assert.are.same(before, store.count(scope.key))
    assert.are.same(dock_a.compose_win, vim.api.nvim_get_current_win())
    assert.are.same(draft_buf, vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win()))
    assert.are.same({ 2, 0 }, vim.api.nvim_win_get_cursor(dock_a.compose_win))
    assert.are.same("New note: left line 2 old/name.lua", winbar(dock_a.compose_win))
  end)

  -- guarantee: DiffComposeRespectsLiveDraft
  it("re-docks a preserved hidden draft and focuses it instead of starting another", function()
    local tab, snapshot = new_review("diff-hidden-draft")
    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()
    local drafted = assert(browser.snapshot(scope))
    local draft_buf = drafted.compose_buf
    vim.api.nvim_buf_set_lines(draft_buf, 0, -1, false, { "hidden dirty" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft_buf })
    assert(browser.review_closed(scope, tab))
    vim.wait(20)
    local hidden = assert(browser.snapshot(scope))
    assert.are.same(0, #hidden.docks)
    assert.are.same(0, #vim.fn.win_findbuf(draft_buf))

    local next_tab, next_snapshot = new_review("diff-hidden-draft-next")
    focus_pane(next_tab, next_snapshot.left_buf, 3)
    commands.add()

    local after = assert(browser.snapshot(scope))
    assert.are.same(draft_buf, after.compose_buf)
    assert.are.same("hidden dirty", after.state.draft.body)
    assert.are.same(1, #after.docks)
    assert.are.same(next_tab, after.docks[1].review_tab)
    assert.are.same(after.compose_buf, vim.api.nvim_win_get_buf(after.docks[1].compose_win))
    assert.are.same(after.docks[1].compose_win, vim.api.nvim_get_current_win())
    assert.are.same(0, store.count(scope.key))
    assert.is_true(message_matches("already has a compose draft"))
  end)

  -- guarantee: StartingComposeFromDiffInDockedBrowser
  it("rebuilds a dock whose compose window closed out of band before composing", function()
    local tab, snapshot = new_review("diff-dead-dock")
    assert(browser.open(scope, nil))
    assert(browser.review_opened(scope, tab))
    assert(browser.revalidate(scope, tab, { session_generation = -1 }))
    local dead = assert(browser.snapshot(scope))
    local dead_dock = dead.docks[1]
    assert.are.same(-1, dead_dock.session_generation)
    vim.api.nvim_win_close(dead_dock.compose_win, true)
    vim.wait(20)
    local still_dead = assert(browser.snapshot(scope))
    assert.are.same(1, #still_dead.docks)
    assert.is_false(vim.api.nvim_win_is_valid(still_dead.docks[1].compose_win))

    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()

    local composed = assert(browser.snapshot(scope))
    assert.are.same(1, #composed.docks)
    assert.is_not_nil(composed.state.draft)
    local rebuilt = composed.docks[1]
    assert.is_true(vim.api.nvim_win_is_valid(rebuilt.compose_win))
    assert.are.same(composed.compose_buf, vim.api.nvim_win_get_buf(rebuilt.compose_win))
    assert.are.same(rebuilt.compose_win, vim.api.nvim_get_current_win())
    assert.are.same(0, store.count(scope.key))

    -- A later add is not permanently blocked by the live draft.
    invoke(composed.compose_buf, "<Esc>")
    vim.wait(20)
    assert.is_nil(browser.snapshot(scope).state.draft)
    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()
    local retried = assert(browser.snapshot(scope))
    assert.is_not_nil(retried.state.draft)
    assert.are.same(1, #retried.docks)
    assert.are.same(0, store.count(scope.key))
  end)

  -- guarantee: StartingComposeFromDiffInDockedBrowser
  it("reconciles a dead dock after a failed rebuild and allows the next compose", function()
    local tab, snapshot = new_review("diff-rebuild-failure")
    assert(browser.open(scope, nil))
    assert(browser.review_opened(scope, tab))
    local docked = assert(browser.snapshot(scope))
    local dead = docked.docks[1]
    vim.api.nvim_win_close(dead.compose_win, true)

    local original_set = vim.api.nvim_set_option_value
    local injected = false
    vim.api.nvim_set_option_value = function(name, value, opts)
      if name == "winbar" and not injected then
        injected = true
        error("injected rebuild winbar failure")
      end
      return original_set(name, value, opts)
    end
    local rebuilt, rebuild_err = browser.revalidate(scope, tab, { session_generation = -1 })
    vim.api.nvim_set_option_value = original_set
    assert.is_nil(rebuilt)
    assert.matches("injected rebuild winbar failure", rebuild_err)
    assert.is_true(injected)

    -- The runtime map was already cleared by close_dock; the pure projection
    -- must be reconciled too, or every later compose reports "already docked".
    local failed = assert(browser.snapshot(scope))
    assert.are.same({}, failed.state.docks)
    assert.is_nil(failed.state.draft)
    assert.is_nil(failed.compose_buf)
    assert.is_false(vim.api.nvim_win_is_valid(dead.list_win))
    vim.wait(30)
    assert.are.same({}, browser.snapshot(scope).state.docks)

    local target = model.target_line("old/name.lua", "left", 2)
    local composed = assert(browser.compose_from_diff(scope, tab, target, {}))
    assert.are.same(1, #composed.state.docks)
    assert.is_not_nil(composed.state.draft)
    assert.are.same(target, composed.state.draft.anchor)
    local rebuilt_dock = composed.docks[1]
    assert.is_true(vim.api.nvim_win_is_valid(rebuilt_dock.list_win))
    assert.is_true(vim.api.nvim_win_is_valid(rebuilt_dock.compose_win))
    assert.are.same(composed.compose_buf, vim.api.nvim_win_get_buf(rebuilt_dock.compose_win))
    assert.are.same(rebuilt_dock.compose_win, vim.api.nvim_get_current_win())
    assert.are.same(0, store.count(scope.key))
  end)

  -- guarantee: DiffComposeRespectsLiveDraft
  it("rolls back a draft when compose focus fails and allows a later add", function()
    local tab, snapshot = new_review("diff-focus-failure")
    assert(browser.open(scope, nil))
    assert(browser.review_opened(scope, tab))
    focus_pane(tab, snapshot.left_buf, 2)

    local original_set = vim.api.nvim_set_option_value
    local injected = false
    vim.api.nvim_set_option_value = function(name, value, opts)
      if name == "winbar" and not injected then
        injected = true
        error("injected winbar failure")
      end
      return original_set(name, value, opts)
    end
    local called, call_err = pcall(commands.add)
    vim.api.nvim_set_option_value = original_set
    assert.is_true(called, call_err)

    local failed = assert(browser.snapshot(scope))
    assert.is_nil(failed.state.draft)
    assert.is_nil(failed.compose_buf)
    assert.are.same(0, store.count(scope.key))
    assert.is_true(message_matches("injected winbar failure"))
    assert.are.same(1, #failed.docks)
    assert.is_true(vim.api.nvim_win_is_valid(failed.docks[1].compose_win))
    assert.are.same(failed.preview_buf, vim.api.nvim_win_get_buf(failed.docks[1].compose_win))
    assert.are.same("Preview", winbar(failed.docks[1].compose_win))

    -- The failed draft must not keep the next add blocked as "already drafting".
    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()
    local retried = assert(browser.snapshot(scope))
    assert.is_not_nil(retried.state.draft)
    assert.is_not_nil(retried.compose_buf)
    assert.are.same(retried.compose_buf,
      vim.api.nvim_win_get_buf(retried.docks[1].compose_win))
    assert.are.same(0, store.count(scope.key))
  end)

  -- guarantee: DiffAddAndFileRouteToCompose
  it("rejects a panel or gutter buffer without mutating the browser", function()
    local tab, snapshot = new_review("diff-panel")
    local home = assert(browser.open(scope, nil))
    assert.is_true(home.state.home_visible)
    local generation = home.state.generation

    focus_pane(tab, snapshot.left_buf, 2)
    local panel = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(0, panel)

    commands.add()

    local after = assert(browser.snapshot(scope))
    assert.are.same(generation, after.state.generation)
    assert.is_true(after.state.home_visible)
    assert.is_nil(after.state.draft)
    assert.are.same(0, store.count(scope.key))
    assert.is_true(message_matches("not on a diff pane"))
    assert.are.same(0, input_calls)
  end)

  -- guarantee: DiffAddAndFileRouteToCompose
  it("rejects an unattached tab without opening a browser", function()
    vim.cmd("tabnew")

    commands.file()

    assert.is_nil(browser.snapshot(scope))
    assert.are.same(0, store.count(scope.key))
    assert.is_true(message_matches("no hunknotes attachment"))
    assert.are.same(0, input_calls)
  end)

  -- guarantee: DiffAddAndFileRouteToCompose
  it("rejects a stale captured engine session before resolving or opening", function()
    local tab, snapshot = new_review("diff-stale")
    focus_pane(tab, snapshot.left_buf, 2)
    local newer = vim.deepcopy(snapshot)
    newer.id = "diff-stale-newer"
    snapshots[tab] = newer

    commands.add()

    assert.is_nil(browser.snapshot(scope))
    assert.are.same(0, store.count(scope.key))
    assert.is_true(message_matches("captured DiffBandit session is no longer active"))
    assert.are.same(0, input_calls)
  end)

  -- guarantee: DiffAddAndFileRouteToCompose
  it("rejects a non-diff engine snapshot as a non-diff context", function()
    local tab, snapshot = new_review("diff-nondiff")
    focus_pane(tab, snapshot.left_buf, 2)
    local panel = vim.deepcopy(snapshot)
    panel.kind = "panel"
    snapshots[tab] = panel

    commands.add()

    assert.is_nil(browser.snapshot(scope))
    assert.are.same(0, store.count(scope.key))
    assert.is_true(message_matches("not a diff review"))
    assert.are.same(0, input_calls)
  end)

  -- guarantee: DiffAddAndFileRouteToCompose
  it("rejects a missing active diff session without opening a browser", function()
    local tab, snapshot = new_review("diff-no-session")
    focus_pane(tab, snapshot.left_buf, 2)
    snapshots[tab] = nil

    commands.add()

    assert.is_nil(browser.snapshot(scope))
    assert.are.same(0, store.count(scope.key))
    assert.is_true(message_matches("no active DiffBandit session"))
    assert.are.same(0, input_calls)
  end)

  -- guarantee: DiffAddAndFileRouteToCompose
  it("rejects a review tab already docked by another project without opening home", function()
    local tab, snapshot = new_review("diff-owner")
    local other_scope = h.scope("diff-compose-other", "main")
    assert(browser.open(other_scope, {}, {
      load = function(_, callback) callback({}, nil) end,
    }))
    assert(browser.dock(other_scope, tab))
    local other_generation = browser.snapshot(other_scope).state.generation

    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()

    assert.is_nil(browser.snapshot(scope))
    assert.are.same(other_generation, browser.snapshot(other_scope).state.generation)
    assert.are.same(0, store.count(scope.key))
    assert.is_true(message_matches("already has a dock"))
    assert.are.same(0, input_calls)
  end)

  -- guarantee: DiffAddAndFileRouteToCompose
  it("never prompts through the UI input callback for add or file", function()
    local tab, snapshot = new_review("diff-no-popup")
    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()
    local drafted = assert(browser.snapshot(scope))
    invoke(drafted.compose_buf, "<Esc>")
    vim.wait(20)
    assert.is_nil(browser.snapshot(scope).state.draft)
    assert.are.same(0, input_calls)

    vim.api.nvim_win_set_buf(0, snapshot.right_buf)
    commands.file()
    assert.is_not_nil(browser.snapshot(scope).state.draft)
    assert.are.same(0, input_calls)
  end)

  -- contract invariant: DiffNoteMarkRendering.LineAndRangeNotesMarkTargetLine
  -- guarantee: DiffAddAndFileRouteToCompose
  it("saves a diff-triggered draft on :w with review origin, mark, and list focus", function()
    local tab, snapshot = new_review("diff-save")
    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()
    local drafted = assert(browser.snapshot(scope))
    local draft_buf = drafted.compose_buf
    local dock = drafted.docks[1]
    assert.are.same(dock.compose_win, vim.api.nvim_get_current_win())

    vim.api.nvim_buf_set_lines(draft_buf, 0, -1, false, { "review saved note" })
    vim.cmd("write")
    vim.wait(50)

    local saved = browser.snapshot(scope)
    assert.is_nil(saved.state.draft)
    assert.is_nil(saved.compose_buf)
    assert.are.same(saved.preview_buf, vim.api.nvim_win_get_buf(dock.compose_win))
    assert.are.same(dock.list_win, vim.api.nvim_get_current_win())
    local selected = browser.selected_note(scope, dock.list_win)
    assert.are.same(browser.compose_header(nil, selected), winbar(dock.compose_win))
    assert.matches("^Preview", winbar(dock.compose_win))

    local persisted
    for _, note in ipairs(store.for_project(scope.key)) do
      if note.text == "review saved note" then
        persisted = note
      end
    end
    assert.is_not_nil(persisted)
    assert.are.same(model.target_line("old/name.lua", "left", 2), persisted.target)
    assert.are.same(scope.branch_name, persisted.branch_name)
    assert.are.same(scope.commit_oid, persisted.commit_oid)
    assert.are.same(scope.commit_sha, persisted.commit_sha)

    local left_marks = vim.api.nvim_buf_get_extmarks(snapshot.left_buf,
      marks.namespace(), 0, -1, { details = true })
    local right_marks = vim.api.nvim_buf_get_extmarks(snapshot.right_buf,
      marks.namespace(), 0, -1, { details = true })
    assert.are.same(1, #left_marks)
    assert.are.same(0, #right_marks)
    assert.are.same(1, left_marks[1][2])
    assert.are.same("📝", left_marks[1][4].virt_text[1][1])
    assert.are.same("eol", left_marks[1][4].virt_text_pos)
  end)

  -- obligation: rule-success.CancellingCompose
  it("abandons a diff-triggered draft with <Esc> and returns to the list", function()
    local tab, snapshot = new_review("diff-esc")
    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()
    local drafted = assert(browser.snapshot(scope))
    local draft_buf = drafted.compose_buf
    local dock = drafted.docks[1]
    vim.api.nvim_buf_set_lines(draft_buf, 0, -1, false, { "discard this" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft_buf })

    invoke(draft_buf, "<Esc>")
    vim.wait(20)

    local cancelled = browser.snapshot(scope)
    assert.is_nil(cancelled.state.draft)
    assert.is_nil(cancelled.compose_buf)
    assert.are.same(0, store.count(scope.key))
    assert.are.same(dock.list_win, vim.api.nvim_get_current_win())
    assert.are.same(cancelled.preview_buf, vim.api.nvim_win_get_buf(dock.compose_win))
    assert.matches("^Preview", winbar(dock.compose_win))
  end)

  -- obligation: rule-success.CancellingCompose
  it("deletes the draft and focuses the list when the close winbar update fails", function()
    local tab, snapshot = new_review("diff-close-winbar")
    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()
    local first = assert(browser.snapshot(scope))
    invoke(first.compose_buf, "<Esc>")
    vim.wait(20)
    local idle = assert(browser.snapshot(scope))
    assert.is_nil(idle.state.draft)
    local dock = assert(dock_for(idle, tab))

    -- Reopen from the primed idle preview so the cancel path's pre-close
    -- sync is cache-only; the injected failure therefore lands in close_draft
    -- after its cleanup, not in the apply_result preview sync before it.
    vim.api.nvim_set_current_win(dock.list_win)
    invoke(idle.list_buf, "i")
    local drafting = assert(browser.snapshot(scope))
    assert.is_not_nil(drafting.state.draft)
    local draft_buf = drafting.compose_buf

    local original_set = vim.api.nvim_set_option_value
    local winbar_attempts = 0
    vim.api.nvim_set_option_value = function(name, value, opts)
      if name == "winbar" then
        winbar_attempts = winbar_attempts + 1
        error("injected close winbar failure")
      end
      return original_set(name, value, opts)
    end
    local called, call_err = pcall(function()
      invoke(draft_buf, "<Esc>")
    end)
    vim.api.nvim_set_option_value = original_set
    assert.is_true(called, call_err)
    assert.are.same(1, winbar_attempts)
    vim.wait(30)

    local closed = assert(browser.snapshot(scope))
    assert.is_nil(closed.state.draft)
    assert.is_nil(closed.compose_buf)
    assert.is_false(vim.api.nvim_buf_is_valid(draft_buf))
    assert.are.same(dock.list_win, vim.api.nvim_get_current_win())
    assert.are.same(closed.preview_buf, vim.api.nvim_win_get_buf(dock.compose_win))
  end)

  -- obligation: rule-success.LeavingDraftSavesNewNote
  it("saves a dirty diff-triggered draft on BufLeave without hijacking focus", function()
    local tab, snapshot = new_review("diff-leave")
    focus_pane(tab, snapshot.left_buf, 2)
    commands.add()
    local drafted = assert(browser.snapshot(scope))
    local draft_buf = drafted.compose_buf
    local dock = drafted.docks[1]
    vim.api.nvim_buf_set_lines(draft_buf, 0, -1, false, { "leave saved", "second line" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = draft_buf })

    -- Create the destination without entering it, so the draft stays focused
    -- until the explicit switch that should fire BufLeave.
    local dest_buf = vim.api.nvim_create_buf(false, true)
    local dest = vim.api.nvim_open_win(dest_buf, false, {
      split = "below",
      win = dock.list_win,
      height = 4,
    })

    vim.api.nvim_set_current_win(dest)
    vim.wait(40)

    local left = browser.snapshot(scope)
    assert.is_nil(left.state.draft)
    assert.is_nil(left.compose_buf)
    assert.are.same(dest, vim.api.nvim_get_current_win())
    assert.are.same(left.preview_buf, vim.api.nvim_win_get_buf(dock.compose_win))
    assert.matches("^Preview", winbar(dock.compose_win))
    local saved
    for _, note in ipairs(store.for_project(scope.key)) do
      if note.text == "leave saved\nsecond line" then
        saved = note
      end
    end
    assert.is_not_nil(saved)
    assert.are.same(scope.branch_name, saved.branch_name)
    assert.are.same(scope.commit_oid, saved.commit_oid)
    assert.are.same(scope.commit_sha, saved.commit_sha)
  end)
end)
