-- Independent inline edit sessions on non-overlapping ranges, driven by a phase table:
--   prompting -> streaming -> reviewing -> (prompting via follow-up) ... -> closed
local hunks_mod = require("quill.hunks")
local render = require("quill.render")
local context = require("quill.context")
local prompt = require("quill.prompt")
local registry = require("quill.providers")
local mentions = require("quill.mentions")

local M = {}

M.config = {
  provider = "openai",
  providers = {
    mock = {},
    openai = {},
    anthropic = {},
    codex = {},
    claude_code = {},
    copilot = {},
  },
  context_lines = 20,
  attachments = { max_file_bytes = 256 * 1024, max_total_bytes = 1024 * 1024 },
  mapping = "<leader>k",
  keys = {
    accept = "a",
    reject = "r",
    accept_all = "A",
    reject_all = "R",
    next = "]h",
    prev = "[h",
    next_session = "]q",
    prev_session = "[q",
    followup = "f",
    cancel = { "q", "<Esc>" },
  },
}

local sessions, mappings, watched = {}, {}, {}
local next_id = 0
local close, redraw_buffer
local anchor_ns = vim.api.nvim_create_namespace("quill_anchor")

local transitions = {
  prompting = { submit = "streaming", dismiss = "reviewing", cancel = "closed" },
  streaming = { done = "reviewing", failed = "reviewing", cancel = "closed" },
  reviewing = { followup = "prompting", resolve = "closed", cancel = "closed" },
}

local function transition(s, event)
  local next_phase = transitions[s.phase] and transitions[s.phase][event]
  assert(next_phase, ("quill: no transition %s --%s-->"):format(s.phase, event))
  s.phase = next_phase
end

--- Returns 0-based inclusive start/end rows tracked by the anchor extmark.
local function range(s)
  local m = vim.api.nvim_buf_get_extmark_by_id(s.bufnr, anchor_ns, s.mark, { details = true })
  return m[1], m[3].end_row - 1
end

--- Select by cursor distance; actions remain local even while other requests finish.
local function session_at(bufnr, row)
  local best, distance
  for _, s in ipairs(sessions[bufnr] or {}) do
    local first, last = range(s)
    local d = math.max(first - row, row - last, 0)
    if not distance or d < distance then
      best, distance = s, d
    end
  end
  return best
end

local function current_session()
  local s = session_at(vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1] - 1)
  if s and s.win ~= vim.api.nvim_get_current_win() then
    render.close_status(s)
    s.win = vim.api.nvim_get_current_win()
  end
  return s
end

local function valid_selection(s)
  if not vim.api.nvim_buf_is_loaded(s.bufnr) then
    return false
  end
  local first, last = range(s)
  return first <= last and vim.deep_equal(s.original,
    vim.api.nvim_buf_get_lines(s.bufnr, first, last + 1, false))
end

--- Model output -> lines. Drops markdown fences; while streaming, drops the partial last line.
local function output_lines(text, complete)
  local lines = vim.split(text, "\n", { plain = true })
  if not complete or lines[#lines] == "" then
    table.remove(lines)
  end
  if lines[1] and lines[1]:match("^```") then
    table.remove(lines, 1)
  end
  if complete and lines[#lines] and lines[#lines]:match("^```%s*$") then
    table.remove(lines)
  end
  return lines
end

local function cancel_key()
  local c = M.config.keys.cancel
  return type(c) == "table" and c[1] or c
end

local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local function key_chips(pairs_list)
  local chunks = {}
  for _, p in ipairs(pairs_list) do
    chunks[#chunks + 1] = { " " .. p[1] .. " ", "QuillKey" }
    chunks[#chunks + 1] = { " " .. p[2] .. " ", "QuillKeyLabel" }
  end
  return chunks
end

local function status_chunks(s)
  local k = M.config.keys
  local count = #(sessions[s.bufnr] or {})
  local label = (" #%d%s "):format(s.id, count > 1 and (" · %d sessions"):format(count) or "")
  if s.phase == "streaming" then
    local st = s.stats
    local out = {
      { " " .. SPINNER[st.frame % #SPINNER + 1] .. " ", "QuillSpinner" },
      { "Generating" .. label, "QuillStatus" },
      { ("  %s · %d %s · %d tokens  "):format(st.model, #s.proposed, #s.proposed == 1 and "line" or "lines", st.tokens),
        "QuillMuted" },
    }
    return vim.list_extend(out, key_chips({ { cancel_key(), "cancel" } }))
  end
  if #s.hunks == 0 then
    return vim.list_extend({ { " ○ ", "QuillMuted" }, { "No changes proposed" .. label, "QuillStatus" } },
      key_chips({ { k.followup, "follow-up" }, { cancel_key(), "close" } }))
  end
  local plus, minus = 0, 0
  for _, h in ipairs(s.hunks) do
    if h.status ~= "rejected" then
      plus, minus = plus + h.b_count, minus + h.a_count
    end
  end
  local out = {
    { " ✓ ", "QuillDone" },
    { "Ready" .. label, "QuillStatus" },
    { "+" .. plus, "QuillPlus" },
    { " ", "QuillMuted" },
    { "−" .. minus, "QuillMinus" },
    { "  ", "QuillMuted" },
  }
  return vim.list_extend(out, key_chips({
    { k.accept_all, "accept all" },
    { k.reject_all, "reject all" },
    { k.next .. "/" .. k.prev, "move" },
    { k.followup, "follow-up" },
    { cancel_key(), "cancel" },
  }))
end

local function inline_hint(s)
  local k = M.config.keys
  return {
    { " " .. k.accept .. " ", "QuillInlineKey" },
    { " accept ", "QuillInlineLabel" },
    { " " .. k.reject .. " ", "QuillInlineKey" },
    { " reject ", "QuillInlineLabel" },
    { (" %d/%d "):format(s.current, #s.hunks), "QuillCounter" },
  }
end

-- One status float per source window; all range previews coexist in one namespace.
local function refresh_status(bufnr)
  local owners = {}
  for _, s in ipairs(sessions[bufnr] or {}) do
    if vim.api.nvim_win_is_valid(s.win) and vim.api.nvim_win_get_buf(s.win) == bufnr then
      owners[s.win] = session_at(bufnr, vim.api.nvim_win_get_cursor(s.win)[1] - 1)
    end
  end
  for _, s in ipairs(sessions[bufnr] or {}) do
    if owners[s.win] == s and (s.phase == "streaming" or s.phase == "reviewing") then
      render.status(s, status_chunks(s))
    else
      render.close_status(s)
    end
  end
end

redraw_buffer = function(bufnr)
  render.clear(bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  for _, s in ipairs(sessions[bufnr] or {}) do
    if valid_selection(s) then
      local start = range(s)
      local win_ok = vim.api.nvim_win_is_valid(s.win)
      local info = win_ok and vim.fn.getwininfo(s.win)[1]
      render.draw({
        bufnr = bufnr,
        append = true,
        start_row = start,
        original = s.original,
        proposed = s.proposed,
        hunks = s.hunks,
        current = s.current,
        phase = s.phase,
        flash = s.flash,
        inline_hint = inline_hint(s),
        width = info and info.width or 80,
        textoff = info and info.textoff or 0,
      })
    end
  end
  refresh_status(bufnr)
end

local function redraw(s)
  redraw_buffer(s.bufnr)
end

local function stop_spinner(s)
  if s.spinner and not s.spinner:is_closing() then
    s.spinner:stop()
    s.spinner:close()
  end
  s.spinner = nil
end

local function start_spinner(s)
  stop_spinner(s)
  s.spinner = vim.uv.new_timer()
  s.spinner:start(80, 80, vim.schedule_wrap(function()
    if s.phase ~= "streaming" then
      return stop_spinner(s)
    end
    s.stats.frame = s.stats.frame + 1
    refresh_status(s.bufnr)
  end))
end

local function focus_current(s)
  local h = s.hunks[s.current]
  if not h or not vim.api.nvim_win_is_valid(s.win) then
    return
  end
  local start = range(s)
  local row = start + math.max(hunks_mod.first_line(h), 1) - 1
  pcall(vim.api.nvim_win_set_cursor, s.win, { row + 1, 0 })
end

local function unmap(bufnr)
  for lhs, prior in pairs(mappings[bufnr] or {}) do
    pcall(vim.keymap.del, "n", lhs, { buffer = bufnr })
    if prior then
      pcall(vim.api.nvim_buf_call, bufnr, function()
        vim.fn.mapset("n", false, prior)
      end)
    end
  end
  mappings[bufnr] = nil
end

close = function(s, event, defer_redraw)
  if s.phase == "closed" then
    return
  end
  -- Close the phase before cancellation: providers may call back synchronously.
  transition(s, event)
  if s.prompt then
    s.prompt.close()
    s.prompt = nil
  end
  if s.job then
    s.job.cancel()
    s.job = nil
  end
  stop_spinner(s)
  render.close_status(s)
  pcall(vim.api.nvim_buf_del_extmark, s.bufnr, anchor_ns, s.mark)
  local list = sessions[s.bufnr] or {}
  for i, other in ipairs(list) do
    if other == s then
      table.remove(list, i)
      break
    end
  end
  if #list == 0 then
    sessions[s.bufnr] = nil
    unmap(s.bufnr)
  end
  if not defer_redraw then
    redraw_buffer(s.bufnr)
  end
end

--- Applies every accepted hunk in a single nvim_buf_set_lines call, so one `u` undoes it.
local function finalize(s)
  if not valid_selection(s) then
    vim.notify("quill: selected text changed; cancelled the stale proposal", vim.log.levels.WARN)
    return close(s, "cancel")
  end
  local accepted = vim.tbl_filter(function(h)
    return h.status == "accepted"
  end, s.hunks)
  if #accepted > 0 then
    local start, stop = range(s)
    local merged, changed = hunks_mod.merge(s.original, s.proposed, s.hunks)
    vim.api.nvim_buf_set_lines(s.bufnr, start, stop + 1, false, merged)
    render.flash_applied(s.bufnr, vim.tbl_map(function(c)
      return { start + c[1] - 1, start + c[2] - 1 }
    end, changed))
  end
  close(s, "resolve")
end

local function next_pending(s, from, step)
  local n = #s.hunks
  for k = 1, n do
    local i = ((from - 1 + step * k) % n) + 1
    if s.hunks[i].status == "pending" then
      return i
    end
  end
end

local function resolve(s, status, all)
  if s.phase ~= "reviewing" or #s.hunks == 0 then
    return
  end
  local resolved = s.current
  for i, h in ipairs(s.hunks) do
    if h.status == "pending" and (all or i == s.current) then
      h.status = status
    end
  end
  local nxt = next_pending(s, s.current, 1)
  if not nxt then
    return finalize(s)
  end
  s.current = nxt
  if status == "accepted" and not all then
    s.flash = resolved
    vim.defer_fn(function()
      if s.flash == resolved and s.phase == "reviewing" then
        s.flash = nil
        redraw(s)
      end
    end, 260)
  end
  redraw(s)
  focus_current(s)
end

local function move(s, step)
  if s.phase ~= "reviewing" then
    return
  end
  local nxt = next_pending(s, s.current, step)
  if nxt then
    s.current = nxt
    redraw(s)
    focus_current(s)
  end
end

local run_request

local function open_prompt(s)
  local start, stop = range(s)
  local turns = #s.history
  s.prompt = prompt.open({
    source = s.source,
    win = s.win,
    row = start,
    end_row = stop,
    title = turns == 0 and { { " ✎ Edit ", "QuillTitle" }, { ("lines %d–%d "):format(start + 1, stop + 1), "QuillMuted" } }
      or { { " ↻ Follow-up ", "QuillTitle" }, { ("turn %d "):format(turns + 1), "QuillMuted" } },
    placeholder = turns == 0 and "Describe the change…" or "Refine the proposal…",
    on_submit = function(instruction)
      if s.phase ~= "prompting" then
        return
      end
      s.history[#s.history + 1] = { instruction = instruction }
      transition(s, "submit")
      run_request(s)
    end,
    on_cancel = function()
      if s.phase ~= "prompting" then
        return
      end
      if #s.history == 0 then
        close(s, "cancel")
      else
        transition(s, "dismiss")
        redraw(s)
      end
    end,
  })
end

local function map_session_keys(bufnr)
  if mappings[bufnr] then
    return
  end
  local k = M.config.keys
  local actions = {
    [k.accept] = function() M.accept(false) end,
    [k.reject] = function() M.reject(false) end,
    [k.accept_all] = function() M.accept(true) end,
    [k.reject_all] = function() M.reject(true) end,
    [k.next] = function() M.next_hunk() end,
    [k.prev] = function() M.prev_hunk() end,
    [k.next_session] = function() M.next_session() end,
    [k.prev_session] = function() M.prev_session() end,
    [k.followup] = function() M.followup() end,
  }
  for _, lhs in ipairs(type(k.cancel) == "table" and k.cancel or { k.cancel }) do
    actions[lhs] = function() M.cancel() end
  end
  mappings[bufnr] = {}
  for lhs, fn in pairs(actions) do
    local prior = vim.fn.maparg(lhs, "n", false, true)
    mappings[bufnr][lhs] = prior.buffer == 1 and prior or false
    vim.keymap.set("n", lhs, fn, { buffer = bufnr, nowait = true, desc = "quill session" })
  end
end

function run_request(s)
  local name = M.config.provider
  local opts = M.config.providers[name] or {}
  local stream = registry[opts.format or name]
  if not stream then
    vim.notify("quill: unknown provider " .. name, vim.log.levels.ERROR)
    return close(s, "cancel")
  end
  s.range = { range(s) }
  local ok, req = pcall(context.request, s, M.config)
  if not ok then
    vim.notify("quill: " .. tostring(req), vim.log.levels.ERROR)
    table.remove(s.history)
    if #s.history == 0 then
      return close(s, "cancel")
    end
    transition(s, "failed")
    redraw(s)
    return
  end
  s.stats = { model = opts.model or name, tokens = 0, frame = 0, started = vim.uv.hrtime() }
  local prior = { proposed = s.proposed, hunks = s.hunks }
  local buffer = {}
  s.proposed, s.hunks, s.current, s.flash = {}, {}, 1, nil
  redraw(s)
  start_spinner(s)

  local function update(complete)
    s.proposed = output_lines(table.concat(buffer), complete)
    s.hunks = hunks_mod.compute(s.original, s.proposed)
    s.current = math.min(math.max(s.current, 1), math.max(#s.hunks, 1))
    redraw(s)
  end

  s.request_id = (s.request_id or 0) + 1
  local request_id = s.request_id
  local function streaming()
    return s.phase == "streaming" and s.request_id == request_id
  end
  local callbacks = {
    on_chunk = function(text)
      if not streaming() then
        return
      end
      buffer[#buffer + 1] = text
      s.stats.tokens = s.stats.tokens + 1
      if text:find("\n", 1, true) then
        update(false)
      end
    end,
    on_done = function()
      if not streaming() then
        return
      end
      s.job = nil
      stop_spinner(s)
      s.history[#s.history].output = table.concat(buffer)
      transition(s, "done")
      update(true)
    end,
    on_error = function(err)
      if not streaming() then
        return
      end
      s.job = nil
      stop_spinner(s)
      vim.notify("quill: " .. err, vim.log.levels.ERROR)
      table.remove(s.history)
      if #s.history == 0 then
        return close(s, "cancel")
      end
      s.proposed, s.hunks, s.current = prior.proposed, prior.hunks, 1
      transition(s, "failed")
      redraw(s)
    end,
  }
  local ok_stream, job = pcall(stream, req, opts, callbacks)
  if not ok_stream then
    callbacks.on_error(tostring(job))
  elseif streaming() then
    s.job = job
  end
end

--- Starts a session on 1-based inclusive lines [line1, line2].
--- With opts.instruction it skips the prompt window (used by tests and scripts).
function M.start(line1, line2, opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_get_current_buf()
  if line1 < 1 or line2 < line1 or line2 > vim.api.nvim_buf_line_count(bufnr) then
    vim.notify("quill: invalid selection range", vim.log.levels.WARN)
    return nil
  end
  for _, other in ipairs(sessions[bufnr] or {}) do
    local first, last = range(other)
    if line1 - 1 <= last and line2 - 1 >= first then
      vim.notify("quill: selection overlaps an existing session; finish or cancel it first", vim.log.levels.WARN)
      return nil
    end
  end
  next_id = next_id + 1
  local s = {
    id = next_id,
    source = mentions.source(bufnr),
    bufnr = bufnr,
    win = vim.api.nvim_get_current_win(),
    phase = "prompting",
    original = vim.api.nvim_buf_get_lines(bufnr, line1 - 1, line2, false),
    proposed = {},
    hunks = {},
    current = 1,
    history = {},
    mark = vim.api.nvim_buf_set_extmark(bufnr, anchor_ns, line1 - 1, 0, {
      end_row = line2,
      end_col = 0,
      right_gravity = true,
      end_right_gravity = false,
    }),
  }
  sessions[bufnr] = sessions[bufnr] or {}
  table.insert(sessions[bufnr], s)
  map_session_keys(bufnr)
  if not watched[bufnr] then
    watched[bufnr] = true
    vim.api.nvim_buf_attach(bufnr, false, {
      on_lines = function()
        vim.schedule(function()
          for _, other in ipairs(vim.list_extend({}, sessions[bufnr] or {})) do
            if not valid_selection(other) then
              vim.notify("quill: selected text changed; cancelled session #" .. other.id, vim.log.levels.WARN)
              close(other, "cancel")
            end
          end
          redraw_buffer(bufnr)
        end)
      end,
      on_detach = function()
        watched[bufnr] = nil
        vim.schedule(function() M.cancel_all(bufnr, true) end)
      end,
    })
  end
  if opts.instruction then
    s.history[1] = { instruction = opts.instruction }
    transition(s, "submit")
    run_request(s)
  else
    open_prompt(s)
  end
  return s
end

--- Reopens the prompt (or takes `instruction` directly) to refine the open proposal.
function M.followup(instruction)
  local s = current_session()
  if not s or s.phase ~= "reviewing" then
    return
  end
  if not valid_selection(s) then
    return close(s, "cancel")
  end
  s.win = vim.api.nvim_get_current_win()
  transition(s, "followup")
  if instruction then
    s.history[#s.history + 1] = { instruction = instruction }
    transition(s, "submit")
    run_request(s)
  else
    open_prompt(s)
  end
end

function M.cancel()
  local s = current_session()
  if s then
    close(s, "cancel")
  end
end

function M.accept(all) local s = current_session() if s then resolve(s, "accepted", all) end end
function M.reject(all) local s = current_session() if s then resolve(s, "rejected", all) end end
function M.next_hunk() local s = current_session() if s then move(s, 1) end end
function M.prev_hunk() local s = current_session() if s then move(s, -1) end end

--- Read-only snapshot for statuslines and tests.
function M.get_session(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_buf() == bufnr and vim.api.nvim_get_current_win() or vim.fn.bufwinid(bufnr)
  local row = win ~= -1 and vim.api.nvim_win_get_cursor(win)[1] - 1 or 0
  return session_at(bufnr, row)
end

function M.get_sessions(bufnr)
  return vim.list_extend({}, sessions[bufnr or vim.api.nvim_get_current_buf()] or {})
end

function M.cancel_all(bufnr, unloading)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  for _, s in ipairs(M.get_sessions(bufnr)) do
    close(s, "cancel", true)
  end
  render.clear(bufnr)
  if not unloading then redraw_buffer(bufnr) end
end

local function move_session(step)
  local list = M.get_sessions()
  if #list == 0 then
    return
  end
  table.sort(list, function(a, b) return range(a) < range(b) end)
  local current = current_session()
  for i, s in ipairs(list) do
    if s == current then
      local target = list[(i - 1 + step) % #list + 1]
      target.win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_cursor(0, { range(target) + 1, 0 })
      redraw_buffer(target.bufnr)
      return
    end
  end
end

function M.next_session() move_session(1) end
function M.prev_session() move_session(-1) end

local group = vim.api.nvim_create_augroup("quill_sessions", { clear = true })
vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
  group = group,
  callback = function(args) M.cancel_all(args.buf, true) end,
})
vim.api.nvim_create_autocmd({ "CursorMoved", "BufEnter", "WinEnter" }, {
  group = group,
  callback = function(args)
    if sessions[args.buf] then
      refresh_status(args.buf)
    end
  end,
})

function M.setup(user)
  M.config = vim.tbl_deep_extend("force", M.config, user or {})
  render.define_highlights()
  if M.config.mapping then
    vim.keymap.set("x", M.config.mapping, ":Quill<CR>", { silent = true, desc = "Quill: inline edit" })
  end
end

return M
