describe("hunknotes command diagnostics surface", function()
  local calls
  local notifications
  local original_notify

  before_each(function()
    calls = {}
    notifications = {}
    original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message = message, level = level }
    end

    package.loaded["hunknotes.commands"] = {
      browser = function() calls.browser = (calls.browser or 0) + 1 end,
      open = function() calls.open = (calls.open or 0) + 1 end,
      add = function(range) calls.add = { range = range } end,
      file = function() calls.file = (calls.file or 0) + 1 end,
      clear = function() calls.clear = (calls.clear or 0) + 1 end,
      diagnostics = function() calls.diagnostics = (calls.diagnostics or 0) + 1 end,
      list = function() calls.list = (calls.list or 0) + 1 end,
      export = function() calls.export = (calls.export or 0) + 1 end,
      close = function() calls.close = (calls.close or 0) + 1 end,
      commit = function(rev) calls.commit = rev end,
      range = function(base, tip) calls.range = { base, tip } end,
      merge_base = function(base, tip) calls.merge_base = { base, tip } end,
    }
    vim.g.loaded_hunknotes = nil
    vim.cmd("runtime plugin/hunknotes.lua")
  end)

  after_each(function()
    vim.notify = original_notify
    package.loaded["hunknotes.commands"] = nil
    vim.g.loaded_hunknotes = nil
    pcall(vim.api.nvim_del_user_command, "HunkNotes")
  end)

  -- obligation: rule-success.CheckingHunkNotesHealth
  it("routes diagnostics to the read-only health check", function()
    vim.cmd("HunkNotes diagnostics")
    assert.are.same(1, calls.diagnostics)
    assert.are.same({}, notifications)
  end)

  -- guarantee: DiffAddAndFileRouteToCompose
  it("routes add, visual-range add, and file to the compose command boundary", function()
    vim.cmd("HunkNotes add")
    assert.is_not_nil(calls.add)
    assert.is_nil(calls.add.range)

    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a", "b", "c" })
    vim.api.nvim_buf_set_mark(0, "<", 1, 0, {})
    vim.api.nvim_buf_set_mark(0, ">", 3, 0, {})
    vim.cmd("'<,'>HunkNotes add")
    assert.are.same({ first = 1, last = 3 }, calls.add.range)

    vim.cmd("HunkNotes file")
    assert.are.same(1, calls.file)
    assert.is_nil(calls.list)
  end)

  -- obligation: surface-actor.HunkNotesCommands
  -- obligation: surface-provides.HunkNotesCommands
  it("routes bare :HunkNotes to the browser rather than the legacy diff opener", function()
    vim.cmd("HunkNotes")
    assert.are.same(1, calls.browser)
    assert.is_nil(calls.open)
  end)

  it("keeps explicit :HunkNotes open on the review opener", function()
    vim.cmd("HunkNotes open")
    assert.are.same(1, calls.open)
    assert.is_nil(calls.browser)
  end)

  it("rejects the removed list subcommand instead of invoking the picker", function()
    vim.cmd("HunkNotes list")
    assert.is_nil(calls.list)
    assert.are.same(1, #notifications)
    assert.matches("unknown subcommand: list", notifications[1].message)
  end)
end)
