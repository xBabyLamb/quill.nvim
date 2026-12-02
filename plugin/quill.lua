if vim.g.loaded_quill then
  return
end
vim.g.loaded_quill = true

vim.api.nvim_create_user_command("Quill", function(cmd)
  require("quill").start(cmd.line1, cmd.line2, { instruction = cmd.args ~= "" and cmd.args or nil })
end, { range = true, nargs = "*", desc = "Quill: AI edit of the selected lines" })
vim.api.nvim_create_user_command("QuillCancel", function(cmd)
  if cmd.bang then
    require("quill").cancel_all()
  else
    require("quill").cancel()
  end
end, { bang = true, desc = "Quill: cancel nearest session (! for all in buffer)" })
require("quill.render").define_highlights()
