local config = require("hunknotes.config")

describe("hunknotes.browser configuration", function()
  -- obligation: config-default.dock_enabled
  -- obligation: config-default.follow_enabled
  -- obligation: config-default.follow_debounce
  -- obligation: config-default.preview_enabled
  it("defaults to docking, 150 ms debounced follow, and preview enabled", function()
    assert.is_true(config.defaults.browser.dock)
    assert.is_true(config.defaults.browser.follow)
    assert.are.same(150, config.defaults.browser.follow_debounce_ms)
    assert.is_true(config.defaults.browser.preview)
  end)
end)

describe("hunknotes keymap configuration", function()
  it("defaults to the <localleader>h namespace", function()
    assert.are.same("<localleader>ha", config.defaults.keymaps.add)
    assert.are.same("<localleader>hf", config.defaults.keymaps.file)
  end)
end)

describe("hunknotes mark configuration", function()
  -- obligation: config-default.mark_icon
  it("defaults the end-of-line note mark to the memo glyph", function()
    config.merge({})
    assert.are.same("📝", config.defaults.mark)
    assert.are.same("📝", config.get().mark)
  end)

  -- obligation: config-default.mark_icon
  it("merges a custom mark over the default", function()
    local merged = config.merge({ mark = "!" })
    assert.are.same("!", merged.mark)
    assert.are.same("!", config.get().mark)
    config.merge({})
  end)
end)
