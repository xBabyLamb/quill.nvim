-- File mentions are resolved before dispatch so every provider receives the same context.
local M = {}

function M.source(bufnr)
  local cwd = vim.fn.getcwd()
  local name = vim.api.nvim_buf_get_name(bufnr)
  local dir = name ~= "" and vim.fs.dirname(name) or cwd
  return { cwd = cwd, dir = dir, root = vim.fs.root(dir, ".git") or cwd }
end

local function boundary(text, pos)
  return pos == 1 or text:sub(pos - 1, pos - 1):match("[%s%(%[%{]") ~= nil
end

--- Parse explicit @path, @"path with spaces", and optional #line or #first-last.
function M.parse(text)
  local out, pos = {}, 1
  while pos <= #text do
    local at = text:find("@", pos, true)
    if not at then break end
    pos = at + 1
    if boundary(text, at) then
      local quote = text:sub(pos, pos)
      local path, suffix
      if quote == '"' or quote == "'" then
        local stop = text:find(quote, pos + 1, true)
        if not stop then error("unclosed quoted file mention", 0) end
        path = text:sub(pos + 1, stop - 1)
        pos = stop + 1
        suffix = text:sub(pos):match("^#[^%s,;%)%]%}<>\"'`]+") or ""
        pos = pos + #suffix
      else
        local token = text:sub(pos):match("^[^%s,;%)%]%}<>\"'`]+")
        if token then
          pos = pos + #token
          token = token:gsub("[%.:!?]+$", "")
          path, suffix = token:match("^(.-)(#.*)$")
          path = path or token
        end
      end
      if path and path ~= "" then
        local first, last
        if suffix and suffix ~= "" then
          first, last = suffix:match("^#(%d+)%-(%d+)$")
          first = first or suffix:match("^#(%d+)$")
          if not first then error("invalid line range in @" .. path .. suffix, 0) end
          first, last = tonumber(first), tonumber(last or first)
          if first < 1 or last < first then error("invalid line range in @" .. path .. suffix, 0) end
        end
        out[#out + 1] = { path = path, first = first, last = last }
      end
    end
  end
  return out
end

local function absolute(path)
  return path:sub(1, 1) == "/" or path:match("^%a:[/\\]") ~= nil
end

local function paths(path, source)
  if path:sub(1, 2) == "~/" then
    return { vim.fs.normalize(vim.uv.os_homedir() .. path:sub(2)) }
  end
  if absolute(path) then return { vim.fs.normalize(path) } end
  if path:match("^%.%./") or path:match("^%./") then
    return { vim.fs.normalize(source.dir .. "/" .. path) }
  end
  local out = {}
  for _, base in ipairs({ source.root, source.dir, source.cwd }) do
    out[#out + 1] = vim.fs.normalize(base .. "/" .. path)
  end
  return out
end

local function loaded_buffer(path)
  local canonical = vim.uv.fs_realpath(path) or path
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" and (vim.uv.fs_realpath(name) or vim.fs.normalize(name)) == canonical then
        return buf
      end
    end
  end
end

local function read(mention, source, limit)
  for _, path in ipairs(paths(mention.path, source)) do
    local buf = loaded_buffer(path)
    local stat = vim.uv.fs_stat(path)
    if buf or (stat and stat.type == "file") then
      local text
      if buf then
        if vim.api.nvim_buf_get_offset(buf, vim.api.nvim_buf_line_count(buf)) > limit then
          error("attachment exceeds max_file_bytes: @" .. mention.path, 0)
        end
        text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      else
        if stat.size > limit then error("attachment exceeds max_file_bytes: @" .. mention.path, 0) end
        local file, err = io.open(path, "rb")
        if not file then error("cannot read @" .. mention.path .. ": " .. tostring(err), 0) end
        text = file:read(limit + 1) or ""
        file:close()
      end
      if #text > limit then error("attachment exceeds max_file_bytes: @" .. mention.path, 0) end
      if text:find("\0", 1, true) then error("binary attachment is not supported: @" .. mention.path, 0) end
      local lines = vim.split(text, "\n", { plain = true })
      if #lines > 1 and lines[#lines] == "" then table.remove(lines) end
      for i, line in ipairs(lines) do lines[i] = line:gsub("\r$", "") end
      local first, last = mention.first or 1, mention.last or #lines
      if first > #lines or last > #lines then error("line range outside file: @" .. mention.path, 0) end
      return {
        path = vim.uv.fs_realpath(path) or path,
        first = first,
        last = last,
        content = table.concat(vim.list_slice(lines, first, last), "\n"),
      }
    end
  end
  error("attachment not found: @" .. mention.path, 0)
end

function M.resolve(instruction, source, opts)
  opts = opts or {}
  local out, seen, total = {}, {}, 0
  for _, mention in ipairs(M.parse(instruction)) do
    local file = read(mention, source, opts.max_file_bytes or 256 * 1024)
    local key = ("%s#%d-%d"):format(file.path, file.first, file.last)
    if not seen[key] then
      total = total + #file.content
      if total > (opts.max_total_bytes or 1024 * 1024) then
        error("attachments exceed max_total_bytes", 0)
      end
      seen[key], out[#out + 1] = true, file
    end
  end
  return out
end

function M.format(files)
  local parts = {}
  for _, file in ipairs(files) do
    parts[#parts + 1] = ('<attached_file path=%q lines="%d-%d">\n%s\n</attached_file>')
      :format(file.path, file.first, file.last, file.content)
  end
  return table.concat(parts, "\n\n")
end

--- Locate the mention being typed. `col` is a 0-based byte offset after the cursor.
function M.completion_token(text, col)
  text = text:sub(1, col)
  for at = #text, 1, -1 do
    if text:sub(at, at) == "@" and boundary(text, at) then
      local query = text:sub(at + 1)
      local quote = query:sub(1, 1)
      if quote == '"' or quote == "'" then
        query = query:sub(2)
        if query:find(quote, 1, true) then return end
      elseif query:find("[%s,;%)%]%}]") then
        return
      end
      if query:find("#", 1, true) then return end
      return at, query
    end
  end
end

local function word(path)
  return path:find("[%s,;%)%]%}#]") and ('@"' .. path .. '"') or ("@" .. path)
end

function M.candidates(files, query)
  local matches = query == "" and files or vim.fn.matchfuzzy(files, query)
  local out = {}
  for i = 1, math.min(#matches, 40) do
    local path = matches[i]
    if not path:find('["\n\r]') then
      out[#out + 1] = { word = word(path), abbr = path, menu = "[file]", dup = 0 }
    end
  end
  return out
end

-- Index asynchronously once per prompt. rg respects ignore files; no shell interpolation.
function M.index(source, callback)
  if vim.fn.executable("rg") == 0 then
    callback(nil)
    return
  end
  return vim.system({ "rg", "--files", "--hidden", "-g", "!.git", "-g", "!.env*" },
    { cwd = source.root, text = true }, function(result)
      vim.schedule(function()
        callback(result.code <= 1 and vim.split(result.stdout or "", "\n", { trimempty = true }) or nil)
      end)
    end)
end

function M.local_candidates(source, query)
  local out = {}
  local typed = paths(query, source)[1]
  for _, path in ipairs(vim.fn.getcompletion(typed, "file")) do
    if path:sub(-1) ~= "/" then
      if not absolute(query) and query:sub(1, 1) ~= "." and query:sub(1, 1) ~= "~"
          and path:sub(1, #source.root + 1) == source.root .. "/" then
        path = path:sub(#source.root + 2)
      end
      out[#out + 1] = { word = word(path), abbr = path, menu = "[file]", dup = 0 }
    end
  end
  return out
end

return M
