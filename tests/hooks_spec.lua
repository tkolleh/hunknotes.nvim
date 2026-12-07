local hooks = require("hunknotes.hooks")
local session = require("hunknotes.session")
local store = require("hunknotes.store")
local storage = require("hunknotes.storage")
local marks = require("hunknotes.marks")
local keymaps = require("hunknotes.keymaps")
local model = require("hunknotes.model")
local scope_mod = require("hunknotes.scope")

describe("hunknotes.hooks", function()
  local left_buf, right_buf, snapshot, test_scope

  before_each(function()
    session.reset()
    store.reset()
    marks.reset()
    keymaps.reset()

    left_buf = vim.api.nvim_create_buf(false, true)
    right_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(left_buf, 0, -1, false, { "a", "b", "c" })
    vim.api.nvim_buf_set_lines(right_buf, 0, -1, false, { "x", "y", "z" })

    snapshot = {
      id = "sess-1",
      tabpage = 1,
      kind = "diff",
      git_root = "/repo",
      left_buf = left_buf,
      right_buf = right_buf,
      left_relpath = "a.txt",
      right_relpath = "a.txt",
    }
    package.loaded["diffbandit"] = { get_session = function() return snapshot end }

    -- Stub scope resolution (no git shell in tests).
    test_scope = {
      identity = "test-scope",
      key = "test-scope",
      label = "main",
      project_root = "/repo",
      branch_name = "main",
      commit_sha = "abc1234",
      short_sha = "abc1234",
      commit_oid = string.rep("a", 40),
      pinned = false,
    }
    scope_mod.resolve = function()
      return vim.deepcopy(test_scope)
    end
  end)

  after_each(function()
    package.loaded["diffbandit"] = nil
    storage.clear("test-scope")
  end)

  local function left_map()
    return vim.api.nvim_buf_call(left_buf, function()
      return vim.fn.maparg("<localleader>ha", "n", false, true)
    end)
  end

  local function left_file_map()
    return vim.api.nvim_buf_call(left_buf, function()
      return vim.fn.maparg("<localleader>hf", "n", false, true)
    end)
  end

  local function capture_visual_range(cursor, keys)
    local commands = require("hunknotes.commands")
    local original_add = commands.add
    local captured, captured_mode
    commands.add = function(range)
      captured = range
      captured_mode = vim.api.nvim_get_mode().mode
    end

    vim.api.nvim_win_set_buf(0, right_buf)
    vim.api.nvim_win_set_cursor(0, { cursor, 0 })
    -- Stale marks must not be consulted: the mapping reads the live selection.
    vim.fn.setpos("'<", { 0, 3, 1, 0 })
    vim.fn.setpos("'>", { 0, 3, 1, 0 })
    local map = vim.api.nvim_buf_call(right_buf, function()
      return vim.fn.maparg("<localleader>ha", "v", false, true)
    end)
    assert.is_not_nil(map.callback)

    vim.cmd("normal! " .. keys)
    local ok, call_err = pcall(map.callback)
    commands.add = original_add
    assert.is_true(ok, call_err)
    return captured, captured_mode
  end

  it("on_session_open attaches, loads persisted notes, sets keymaps", function()
    storage.insert("test-scope", model.note("1", "a", "x", model.target_line("a.txt", "left", 1)))
    hooks.on_session_open(snapshot)
    local att = session.get(1)
    assert.is_not_nil(att)
    assert.are.same("test-scope", att.storage_scope)
    assert.are.same("main", att.scope_label)
    assert.is_not_nil(left_map().lhs)
    assert.is_not_nil(left_file_map().lhs)
    -- the persisted note rendered with its canonical scope attached
    assert.are.same(1, #vim.api.nvim_buf_get_extmarks(left_buf, marks.namespace(), 0, -1, {}))
    assert.are.same("test-scope", store.for_project("test-scope")[1].scope)
  end)

  it("adds a range note from a forward visual selection", function()
    hooks.on_session_open(snapshot)
    local captured, captured_mode = capture_visual_range(1, "Vj")
    assert.are.same({ first = 1, last = 2 }, captured)
    assert.are.same("n", captured_mode)
    assert.are.same("n", vim.api.nvim_get_mode().mode)
  end)

  it("normalizes a reversed visual selection", function()
    hooks.on_session_open(snapshot)
    local captured, captured_mode = capture_visual_range(3, "Vk")
    assert.are.same({ first = 2, last = 3 }, captured)
    assert.are.same("n", captured_mode)
  end)

  it("ignores non-diff sessions", function()
    hooks.on_session_open({ id = "m", tabpage = 2, kind = "merge", git_root = "/repo" })
    assert.is_nil(session.get(2))
  end)

  it("reports a missing git root without manufacturing an attachment", function()
    local messages = {}
    local original_notify = vim.notify
    vim.notify = function(message)
      messages[#messages + 1] = message
    end
    hooks.on_session_open({ id = "s", tabpage = 2, kind = "diff", left_buf = left_buf, right_buf = right_buf })
    vim.notify = original_notify

    assert.is_nil(session.get(2))
    assert.are.same({ "hunknotes: not a git repository" }, messages)
  end)

  it("on_file_changed re-renders marks for the new file", function()
    hooks.on_session_open(snapshot)
    store.add("test-scope", model.note("1", "a", "x", model.target_line("a.txt", "left", 1)))
    hooks.on_file_changed({ tabpage = 1 })
    assert.are.same(1, #vim.api.nvim_buf_get_extmarks(left_buf, marks.namespace(), 0, -1, {}))
  end)

  it("on_queue_changed re-renders marks when the queue rebuilds", function()
    hooks.on_session_open(snapshot)
    store.add("test-scope", model.note("1", "a", "x", model.target_line("a.txt", "left", 1)))
    hooks.on_queue_changed({ tabpage = 1 })
    assert.are.same(1, #vim.api.nvim_buf_get_extmarks(left_buf, marks.namespace(), 0, -1, {}))
  end)

  it("on_session_close detaches: clears keymaps, marks, and attachment", function()
    hooks.on_session_open(snapshot)
    store.add("test-scope", model.note("1", "a", "x", model.target_line("a.txt", "left", 1)))
    hooks.on_file_changed({ tabpage = 1 })
    assert.are.same(1, #vim.api.nvim_buf_get_extmarks(left_buf, marks.namespace(), 0, -1, {}))

    hooks.on_session_close({ tabpage = 1 })
    assert.is_nil(session.get(1))
    assert.are.same(0, #vim.api.nvim_buf_get_extmarks(left_buf, marks.namespace(), 0, -1, {}))
    assert.is_nil(left_map().lhs)
    assert.is_nil(left_file_map().lhs)
  end)

  it("reopening after review close preserves scope, notes, and monotonic generations", function()
    hooks.on_session_open(snapshot)
    local first = session.get(1)
    local added = store.add("test-scope", model.note("1", "a", "x", model.target_line("a.txt", "left", 1)))
    assert.are.same("test-scope", added.scope)

    hooks.on_session_close({ tabpage = 1 })
    assert.are.same(1, store.count("test-scope"))
    assert.is_true(storage.exists("test-scope"))
    assert.are.same("main", session.get_scope("test-scope").branch_name)

    hooks.on_session_open(snapshot)
    local reopened = session.get(1)
    assert.are.same(first.generation + 1, reopened.generation)
    assert.are.same("test-scope", reopened.storage_scope)
    assert.are.same("x", store.for_project("test-scope")[1].text)
    assert.are.same("test-scope", store.for_project("test-scope")[1].scope)
    assert.are.same(1, #vim.api.nvim_buf_get_extmarks(left_buf, marks.namespace(), 0, -1, {}))
  end)
end)
