-- A bounded, bordered file menu. It never takes focus away from the instruction.
local M = {}
local render = require("quill.render")
local MAX_HEIGHT = 8

local function fit(text, width)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  while text ~= "" and vim.fn.strdisplaywidth(text) > width - 1 do
    text = vim.fn.strcharpart(text, 1)
  end
  return "…" .. text
end

function M.new(prompt_win)
  local picker = { items = {}, selected = 0 }

  function picker.hide()
    if picker.win and vim.api.nvim_win_is_valid(picker.win) then
      vim.api.nvim_win_close(picker.win, true)
    end
    if picker.bufnr and vim.api.nvim_buf_is_valid(picker.bufnr) then
      vim.api.nvim_buf_delete(picker.bufnr, { force = true })
    end
    picker.win, picker.bufnr = nil, nil
    picker.items, picker.selected = {}, 0
  end

  function picker.visible()
    return picker.win ~= nil and vim.api.nvim_win_is_valid(picker.win)
  end

  function picker.show(items, start, col, line)
    if #items == 0 or not vim.api.nvim_win_is_valid(prompt_win) then
      return picker.hide()
    end
    local pos = vim.api.nvim_win_get_position(prompt_win)
    -- Window positions include the top/left border; heights count content only.
    local below_row = pos[1] + vim.api.nvim_win_get_height(prompt_win) + 2
    local below = vim.o.lines - vim.o.cmdheight - below_row - 2
    local above = pos[1] - 2
    local wanted = math.min(#items, MAX_HEIGHT)
    local use_below = below >= wanted or below >= above
    local height = math.min(wanted, use_below and below or above)
    if height < 1 then return picker.hide() end

    local width = 12
    for _, item in ipairs(items) do
      width = math.max(width, vim.fn.strdisplaywidth(item.abbr or item.word) + 10)
    end
    width = math.min(width, vim.api.nvim_win_get_width(prompt_win), vim.o.columns - 2)
    local cfg = {
      relative = "editor",
      row = use_below and below_row or pos[1] - height - 2,
      col = math.max(0, math.min(pos[2], vim.o.columns - width - 2)),
      width = width,
      height = height,
      style = "minimal",
      border = render.border,
      focusable = false,
      noautocmd = true,
      zindex = 80,
    }
    if picker.visible() then
      vim.api.nvim_win_set_config(picker.win, cfg)
    else
      picker.bufnr = vim.api.nvim_create_buf(false, true)
      picker.win = vim.api.nvim_open_win(picker.bufnr, false, cfg)
      vim.wo[picker.win].winhighlight = "NormalFloat:QuillFloat,FloatBorder:QuillBorder,CursorLine:QuillPickerSelected"
      vim.wo[picker.win].wrap = false
      vim.wo[picker.win].scrolloff = 0
    end
    picker.items, picker.selected = items, 0
    picker.before, picker.after = line:sub(1, start - 1), line:sub(col + 1)
    picker.preview_line = nil
    local lines = {}
    for _, item in ipairs(items) do
      local path = fit(item.abbr or item.word, math.max(1, width - 9))
      lines[#lines + 1] = " " .. path .. string.rep(" ", math.max(1, width - vim.fn.strdisplaywidth(path) - 8)) .. "[file] "
    end
    vim.api.nvim_buf_set_lines(picker.bufnr, 0, -1, false, lines)
    vim.wo[picker.win].cursorline = false
    vim.api.nvim_win_set_cursor(picker.win, { 1, 0 })
  end

  function picker.move(step)
    if not picker.visible() then return end
    if picker.selected == 0 then
      picker.selected = step > 0 and 1 or #picker.items
    else
      picker.selected = (picker.selected - 1 + step) % #picker.items + 1
    end
    local word = picker.items[picker.selected].word
    picker.preview_line = picker.before .. word .. picker.after
    local buf = vim.api.nvim_win_get_buf(prompt_win)
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { picker.preview_line })
    vim.api.nvim_win_set_cursor(prompt_win, { 1, #picker.before + #word })
    vim.wo[picker.win].cursorline = true
    vim.api.nvim_win_set_cursor(picker.win, { picker.selected, 0 })
  end

  return picker
end

return M
