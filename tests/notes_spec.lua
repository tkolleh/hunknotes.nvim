local notes = require("hunknotes.notes")
local session = require("hunknotes.session")
local store = require("hunknotes.store")
local marks = require("hunknotes.marks")
local model = require("hunknotes.model")

describe("hunknotes.notes", function()
  local left_buf, right_buf, panel_buf, snapshot
  local SCOPE = "test-scope"

  before_each(function()
    session.reset()
    store.reset()
    marks.reset()

    left_buf = vim.api.nvim_create_buf(false, true)
    right_buf = vim.api.nvim_create_buf(false, true)
    panel_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(left_buf, 0, -1, false, { "a1", "a2", "a3" })
    vim.api.nvim_buf_set_lines(right_buf, 0, -1, false, { "b1", "b2", "b3" })

    snapshot = {
      id = "sess-1",
      tabpage = 1,
      kind = "diff",
      git_root = "/repo",
      left_buf = left_buf,
      right_buf = right_buf,
      left_relpath = "old/name.lua",
      right_relpath = "new/name.lua",
      left_path = "/repo/old/name.lua",
      right_path = "/repo/new/name.lua",
    }
    package.loaded["diffbandit"] = { get_session = function() return snapshot end }

    session.capture(1, snapshot, { key = SCOPE, label = "main" })
  end)

  after_each(function()
    package.loaded["diffbandit"] = nil
  end)

  local function focus(bufnr, line)
    vim.api.nvim_win_set_buf(0, bufnr)
    vim.api.nvim_win_set_cursor(0, { line or 1, 0 })
  end

  local function add_at(target, text, opts)
    return notes.add_target(SCOPE, text, target, vim.tbl_extend("force", { author = "alice" }, opts or {}))
  end

  it("removes the former non-browser quick-add entry point", function()
    assert.is_nil(notes.add)
  end)

  -- obligation: rule-success.StartingComposeFromDiffOpensAndDocksBrowser
  it("resolves a left line target from the left pane (rename: old path)", function()
    focus(left_buf, 2)
    local target, err = notes.resolve(1)
    assert.is_nil(err)
    assert.are.same(model.target_line("old/name.lua", "left", 2), target)

    local note, add_err = add_at(target, "hello")
    assert.is_nil(add_err)
    assert.are.same(target, note.target)
    assert.is_not_nil(note.id)
    assert.are.same(1, store.count(SCOPE))
  end)

  -- obligation: rule-success.StartingComposeFromDiffOpensAndDocksBrowser
  it("resolves a right line target from the right pane (rename: new path)", function()
    focus(right_buf, 1)
    local target, err = notes.resolve(1)
    assert.is_nil(err)
    assert.are.same(model.target_line("new/name.lua", "right", 1), target)
  end)

  -- guarantee: DiffAddAndFileRouteToCompose
  it("rejects resolving from a panel/gutter buffer", function()
    focus(panel_buf, 1)
    local target, err = notes.resolve(1)
    assert.is_nil(target)
    assert.are.same("not on a diff pane", err)
    assert.are.same(0, store.count(SCOPE))
  end)

  -- obligation: invariant.NoteTarget.AnchorLinesArePositiveAndOrdered
  it("normalizes a reversed visual range from the selection", function()
    focus(left_buf, 2)
    local target, err = notes.resolve(1, { first = 3, last = 1 })
    assert.is_nil(err)
    assert.are.same(model.target_range("old/name.lua", "left", 1, 3), target)
  end)

  -- obligation: rule-success.StartingComposeFromDiffOpensAndDocksBrowser
  it("resolves a file target for the active pane", function()
    focus(right_buf, 1)
    local target, err = notes.resolve(1, nil, true)
    assert.is_nil(err)
    assert.are.same(model.target_file("new/name.lua"), target)
  end)

  it("rejects empty text at the durable add_target boundary", function()
    local note, err = add_at(model.target_line("old/name.lua", "left", 1), "")
    assert.is_nil(note)
    assert.are.same("empty note", err)
    assert.are.same(0, store.count(SCOPE))
  end)

  -- contract invariant: DiffNoteMarkRendering.LineAndRangeNotesMarkTargetLine
  it("renders an added target as a mark after refreshing", function()
    focus(left_buf, 2)
    local target = assert(notes.resolve(1))
    assert(add_at(target, "hello"))
    marks.refresh(1, snapshot, store.for_project(SCOPE))

    assert.are.same(1, #vim.api.nvim_buf_get_extmarks(left_buf, marks.namespace(), 0, -1, {}))
    assert.are.same(0, #vim.api.nvim_buf_get_extmarks(right_buf, marks.namespace(), 0, -1, {}))
  end)

  it("lists the scope's notes", function()
    focus(left_buf, 2)
    local target = assert(notes.resolve(1))
    assert(add_at(target, "hello"))
    local list, err = notes.list(1)
    assert.is_nil(err)
    assert.are.same(1, #list)
    assert.are.same("hello", list[1].text)
  end)

  it("exports the scope's notes as Markdown with path and side", function()
    focus(left_buf, 2)
    local target = assert(notes.resolve(1))
    assert(add_at(target, "hello"))
    local md, err = notes.export_markdown(1)
    assert.is_nil(err)
    assert.matches("old/name.lua", md)
    assert.matches("left line 2", md)
    assert.matches("hello", md)
  end)

  it("stamps explicit origin metadata on add_target", function()
    local origin = {
      branch_name = "main",
      commit_oid = string.rep("d", 40),
      commit_sha = "ddd3333",
    }
    local target = model.target_line("old/name.lua", "left", 2)
    local note, err = add_at(target, "from review", { origin = origin })
    assert.is_nil(err)
    assert.are.same("main", note.branch_name)
    assert.are.same(string.rep("d", 40), note.commit_oid)
    assert.are.same("ddd3333", note.commit_sha)

    store.reset()
    local persisted
    for _, candidate in ipairs(store.load(SCOPE)) do
      if candidate.id == note.id then
        persisted = candidate
      end
    end
    assert.is_not_nil(persisted)
    assert.are.same("main", persisted.branch_name)
    assert.are.same(string.rep("d", 40), persisted.commit_oid)
    assert.are.same("ddd3333", persisted.commit_sha)
  end)

  it("keeps direct add_target without origin nil-origin", function()
    local note, err = add_at(model.target_line("old/name.lua", "left", 1), "no origin")
    assert.is_nil(err)
    assert.is_nil(note.branch_name)
    assert.is_nil(note.commit_oid)
    assert.is_nil(note.commit_sha)
    assert.are.same(1, store.count(SCOPE))
  end)
end)
