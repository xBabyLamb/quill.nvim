-- A child Neovim runs its real input loop, so popup completion and insert-mode keys
-- are exercised as a user types them (feedkeys inside a Lua test skips that loop).
local H = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/helpers.lua")
H.bootstrap()
local root = vim.fn.getcwd()
local temp = vim.fn.tempname()
vim.fn.mkdir(temp .. "/.git", "p")
vim.fn.mkdir(temp .. "/src", "p")
vim.fn.writefile({ "line one", "line two" }, temp .. "/helper.lua")
vim.fn.writefile({ "spaces" }, temp .. "/with spaces.lua")
vim.fn.writefile({ "nested" }, temp .. "/src/nested.lua")
local child = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-n", "-u", "NONE", "-i", "NONE" }, { rpc = true })
local function exec(code, args)
  return vim.rpcrequest(child, "nvim_exec_lua", code, args or {})
end
local function input(keys)
  vim.rpcrequest(child, "nvim_input", vim.api.nvim_replace_termcodes(keys, true, false, true))
end
local function wait(code, message)
  H.ok(vim.wait(2000, function() return exec(code) end, 10), message)
end
exec([[
  local root, temp = ...
  vim.opt.rtp:prepend(root)
  vim.cmd.cd(temp)
  require('quill').setup({provider='mock',providers={mock={interval_ms=1,chunk_size=1000,
    response=function(req) vim.g.last_req={instruction=req.instruction,attachments=req.attachments}; return 'changed\n' end}}})
]], { root, temp })

local source_buf
local function open()
  source_buf = exec([[
    local ai = require('quill')
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do ai.cancel_all(buf) end
    vim.cmd('enew!')
    vim.api.nvim_buf_set_lines(0,0,-1,false,{'original'})
    vim.g.last_req=nil
    local source = vim.api.nvim_get_current_buf()
    ai.start(1,1)
    return source
  ]])
  wait([[return vim.fn.mode() == 'i']], "prompt enters insert mode")
end

H.test("typing @ opens completion, Tab/Enter attach a file and another Enter submits", function()
  open()
  input("use @hel")
  wait([[return vim.fn.pumvisible() == 1]], "file menu appears automatically")
  H.eq(-1, exec([[return vim.fn.complete_info().selected]]), "nothing selected by default")
  input("<Tab>")
  wait([[return vim.fn.complete_info().selected == 0]], "Tab selects the file")
  input("<CR>")
  wait([[return vim.fn.pumvisible() == 0]], "Enter accepts and closes completion")
  H.eq("use @helper.lua", exec([[return vim.api.nvim_get_current_line()]]), "file path inserted")
  H.eq("quill_prompt", exec([[return vim.bo.filetype]]), "first Enter stays in prompt")
  input("#2<CR>")
  wait([[return vim.g.last_req ~= nil]], "second Enter submits the instruction")
  local req = exec([[return vim.g.last_req]])
  H.eq("use @helper.lua#2", req.instruction, "instruction preserved")
  H.eq("line two", req.attachments[1].content, "chosen line attached")
  H.eq(source_buf, exec([[return vim.api.nvim_get_current_buf()]]), "focus returns to source")
end)

H.test("completion keeps filtering while its popup is visible and supports fuzzy paths", function()
  open()
  input("@")
  wait([[return vim.fn.pumvisible() == 1]], "all files shown")
  input("nest")
  wait([[local items=vim.fn.complete_info().items; return #items==1 and items[1].word=='@src/nested.lua']],
    "typing narrows to fuzzy path")
  input("<Tab><CR>")
  wait([[return vim.fn.pumvisible() == 0]], "file accepted")
  H.eq("@src/nested.lua", exec([[return vim.api.nvim_get_current_line()]]), "nested path inserted")
  input("<CR>")
  wait([[return vim.g.last_req ~= nil]], "request sent")
  H.eq("nested", exec([[return vim.g.last_req.attachments[1].content]]), "nested file attached")
end)

H.test("completion quotes spaces and no-selection Enter submits a typed file directly", function()
  open()
  input("use @with")
  wait([[return vim.fn.pumvisible() == 1]], "quoted file offered")
  input("<Tab><CR>")
  wait([[return vim.fn.pumvisible() == 0]], "file accepted")
  H.eq('use @"with spaces.lua"', exec([[return vim.api.nvim_get_current_line()]]), "spaces quoted")
  input("<CR>")
  wait([[return vim.g.last_req ~= nil]], "quoted file request sent")
  H.eq("spaces", exec([[return vim.g.last_req.attachments[1].content]]), "quoted file attached")
  open()
  input("use @helper.lua")
  wait([[return vim.fn.pumvisible() == 1]], "menu visible with typed path")
  input("<CR>")
  wait([[return vim.g.last_req ~= nil]], "Enter with no selection submits immediately")
  H.eq("line one\nline two", exec([[return vim.g.last_req.attachments[1].content]]), "whole typed file attached")
end)

H.test("Escape closes a prompt with completion open without dispatching", function()
  open()
  input("@")
  wait([[return vim.fn.pumvisible() == 1]], "completion open")
  input("<Esc>")
  wait([[return vim.bo.filetype ~= 'quill_prompt']], "prompt closes")
  H.eq(0, exec([[return #require('quill').get_sessions()]]), "session cleaned up")
  H.eq(vim.NIL, exec([[return vim.g.last_req]]), "nothing sent")
  H.eq("", exec([[return vim.v.errmsg]]), "no errors after completion cleanup")
end)

H.test("file picker has a rounded border and restores the user's popup setting", function()
  local native = exec([[return vim.fn.exists('+pumborder') == 1]])
  local prior
  if native then
    prior = exec([[local old=vim.o.pumborder; vim.o.pumborder='double'; return old]])
  end
  open()
  input("@")
  wait([[return vim.fn.pumvisible() == 1]], "file picker appears")
  if native then
    H.eq("rounded", exec([[return vim.o.pumborder]]), "native menu uses rounded border")
    H.ok(exec([[return vim.wo.winhighlight:find('PmenuBorder:QuillBorder',1,true) ~= nil]]),
      "picker border matches prompt highlight")
  else
    wait([[
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(win).zindex == 99 then return true end
      end
      return false
    ]], "fallback border appears")
  end
  input("<Esc>")
  wait([[return vim.bo.filetype ~= 'quill_prompt']], "prompt closes")
  if native then
    H.eq("double", exec([[return vim.o.pumborder]]), "previous popup border restored")
    exec([[vim.o.pumborder=...]], { prior })
  end
end)

H.test("older Neovim gets a border behind the native menu that follows filtering and closes", function()
  -- Exercise the compatibility path on newer Neovim too, with its native border disabled.
  exec([[
    _G.quill_original_exists=vim.fn.exists
    if vim.fn.exists('+pumborder') == 1 then
      _G.quill_original_pumborder=vim.o.pumborder
      vim.o.pumborder=''
    end
    vim.fn.exists=function(name)
      if name == '+pumborder' then return 0 end
      return _G.quill_original_exists(name)
    end
  ]])
  open()
  input("@")
  wait([[
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).zindex == 99 then return true end
    end
    return false
  ]], "fallback border float appears")
  local frame = exec([[
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local cfg=vim.api.nvim_win_get_config(win)
      if cfg.zindex == 99 then return {cfg=cfg,hl=vim.wo[win].winhighlight,pos=vim.fn.pum_getpos()} end
    end
  ]])
  H.eq(false, frame.cfg.focusable, "frame does not take focus from prompt")
  H.eq(frame.pos.row - 1, frame.cfg.row, "frame sits above menu's first row")
  H.eq(frame.pos.col - 1, frame.cfg.col, "frame surrounds menu's first column")
  H.ok(frame.hl:find("FloatBorder:QuillBorder", 1, true), "border matches the prompt")
  input("nest")
  wait([[
    if #vim.fn.complete_info().items ~= 1 then return false end
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local cfg=vim.api.nvim_win_get_config(win)
      if cfg.zindex == 99 then return cfg.height == 1 end
    end
    return false
  ]], "frame resizes as matches narrow")
  input("<Tab><CR>")
  wait([[
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).zindex == 99 then return false end
    end
    return vim.fn.pumvisible() == 0
  ]], "accepting a file removes its border float")
  input("<Esc>")
  wait([[return vim.bo.filetype ~= 'quill_prompt']], "prompt closes")
  H.eq("", exec([[return vim.v.errmsg]]), "border cleanup raises no errors")
  exec([[
    vim.fn.exists=_G.quill_original_exists
    if _G.quill_original_pumborder ~= nil then vim.o.pumborder=_G.quill_original_pumborder end
    _G.quill_original_exists=nil
    _G.quill_original_pumborder=nil
  ]])
end)

vim.fn.jobstop(child)
vim.fn.delete(temp, "rf")
H.finish()
