local keymaps = require("hunknotes.keymaps")

describe("hunknotes.keymaps", function()
  local buf

  before_each(function()
    keymaps.reset()
    vim.g.maplocalleader = "\\"
    buf = vim.api.nvim_create_buf(false, true)
  end)

  local function buf_map(mode, lhs)
    return vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg(lhs, mode, false, true)
    end)
  end

  it("sets buffer-local mappings on content buffers", function()
    keymaps.setup(1, { left_buf = buf, right_buf = buf }, {
      { mode = "n", lhs = "<localleader>da", desc = "HunkNotes: add note", rhs = function() end },
    })
    local m = buf_map("n", "<localleader>da")
    assert.is_not_nil(m.lhs)
    assert.are.same("HunkNotes: add note", m.desc)
  end)

  it("restores a displaced mapping on clear", function()
    vim.api.nvim_buf_set_keymap(buf, "n", "ga", ":echo 'displaced'<CR>", { noremap = true })
    keymaps.setup(1, { left_buf = buf }, {
      { mode = "n", lhs = "ga", desc = "HunkNotes: add note", rhs = function() end },
    })
    assert.are.same("HunkNotes: add note", buf_map("n", "ga").desc)

    keymaps.clear(1)
    local restored = buf_map("n", "ga")
    assert.is_not_nil(restored.lhs)
    assert.are.same(":echo 'displaced'<CR>", restored.rhs)
  end)

  it("removes its mapping and leaves no trace when nothing was displaced", function()
    keymaps.setup(1, { left_buf = buf }, {
      { mode = "n", lhs = "<localleader>da", desc = "HunkNotes: add note", rhs = function() end },
    })
    keymaps.clear(1)
    assert.is_nil(buf_map("n", "<localleader>da").lhs)
  end)

  it("does not map an invalid buffer", function()
    keymaps.setup(1, { left_buf = 999999 }, {
      { mode = "n", lhs = "<localleader>da", desc = "x", rhs = function() end },
    })
    assert.is_nil(buf_map("n", "<localleader>da").lhs)
  end)

  it("expands <localleader> at definition time, not lookup time", function()
    vim.g.maplocalleader = ","
    keymaps.setup(1, { left_buf = buf }, {
      { mode = "n", lhs = "<localleader>da", desc = "HunkNotes: add note", rhs = function() end },
    })
    -- The map is keyed to the localleader value in effect at setup time.
    assert.are.same(",da", buf_map("n", "<localleader>da").lhs)
    -- Changing maplocalleader afterwards does not re-key the installed map.
    vim.g.maplocalleader = ";"
    assert.is_nil(buf_map("n", "<localleader>da").lhs)
    assert.are.same(",da", buf_map("n", ",da").lhs)
  end)
end)
