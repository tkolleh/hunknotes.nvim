-- project_git_integration_spec.lua — project identity over real git.
--
-- Two branches and two commits of one repository resolve to one project key,
-- one database path, and one note set; a clone is a distinct project with
-- isolated notes. Path aliases (symlinks, and /var versus /private/var on
-- macOS where the temp dir lives under /var) never create a second identity.
-- Every write/read uses a temporary HUNKNOTES_DATA_DIR; real git fixtures live
-- in temp directories only.
--
--   obligation: invariant.ProjectIdentityIsUnique
--   obligation: entity-fields.Project
--   obligation: invariant.Project.ProjectIdIsNonEmpty
--   obligation: entity-relationship.Project.notes

local scope = require("hunknotes.scope")
local storage = require("hunknotes.storage")
local store = require("hunknotes.store")
local model = require("hunknotes.model")
local browser = require("hunknotes.browser")
local config = require("hunknotes.config")
local session = require("hunknotes.session")

local function temp_dir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  return dir
end

local function git(dir, ...)
  local args = { "git", "-C", dir }
  for _, a in ipairs({ ... }) do
    args[#args + 1] = a
  end
  local out = vim.fn.system(args)
  return out, vim.v.shell_error
end

local function write(dir, path, lines)
  local f = io.open(dir .. "/" .. path, "w")
  f:write(table.concat(lines, "\n") .. "\n")
  f:close()
end

local function init_repo(dir, branch)
  git(dir, "init", "-q")
  git(dir, "-c", "commit.gpgsign=false", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init")
  if branch ~= nil then
    git(dir, "checkout", "-q", "-b", branch)
  end
end

describe("hunknotes project identity over real git", function()
  local original_data_dir

  before_each(function()
    store.reset()
    browser.reset()
    session.reset()
    config.merge({})
    original_data_dir = vim.env.HUNKNOTES_DATA_DIR
    vim.env.HUNKNOTES_DATA_DIR = temp_dir()
    vim.fn.mkdir(vim.env.HUNKNOTES_DATA_DIR, "p")
  end)

  after_each(function()
    store.reset()
    browser.reset()
    session.reset()
    vim.env.HUNKNOTES_DATA_DIR = original_data_dir
  end)

  it("shares one database path, cache, and note set across two branches and two commits", function()
    local dir = temp_dir()
    init_repo(dir, "main")
    local main_scope = assert(scope.resolve(dir))

    local first = {
      id = "on-main",
      author = "tester",
      text = "added on main",
      target = model.target_file("a.txt"),
      created_at = 100,
      branch_name = main_scope.branch_name,
      commit_oid = main_scope.commit_oid,
      commit_sha = main_scope.commit_sha,
    }
    assert(store.add(main_scope.key, first))

    -- New commit, then a new branch: same key, same DB path.
    git(dir, "-c", "commit.gpgsign=false", "-c", "user.email=t@t", "-c", "user.name=t",
      "commit", "-q", "--allow-empty", "-m", "second")
    git(dir, "checkout", "-q", "-b", "feature")
    local feature_scope = assert(scope.resolve(dir))

    assert.are.same(main_scope.key, feature_scope.key)
    assert.are.same(main_scope.project_root, feature_scope.project_root)
    assert.are.same(storage.path_for(main_scope.key), storage.path_for(feature_scope.key))
    assert.is_not_nil(storage.path_for(feature_scope.key):match("%.db$"))

    -- The feature branch sees the main-branch note through the shared cache.
    local second = {
      id = "on-feature",
      author = "tester",
      text = "added on feature",
      target = model.target_file("b.txt"),
      created_at = 200,
      branch_name = feature_scope.branch_name,
      commit_oid = feature_scope.commit_oid,
      commit_sha = feature_scope.commit_sha,
    }
    assert(store.add(feature_scope.key, second))
    assert.are.same(2, store.count(main_scope.key))
    assert.are.same(2, store.count(feature_scope.key))

    -- A pinned single-commit review of either commit shares the same DB.
    local first_oid = git(dir, "rev-parse", "HEAD~1"):gsub("%s+$", "")
    local pinned = assert(scope.for_commit(dir, first_oid))
    assert.are.same(main_scope.key, pinned.key)
    assert.are.same(storage.path_for(main_scope.key), storage.path_for(pinned.key))

    -- Durable rows carry each note's own origin, never the viewer's.
    local notes = assert(storage.select_all(feature_scope.key))
    assert.are.same(2, #notes)
    local by_id = {}
    for _, note in ipairs(notes) do
      by_id[note.id] = note
    end
    assert.are.same("main", by_id["on-main"].branch_name)
    assert.are.same(main_scope.commit_sha, by_id["on-main"].commit_sha)
    assert.are.same("feature", by_id["on-feature"].branch_name)
    assert.are.same(feature_scope.commit_sha, by_id["on-feature"].commit_sha)
    assert.is_not_nil(by_id["on-main"].commit_oid)
  end)

  it("keeps an independent clone a distinct project with isolated notes", function()
    local dir = temp_dir()
    init_repo(dir, "main")
    local clone = temp_dir()
    git(vim.fn.fnamemodify(dir, ":h"), "clone", "-q", dir, clone)

    local direct = assert(scope.resolve(dir))
    local cloned = assert(scope.resolve(clone))

    assert.are_not.same(direct.key, cloned.key)
    assert.are_not.same(direct.project_root, cloned.project_root)
    assert.are_not.same(storage.path_for(direct.key), storage.path_for(cloned.key))

    assert(store.add(direct.key, {
      id = "direct-only",
      author = "tester",
      text = "direct note",
      target = model.target_file("a.txt"),
      created_at = 100,
    }))
    assert.are.same(1, store.count(direct.key))
    assert.are.same(0, store.count(cloned.key))
    assert.are.same({}, assert(storage.select_all(cloned.key)))
    assert.are.same(1, #assert(storage.select_all(direct.key)))
  end)

  it("canonicalizes symlink and /var-style aliases to one project identity", function()
    -- tempname() lives under $TMPDIR; on macOS that is /var/folders/... which
    -- is the /private/var alias pair. Resolving through both spellings must
    -- yield one canonical root and one project id.
    local dir = temp_dir()
    init_repo(dir, "main")
    local real = vim.uv.fs_realpath(dir)
    assert.is_not_nil(real)

    local via_real = assert(scope.resolve(real))
    local via_alias = assert(scope.resolve(dir))
    assert.are.same(via_real.key, via_alias.key)
    assert.are.same(via_real.project_root, via_alias.project_root)
    if real ~= dir then
      -- A real alias pair was exercised (macOS /var versus /private/var).
      assert.is_true(dir:sub(1, 4) == "/var" or dir:sub(1, 11) == "/private/var")
      assert.are.same(storage.path_for(via_real.key), storage.path_for(via_alias.key))
    end

    -- A sibling symlink alias resolves to the same project too.
    local parent = temp_dir()
    local symlink = parent .. "/alias"
    vim.fn.system({ "ln", "-s", dir, symlink })
    local via_symlink = assert(scope.resolve(symlink))
    assert.are.same(via_real.key, via_symlink.key)
    assert.are.same(via_real.project_root, via_symlink.project_root)
  end)

  it("shares one project identity between a main checkout and its linked worktree", function()
    local dir = temp_dir()
    init_repo(dir, "main")
    local wt = temp_dir()
    git(dir, "worktree", "add", "-q", wt, "-b", "wt-branch")

    local main_scope = assert(scope.resolve(dir))
    local wt_scope = assert(scope.resolve(wt))
    assert.are.same(main_scope.key, wt_scope.key)
    assert.are.same(main_scope.project_root, wt_scope.project_root)
    assert.are.same("wt-branch", wt_scope.branch_name)
    assert.are.same(storage.path_for(main_scope.key), storage.path_for(wt_scope.key))
  end)

  it("captures the project's current worktree origin for home-browser composes", function()
    local dir = temp_dir()
    init_repo(dir, "main")
    local current = assert(scope.resolve(dir))

    local opened = assert(browser.open(current, nil, {
      load = function(_, callback)
        callback(store.for_project(current.key), nil)
      end,
    }))

    -- Home compose: no review attachment anywhere; anchor a line target.
    assert(browser.dispatch(current, {
      kind = "compose_at_cursor",
      target = model.target_line("a.lua", "left", 4),
    }))
    vim.api.nvim_set_current_win(opened.compose_win)
    local draft = browser.snapshot(current).compose_buf
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "home add" })
    vim.cmd("write")
    vim.wait(20)

    local first = store.for_project(current.key)[1]
    assert.is_not_nil(first)
    assert.are.same("main", first.branch_name)
    assert.are.same(current.commit_oid, first.commit_oid)
    assert.are.same(current.commit_sha, first.commit_sha)

    -- A new commit and branch re-resolve at save time: the next home compose
    -- stamps the NEW worktree origin, never the stale runtime scope.
    git(dir, "-c", "commit.gpgsign=false", "-c", "user.email=t@t", "-c", "user.name=t",
      "commit", "-q", "--allow-empty", "-m", "second")
    git(dir, "checkout", "-q", "-b", "feature")
    local moved = assert(scope.resolve(dir))

    assert(browser.dispatch(current, {
      kind = "compose_at_cursor",
      target = model.target_line("a.lua", "left", 5),
    }))
    vim.api.nvim_set_current_win(opened.compose_win)
    local second_draft = browser.snapshot(current).compose_buf
    vim.api.nvim_buf_set_lines(second_draft, 0, -1, false, { "home add 2" })
    vim.cmd("write")
    vim.wait(20)

    local by_text = {}
    for _, note in ipairs(store.for_project(current.key)) do
      by_text[note.text] = note
    end
    assert.are.same("feature", by_text["home add 2"].branch_name)
    assert.are.same(moved.commit_sha, by_text["home add 2"].commit_sha)
    assert.are_not.same(current.commit_sha, by_text["home add 2"].commit_sha)
  end)
end)
