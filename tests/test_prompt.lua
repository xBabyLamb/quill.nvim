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
vim.rpcrequest(child, "nvim_ui_attach", 100, 30, { rgb = true })
local function exec(code, args)
  return vim.rpcrequest(child, "nvim_exec_lua", code, args or {})
end
local function input(keys)
  vim.rpcrequest(child, "nvim_input", keys)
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
  if exec([[return vim.fn.mode() == 'i']]) then
    input("<Esc>")
    wait([[return vim.fn.mode() ~= 'i']], "previous prompt closes")
  end
  source_buf = exec([[
    local ai = require('quill')
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do ai.cancel_all(buf) end
    vim.cmd('enew!')
    vim.api.nvim_buf_set_lines(0,0,-1,false,{'original'})
    vim.g.last_req=nil
    local source = vim.api.nvim_get_current_buf()
    local session=ai.start(1,1)
    _G.test_picker=session.prompt.picker
    _G.test_prompt=session.prompt.win
    return source
  ]])
  wait([[return vim.fn.mode() == 'i']], "prompt enters insert mode")
end

H.test("typing @ opens completion, Tab/Enter attach a file and another Enter submits", function()
  open()
  input("use @hel")
  wait([[return test_picker.visible()]], "file menu appears automatically")
  H.eq(0, exec([[return test_picker.selected]]), "nothing selected by default")
  input("<Tab>")
  wait([[return test_picker.selected == 1]], "Tab selects the file")
  input("<CR>")
  wait([[return not test_picker.visible()]], "Enter accepts and closes completion")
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
  wait([[return test_picker.visible()]], "all files shown")
  input("nest")
  wait([[local items=test_picker.items; return #items==1 and items[1].word=='@src/nested.lua']],
    "typing narrows to fuzzy path")
  input("<Tab><CR>")
  wait([[return not test_picker.visible()]], "file accepted")
  H.eq("@src/nested.lua", exec([[return vim.api.nvim_get_current_line()]]), "nested path inserted")
  input("<CR>")
  wait([[return vim.g.last_req ~= nil]], "request sent")
  H.eq("nested", exec([[return vim.g.last_req.attachments[1].content]]), "nested file attached")
end)

H.test("completion quotes spaces and no-selection Enter submits a typed file directly", function()
  open()
  input("use @with")
  wait([[return test_picker.visible()]], "quoted file offered")
  input("<Tab><CR>")
  wait([[return not test_picker.visible()]], "file accepted")
  H.eq('use @"with spaces.lua"', exec([[return vim.api.nvim_get_current_line()]]), "spaces quoted")
  input("<CR>")
  wait([[return vim.g.last_req ~= nil]], "quoted file request sent")
  H.eq("spaces", exec([[return vim.g.last_req.attachments[1].content]]), "quoted file attached")
  open()
  input("use @helper.lua")
  wait([[return test_picker.visible()]], "menu visible with typed path")
  input("<CR>")
  wait([[return vim.g.last_req ~= nil]], "Enter with no selection submits immediately")
  H.eq("line one\nline two", exec([[return vim.g.last_req.attachments[1].content]]), "whole typed file attached")
end)

H.test("Escape closes a prompt with completion open without dispatching", function()
  open()
  input("@")
  wait([[return test_picker.visible()]], "completion open")
  input("<Esc>")
  wait([[return vim.bo.filetype ~= 'quill_prompt']], "prompt closes")
  H.eq(0, exec([[return #require('quill').get_sessions()]]), "session cleaned up")
  H.eq(vim.NIL, exec([[return vim.g.last_req]]), "nothing sent")
  H.eq("", exec([[return vim.v.errmsg]]), "no errors after completion cleanup")
end)

H.test("picker and prompt render the same heavier border with all corners visible", function()
  local before = exec([[return vim.fn.exists('+pumborder') == 1 and vim.o.pumborder or false]])
  open()
  input("@")
  wait([[return test_picker.visible()]], "file menu appears")
  local screen = exec([[
    vim.cmd('redraw')
    local pos=vim.api.nvim_win_get_position(test_picker.win)
    local width=vim.api.nvim_win_get_width(test_picker.win)
    local height=vim.api.nvim_win_get_height(test_picker.win)
    local prompt=vim.api.nvim_win_get_position(test_prompt)
    local render=require('quill.render')
    local status={win=vim.api.nvim_win_get_config(test_prompt).win}
    render.status(status,{{' Generating ', 'QuillStatus'}})
    vim.cmd('redraw')
    local indicator=vim.api.nvim_win_get_position(status.hint_win)
    local result={
      corners={vim.fn.screenstring(pos[1]+1,pos[2]+1),vim.fn.screenstring(pos[1]+1,pos[2]+width+2),
        vim.fn.screenstring(pos[1]+height+2,pos[2]+1),vim.fn.screenstring(pos[1]+height+2,pos[2]+width+2)},
      side=vim.fn.screenstring(pos[1]+2,pos[2]+1),
      below=pos[1] >= prompt[1]+vim.api.nvim_win_get_height(test_prompt)+2,
      focus=vim.api.nvim_get_current_win()==test_prompt,
      native=vim.fn.pumvisible(),
      border=vim.api.nvim_get_hl(0,{name='QuillPickerBorder',link=false}),
      picker_border_attr=vim.fn.screenattr(pos[1]+2,pos[2]+1),
      prompt_border_attr=vim.fn.screenattr(prompt[1]+2,prompt[2]+1),
      indicator_border_attr=vim.fn.screenattr(indicator[1]+2,indicator[2]+1),
      indicator_corner=vim.fn.screenstring(indicator[1]+1,indicator[2]+1),
    }
    render.close_status(status)
    return result
  ]])
  H.eq({ "┏", "┓", "┗", "┛" }, screen.corners, "all heavier border corners are actually on screen")
  H.eq("┃", screen.side, "heavier side border is drawn")
  H.eq(screen.prompt_border_attr, screen.picker_border_attr, "prompt and picker borders have identical rendered styling")
  H.eq(screen.prompt_border_attr, screen.indicator_border_attr, "indicator uses the same rendered border styling")
  H.eq("┏", screen.indicator_corner, "indicator also uses the heavier outline")
  H.eq(true, screen.below, "picker leaves the prompt footer visible")
  H.eq(true, screen.focus, "typing focus stays in prompt")
  H.eq(0, screen.native, "native popup is not used")
  H.ok(screen.border.fg ~= screen.border.bg, "border contrasts with its background")
  H.eq(before, exec([[return vim.fn.exists('+pumborder') == 1 and vim.o.pumborder or false]]),
    "global popup border setting is unchanged")
  input("<Esc>")
  wait([[return vim.bo.filetype ~= 'quill_prompt']], "prompt closes")
  H.eq(false, exec([[return test_picker.visible()]]), "picker closes with prompt")
end)

H.test("picker fits above a prompt near the bottom and scrolls long lists", function()
  exec([[
    for i=1,15 do vim.fn.writefile({'test'}, 'extra-'..i..'.lua') end
  ]])
  open()
  exec([[vim.api.nvim_win_set_config(test_prompt,{relative='editor',row=26,col=1})]])
  input("@")
  wait([[return test_picker.visible() and #test_picker.items > 8]], "long file list appears")
  H.ok(exec([[
    local pos=vim.api.nvim_win_get_position(test_picker.win)
    local prompt=vim.api.nvim_win_get_position(test_prompt)
    return pos[1]+vim.api.nvim_win_get_height(test_picker.win)+1 < prompt[1]
  ]]), "picker and borders fit above the prompt")
  H.eq(8, exec([[return vim.api.nvim_win_get_height(test_picker.win)]]), "list height is bounded")
  input("<S-Tab>")
  wait([[return test_picker.visible() and test_picker.selected == #test_picker.items]], "backward selection wraps to last file")
  H.ok(exec([[
    local info=vim.fn.getwininfo(test_picker.win)[1]
    return info.topline>1 and info.botline>=test_picker.selected
  ]]), "list scrolls to the selected file")
  input("<CR>")
  wait([[return not test_picker.visible()]], "accepting file closes picker")
  input("<Esc>")
  wait([[return vim.bo.filetype ~= 'quill_prompt']], "prompt closes")
  H.eq("", exec([[return vim.v.errmsg]]), "layout and cleanup raise no errors")
end)

vim.fn.jobstop(child)
vim.fn.delete(temp, "rf")
H.finish()
