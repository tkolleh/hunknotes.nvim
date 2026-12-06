-- browser_project_sharing_spec.lua — one runtime and one note set per project.
--
-- Two review origins (branches) of one project share one browser runtime, one
-- store cache, and one database; rows render each note's own origin sha, never
-- the viewer's. A different project keeps an independent runtime and notes.
-- Storage runs against a temporary HUNKNOTES_DATA_DIR.

local browser = require("hunknotes.browser")
local h = require("tests.browser_helpers")
local notes = require("hunknotes.notes")
local session = require("hunknotes.session")
local storage = require("hunknotes.storage")
local store = require("hunknotes.store")

local key = "aabbccddeeff"

local function main_scope()
  return h.scope(key, "main")
end

local function feature_scope()
  local scope = h.scope(key, "feature")
  scope.commit_sha = "7777aaa"
  scope.short_sha = "7777aaa"
  scope.commit_oid = string.rep("7", 40)
  return scope
end

describe("hunknotes project-shared browser runtime", function()
  before_each(function()
    browser.reset()
    session.reset()
    store.reset()
    vim.env.HUNKNOTES_DATA_DIR = vim.fn.tempname()
    vim.fn.mkdir(vim.env.HUNKNOTES_DATA_DIR, "p")
  end)

  after_each(function()
    browser.reset()
    session.reset()
    store.reset()
    vim.env.HUNKNOTES_DATA_DIR = nil
  end)

  -- obligation: invariant.OneBrowserPerProject
  -- obligation: invariant.NotesBrowser.OpenBrowserRowsMatchProject
  -- obligation: entity-relationship.Project.notes
  it("shares one runtime, one database, and one note set across two branches of one project", function()
    local main = main_scope()
    local feature = feature_scope()
    local from_main = h.note(main, "main-note", 100)
    local from_feature = h.note(feature, "feature-note", 200)
    assert(store.add(key, from_main))
    assert(store.add(key, from_feature))

    local opened = assert(browser.open(main, nil))
    assert.are.same(2, #opened.state.ordered_notes)

    -- Opening the same project from another branch focuses the SAME runtime.
    local focused, focus_err = browser.open(feature, nil)
    assert.is_nil(focus_err)
    assert.are.same(opened.list_buf, focused.list_buf)
    assert.are.same(opened.state.generation, focused.state.generation)

    -- Both origins' notes are visible in recency order.
    local state = browser.snapshot(main).state
    assert.are.same({ "feature-note", "main-note" }, vim.tbl_map(function(note)
      return note.id
    end, state.ordered_notes))

    -- Rows render each note's own origin sha; the feature row never borrows
    -- the main viewer's sha, and both origins share one database file.
    local lines = vim.api.nvim_buf_get_lines(opened.list_buf, 0, -1, false)
    assert.is_not_nil(lines[2]:find("7777aaa", 1, true))
    assert.is_nil(lines[2]:find(main.commit_sha, 1, true))
    assert.is_not_nil(lines[3]:find(main.commit_sha, 1, true))
    assert.are.same(storage.path_for(key), storage.path_for(main.key))
    assert.are.same(storage.path_for(key), storage.path_for(feature.key))
  end)

  -- obligation: invariant.ProjectIdentityIsUnique
  it("keeps different projects fully isolated: separate runtimes, caches, and databases", function()
    local main = main_scope()
    assert(store.add(key, h.note(main, "a", 100)))
    local other = h.scope("ffeeddccbbaa", "main")
    assert(store.add(other.key, h.note(other, "b", 100)))

    local opened = assert(browser.open(main, nil))
    local other_opened = assert(browser.open(other, nil))

    assert.are_not.same(opened.list_buf, other_opened.list_buf)
    assert.are.same({ "a" }, vim.tbl_map(function(note)
      return note.id
    end, browser.snapshot(main).state.ordered_notes))
    assert.are.same({ "b" }, vim.tbl_map(function(note)
      return note.id
    end, browser.snapshot(other).state.ordered_notes))
    assert.are_not.same(storage.path_for(key), storage.path_for(other.key))

    -- A foreign-project note is rejected by the main project's browser.
    local foreign = h.note(other, "c", 300)
    local result, err = browser.transition(browser.snapshot(main).state, {
      kind = "notes_changed",
      notes = { foreign },
    })
    assert.is_nil(result)
    assert.matches("belongs to project ffeeddccbbaa", err)
  end)

  -- obligation: rule-success.SavingNewDraft
  it("stamps a docked compose add with the dock's review origin on the pure and durable note", function()
    local main = main_scope()
    local state = h.open(main)
    -- The pure transition falls back to the runtime scope's origin when the
    -- event carries none.
    local draft_result = browser.transition(state, {
      kind = "compose_at_cursor",
      target = require("hunknotes.model").target_line("a.lua", "left", 4),
    })
    assert.is_not_nil(draft_result)
    local saved = browser.transition(draft_result.state, {
      kind = "save_new",
      note_id = "shared-add",
      author = "alice",
      body = "shared note",
      now = 500,
    })
    assert.is_not_nil(saved)
    local pure_note = saved.state.ordered_notes[1]
    assert.are.same(main.branch_name, pure_note.branch_name)
    assert.are.same(main.commit_oid, pure_note.commit_oid)
    assert.are.same(main.commit_sha, pure_note.commit_sha)

    -- The durable path (prepare_mutation) passes the dock's review origin
    -- through deps.add_target so the persisted note matches the pure note.
    local origin_seen
    local opened = assert(browser.open(main, nil, {
      add_target = function(project, body, anchor, opts)
        origin_seen = opts and opts.origin or nil
        local note = notes.build_target(project, body, anchor, opts)
        return store.add(project, note)
      end,
    }))
    local tab = vim.api.nvim_get_current_tabpage()
    session.capture(tab, {
      id = "shared-add-review",
      tabpage = tab,
      kind = "diff",
      git_root = "/repo",
    }, main)
    assert(browser.dock(main, tab))
    local docks = browser.snapshot(main).docks
    assert.are.same(1, #docks)
    vim.api.nvim_set_current_win(docks[1].list_win)
    vim.api.nvim_win_set_cursor(docks[1].list_win, { 2, 0 })
    assert(browser.dispatch(main, {
      kind = "compose_at_cursor",
      target = require("hunknotes.model").target_line("a.lua", "left", 4),
    }))
    -- Compose focuses the dock's own compose window, not the home one.
    local docked = browser.snapshot(main).docks[1]
    vim.api.nvim_set_current_win(docked.compose_win)
    local draft = browser.snapshot(main).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "durable shared" })
    vim.cmd("write")
    vim.wait(20)

    assert.is_not_nil(origin_seen)
    assert.are.same(main.branch_name, origin_seen.branch_name)
    assert.are.same(main.commit_oid, origin_seen.commit_oid)
    assert.are.same(main.commit_sha, origin_seen.commit_sha)
    local persisted = store.for_project(main.key)[1]
    assert.is_not_nil(persisted)
    assert.are.same(main.commit_sha, persisted.commit_sha)
  end)

  it("leaves origin absent for a home compose when no resolvable worktree origin exists", function()
    local main = main_scope()
    local origin_seen
    local opened = assert(browser.open(main, nil, {
      add_target = function(project, body, anchor, opts)
        origin_seen = opts and opts.origin or nil
        local note = notes.build_target(project, body, anchor, opts)
        return store.add(project, note)
      end,
    }))
    vim.api.nvim_set_current_win(opened.list_win)
    vim.api.nvim_win_set_cursor(opened.list_win, { 1, 0 })
    assert(browser.dispatch(main, {
      kind = "compose_at_cursor",
      target = require("hunknotes.model").target_line("a.lua", "left", 4),
    }))
    vim.api.nvim_set_current_win(opened.compose_win)
    local draft = browser.snapshot(main).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "home add" })
    vim.cmd("write")
    vim.wait(20)

    assert.is_not_nil(origin_seen)
    assert.is_nil(origin_seen.branch_name)
    assert.is_nil(origin_seen.commit_oid)
    assert.is_nil(origin_seen.commit_sha)
    local persisted = store.for_project(main.key)[1]
    assert.is_nil(persisted.branch_name)
    assert.is_nil(persisted.commit_oid)
    assert.is_nil(persisted.commit_sha)
  end)
end)
