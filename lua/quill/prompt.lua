-- One-line floating input anchored above the selection (below it when there is no room).
local M = {}
local mentions = require("quill.mentions")

local ns = vim.api.nvim_create_namespace("quill_prompt")
local WIDTH = 64

-- pumborder is available on newer Neovim versions. On older versions, put a
-- border-only float behind the native menu so its completion behavior stays intact.
local function completion_border(buf, win)
  if vim.fn.exists("+pumborder") == 1 then
    local prior = vim.o.pumborder
    vim.o.pumborder = "rounded"
    return function()
      if vim.o.pumborder == "rounded" then vim.o.pumborder = prior end
    end
  end

  local frame, frame_buf, closed
  local function clear()
    if frame and vim.api.nvim_win_is_valid(frame) then
      vim.api.nvim_win_close(frame, true)
    end
    frame = nil
    if frame_buf and vim.api.nvim_buf_is_valid(frame_buf) then
      vim.api.nvim_buf_delete(frame_buf, { force = true })
    end
    frame_buf = nil
  end
  local function draw()
    if closed then return end
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_get_current_win() ~= win
        or vim.fn.pumvisible() == 0 then
      return clear()
    end
    local pos = vim.fn.pum_getpos()
    if not pos.height or pos.height == 0 then return clear() end
    local cfg = {
      relative = "editor",
      row = pos.row - 1,
      col = pos.col - 1,
      width = pos.width + (pos.scrollbar and 1 or 0),
      height = pos.height,
      style = "minimal",
      border = "rounded",
      focusable = false,
      noautocmd = true,
      zindex = 99, -- The native completion menu has zindex 100.
    }
    if frame and vim.api.nvim_win_is_valid(frame) then
      vim.api.nvim_win_set_config(frame, cfg)
    else
      frame_buf = vim.api.nvim_create_buf(false, true)
      frame = vim.api.nvim_open_win(frame_buf, false, cfg)
      vim.wo[frame].winhighlight = "NormalFloat:Pmenu,FloatBorder:QuillBorder"
    end
  end
  -- CompleteChanged runs under textlock; window changes must wait for the next tick.
  vim.api.nvim_create_autocmd("CompleteChanged", { buffer = buf, callback = function()
    vim.schedule(draw)
  end })
  vim.api.nvim_create_autocmd({ "CompleteDone", "InsertLeave" }, { buffer = buf, callback = function()
    vim.schedule(function()
      if not closed and vim.fn.pumvisible() == 0 then clear() end
    end)
  end })
  return function()
    closed = true
    clear()
  end
end

-- The prompt is a scratch buffer, so completion plugins attach to it and their popup steals
-- <CR>. Opt out through each plugin's documented per-buffer switch, plus a filetype users
-- can match in their own config.
local function disable_completion(buf)
  vim.bo[buf].filetype = "quill_prompt"
  vim.bo[buf].complete = ""
  if vim.fn.exists("+autocomplete") == 1 then -- Neovim 0.12 built-in autocompletion
    vim.bo[buf].autocomplete = false
  end
  vim.b[buf].completion = false -- blink.cmp
  vim.b[buf].minicompletion_disable = true -- mini.completion
  local cmp = package.loaded.cmp -- nvim-cmp; don't force-load it
  if cmp and cmp.setup and cmp.setup.buffer then
    vim.api.nvim_buf_call(buf, function()
      cmp.setup.buffer({ enabled = false })
    end)
  end
end

local function decorate(buf, placeholder)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local empty = (vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or "") == ""
  local chunks = { { " › ", "QuillPromptIcon" } }
  if empty then
    chunks[#chunks + 1] = { placeholder, "QuillPlaceholder" }
  end
  vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_text = chunks, virt_text_pos = "inline", right_gravity = false })
end

--- opts = { win, row, end_row, title, placeholder, on_submit, on_cancel }
function M.open(opts)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  disable_completion(buf)
  local above = opts.row - vim.fn.line("w0", opts.win) + 1 >= 3
  local width = math.min(WIDTH, vim.api.nvim_win_get_width(opts.win) - 8)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "win",
    win = opts.win,
    bufpos = above and { opts.row, 0 } or { opts.end_row, 0 },
    anchor = above and "SW" or "NW",
    row = above and 0 or 1,
    col = 0,
    width = width,
    height = 1,
    style = "minimal",
    border = "rounded",
    title = opts.title,
    title_pos = "left",
    footer = {
      { " ⏎ ", "QuillKey" }, { " submit ", "QuillKeyLabel" },
      { " ", "QuillBorder" },
      { " esc ", "QuillKey" }, { " cancel ", "QuillKeyLabel" },
      { " ", "QuillBorder" },
      { " @ ", "QuillKey" }, { " file · tab ", "QuillKeyLabel" },
    },
    footer_pos = "right",
    zindex = 70,
  })
  vim.wo[win].winhighlight = "NormalFloat:QuillFloat,FloatBorder:QuillBorder,FloatTitle:QuillTitle,PmenuBorder:QuillBorder"
  vim.wo[win].wrap = false
  local close_completion_border = completion_border(buf, win)
  -- Native file completion is owned by this prompt, independently of completion plugins.
  vim.opt_local.completeopt = { "menu", "menuone", "noselect", "noinsert" }
  decorate(buf, opts.placeholder or "")
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { buffer = buf, callback = function()
    decorate(buf, opts.placeholder or "")
  end })

  local done, index_job, files, indexing = false, nil, nil, false
  local completed_line, completion_line, completion_col
  local source = opts.source or mentions.source(opts.win and vim.api.nvim_win_get_buf(opts.win) or 0)
  local function complete(force)
    if done or not vim.api.nvim_win_is_valid(win) or vim.api.nvim_get_current_win() ~= win
        or vim.fn.mode():sub(1, 1) ~= "i" then
      return
    end
    local line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
    local col = vim.api.nvim_win_get_cursor(win)[2]
    if not force and (line == completed_line or (line == completion_line and col == completion_col)) then return end
    if vim.fn.pumvisible() == 1 and vim.fn.complete_info({ "selected" }).selected >= 0 then return end
    local start, query = mentions.completion_token(line, col)
    if not start then return end
    completion_line, completion_col = line, col
    if not files and not indexing then
      indexing = true
      index_job = mentions.index(source, function(result)
        if done then return end
        files = result or {}
        complete(true)
      end)
    end
    local matches = files and mentions.candidates(files, query) or {}
    if #matches == 0 then matches = mentions.local_candidates(source, query) end
    if #matches > 0 then vim.fn.complete(start, matches) end
  end
  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChangedP" }, { buffer = buf, callback = function()
    vim.schedule(complete)
  end })
  vim.api.nvim_create_autocmd("CompleteDone", { buffer = buf, callback = function()
    if vim.v.completed_item.word and vim.v.completed_item.word ~= "" then
      completed_line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
    end
  end })
  local function close(text)
    if done then
      return
    end
    done = true
    close_completion_border()
    if index_job then pcall(index_job.kill, index_job, "sigterm") end
    vim.cmd.stopinsert()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if text and text:match("%S") then
      opts.on_submit(vim.trim(text))
    else
      opts.on_cancel()
    end
  end
  local function submit()
    close(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or "")
  end
  local map = function(modes, lhs, fn)
    vim.keymap.set(modes, lhs, fn, { buffer = buf, nowait = true })
  end
  map("n", "<CR>", submit)
  vim.keymap.set("i", "<CR>", function()
    if vim.fn.pumvisible() == 1 and vim.fn.complete_info({ "selected" }).selected >= 0 then
      return "<C-y>"
    end
    vim.schedule(submit)
    return vim.fn.pumvisible() == 1 and "<C-e>" or ""
  end, { buffer = buf, expr = true, replace_keycodes = true })
  vim.keymap.set("i", "<Tab>", function()
    if vim.fn.pumvisible() == 1 then return "<C-n>" end
    vim.schedule(function() complete(true) end)
    return ""
  end, { buffer = buf, expr = true, replace_keycodes = true })
  vim.keymap.set("i", "<S-Tab>", function()
    return vim.fn.pumvisible() == 1 and "<C-p>" or ""
  end, { buffer = buf, expr = true, replace_keycodes = true })
  map({ "i", "n" }, "<Esc>", function()
    close(nil)
  end)
  map("n", "q", function()
    close(nil)
  end)
  vim.api.nvim_create_autocmd("WinClosed", { pattern = tostring(win), once = true, callback = function()
    close(nil)
  end })
  vim.api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = function()
    vim.schedule(function()
      close(nil)
    end)
  end })
  vim.cmd.startinsert()
  return { close = function() close(nil) end, bufnr = buf, win = win }
end

return M
