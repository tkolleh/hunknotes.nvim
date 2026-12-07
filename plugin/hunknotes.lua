-- hunknotes.nvim — file, line, and range notes for Neovim.
if vim.g.loaded_hunknotes then
  return
end
vim.g.loaded_hunknotes = true

local commands = require("hunknotes.commands")

vim.api.nvim_create_user_command("HunkNotes", function(args)
  local sub = args.fargs[1]
  local range = (args.range and args.range > 0) and { first = args.line1, last = args.line2 } or nil
  if sub == nil then
    commands.browser()
  elseif sub == "open" then
    commands.open()
  elseif sub == "add" then
    commands.add(range)
  elseif sub == "file" then
    commands.file()
  elseif sub == "diagnostics" then
    commands.diagnostics()
  elseif sub == "clear" then
    commands.clear()
  elseif sub == "export" then
    commands.export()
  elseif sub == "close" then
    commands.close()
  elseif sub == "commit" then
    if not args.fargs[2] then
      vim.notify("hunknotes: commit requires a revision", vim.log.levels.ERROR)
    else
      commands.commit(args.fargs[2])
    end
  elseif sub == "range" then
    if not args.fargs[2] or not args.fargs[3] then
      vim.notify("hunknotes: range requires BASE and TIP", vim.log.levels.ERROR)
    else
      commands.range(args.fargs[2], args.fargs[3])
    end
  elseif sub == "merge-base" then
    if not args.fargs[2] then
      vim.notify("hunknotes: merge-base requires BASE", vim.log.levels.ERROR)
    else
      commands.merge_base(args.fargs[2], args.fargs[3] or "HEAD")
    end
  else
    vim.notify("hunknotes: unknown subcommand: " .. tostring(sub), vim.log.levels.ERROR)
  end
end, {
  nargs = "*",
  range = true,
  desc = "HunkNotes: file, line, and range notes for DiffBandit",
})
