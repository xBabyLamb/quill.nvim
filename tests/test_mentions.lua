local H = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/helpers.lua")
H.bootstrap()
local ai = require("quill")
local mentions = require("quill.mentions")
local temp = vim.fn.tempname()
vim.fn.mkdir(temp .. "/.git", "p")
vim.fn.mkdir(temp .. "/src", "p")
local source = { root = temp, dir = temp .. "/src", cwd = temp }
local saved_cwd = vim.fn.getcwd()

local function file(path, lines)
  local handle = assert(io.open(temp .. "/" .. path, "wb"))
  handle:write(table.concat(lines, "\n") .. "\n")
  handle:close()
  return temp .. "/" .. path
end

local function expect_error(fn, fragment)
  local ok, err = pcall(fn)
  H.eq(false, ok, "expected failure")
  H.ok(tostring(err):find(fragment, 1, true), "error explains " .. fragment .. ": " .. tostring(err))
end

local function use_mock()
  ai.setup({ provider = "mock", providers = { mock = {
    interval_ms = 1, chunk_size = 1000,
    response = function(req) return table.concat(req.selection, "\n") .. " -- changed\n" end,
  } }, attachments = { max_file_bytes = 256 * 1024, max_total_bytes = 1024 * 1024 } })
end

local function edit_source()
  H.buffer({ "return 1" })
  vim.api.nvim_buf_set_name(0, temp .. "/src/main-" .. vim.api.nvim_get_current_buf() .. ".lua")
end

H.test("mentions parse multiple paths, quoted spaces, ranges and punctuation", function()
  H.eq({
    { path = "src/auth.lua" },
    { path = "with spaces.lua", first = 2, last = 4 },
    { path = "other.lua", first = 8, last = 8 },
  }, mentions.parse('Use (@src/auth.lua), @"with spaces.lua"#2-4 and @other.lua#8.'), "parsed mentions")
  H.eq({}, mentions.parse([[email user@example.com; \@literal; @ ]]), "ordinary and escaped at signs ignored")
  expect_error(function() mentions.parse('@"unfinished') end, "unclosed")
  expect_error(function() mentions.parse("@file#4-2") end, "invalid line range")
  expect_error(function() mentions.parse('@"file"#oops') end, "invalid line range")
end)

H.test("attachments resolve project paths, source-relative paths, absolute paths and ranges", function()
  local path = file("types.lua", { "first", "second", "third", "fourth" })
  file("src/helper.lua", { "local helper = true" })
  local files = mentions.resolve("use @types.lua#2-3 @./helper.lua @" .. path .. "#1", source)
  H.eq(3, #files, "three files/ranges")
  H.eq("second\nthird", files[1].content, "requested lines only")
  H.eq({ 2, 3 }, { files[1].first, files[1].last }, "line metadata")
  H.eq("local helper = true", files[2].content, "relative to source file")
  H.eq("first", files[3].content, "absolute path and single line")
  H.eq(1, #mentions.resolve("@types.lua @" .. path, source), "same file deduplicated")
  H.eq("third", mentions.resolve("@../types.lua#3", source)[1].content, "parent-relative path")
end)

H.test("loaded buffers contribute unsaved changes, including files not yet on disk", function()
  local path = file("unsaved.lua", { "disk version" })
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved version" })
  H.eq("unsaved version", mentions.resolve("@unsaved.lua", source)[1].content, "latest editor contents")
  local new = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(new, temp .. "/new.lua")
  vim.api.nvim_buf_set_lines(new, 0, -1, false, { "not saved yet" })
  H.eq("not saved yet", mentions.resolve("@new.lua", source)[1].content, "new named buffer")
end)

H.test("attachments reject missing, binary, oversized and out-of-bounds input", function()
  file("binary.dat", { "a\0b" })
  file("large.txt", { "0123456789" })
  file("small.txt", { "abcd" })
  file("another.txt", { "efgh" })
  expect_error(function() mentions.resolve("@missing.lua", source) end, "not found")
  expect_error(function() mentions.resolve("@binary.dat", source) end, "binary")
  expect_error(function() mentions.resolve("@large.txt", source, { max_file_bytes = 5 }) end, "max_file_bytes")
  expect_error(function() mentions.resolve("@small.txt @another.txt", source, { max_total_bytes = 6 }) end, "max_total_bytes")
  expect_error(function() mentions.resolve("@small.txt#2", source) end, "outside file")
  expect_error(function() mentions.resolve("@small.txt#0", source) end, "invalid line range")
end)

H.test("attachments normalize CRLF and support quoted filenames", function()
  file("with spaces.txt", { "one\r", "two\r" })
  H.eq("one\ntwo", mentions.resolve('@"with spaces.txt"', source)[1].content, "line endings normalized")
end)

H.test("attachment snapshots survive follow-ups and new mentions attach on their own turn", function()
  use_mock()
  edit_source()
  file("reference.lua", { "original reference" })
  file("second.lua", { "second reference" })
  local seen = {}
  ai.config.providers.mock.response = function(req)
    seen[#seen + 1] = vim.deepcopy(req)
    return "return 2\n"
  end
  local session = ai.start(1, 1, { instruction = "match @reference.lua" })
  H.wait_phase("reviewing")
  file("reference.lua", { "changed on disk" })
  ai.followup("also use @second.lua")
  H.wait_phase("reviewing")
  local messages = seen[2].messages
  H.ok(messages[1].content:find("original reference", 1, true), "original snapshot retained")
  H.ok(not messages[1].content:find("changed on disk", 1, true), "old context not re-read")
  H.ok(messages[3].content:find("second reference", 1, true), "follow-up file in new turn")
  H.eq(1, #seen[2].attachments, "latest turn exposes its attachments")
  H.eq(2, #session.history, "two independent snapshots")
  ai.followup("read @reference.lua again")
  H.wait_phase("reviewing")
  H.ok(seen[3].messages[5].content:find("changed on disk", 1, true), "new mention captures fresh content")
end)

H.test("bad mentions do not dispatch and a bad follow-up preserves the earlier proposal", function()
  use_mock()
  edit_source()
  local calls, errors = 0, {}
  ai.config.providers.mock.response = function() calls = calls + 1 return "return 2\n" end
  local notify = vim.notify
  vim.notify = function(msg) errors[#errors + 1] = msg end
  ai.start(1, 1, { instruction = "use @does-not-exist.lua" })
  H.eq(0, calls, "invalid initial instruction does not call provider")
  H.eq(nil, ai.get_session(), "invalid initial session cleaned up")
  local s = ai.start(1, 1, { instruction = "valid" })
  H.wait_phase("reviewing")
  ai.followup("use @does-not-exist.lua")
  vim.notify = notify
  H.eq(1, calls, "invalid follow-up does not call provider")
  H.eq("reviewing", s.phase, "earlier review restored")
  H.eq({ "return 2" }, s.proposed, "earlier proposal retained")
  H.eq(1, #s.history, "bad turn removed")
  H.ok(errors[1]:find("does-not-exist.lua", 1, true), "error names the missing attachment")
end)

H.test("completion locates mentions without treating emails or escaped at signs as files", function()
  H.eq({ 5, "src/a" }, { mentions.completion_token("use @src/a", 10) }, "file token position")
  H.eq({ 5, "with sp" }, { mentions.completion_token('use @"with sp', 13) }, "quoted path")
  H.eq({}, { mentions.completion_token("user@example.com", 16) }, "email ignored")
  H.eq({}, { mentions.completion_token([[use \@literal]], 13) }, "escaped mention ignored")
  H.eq({}, { mentions.completion_token("@path#2", 7) }, "line range not completed")
  H.eq({}, { mentions.completion_token("@path then", 10) }, "completed mention ignored")
  local found = mentions.candidates({ "src/auth.lua", "types.lua", "with spaces.lua" }, "auth")
  H.eq("@src/auth.lua", found[1].word, "fuzzy file candidate")
  H.eq('@"with spaces.lua"', mentions.candidates({ "with spaces.lua" }, "")[1].word, "spaces quoted automatically")
end)

H.test("file index is asynchronous and respects project ignore rules", function()
  file(".gitignore", { "ignored.txt" })
  file("ignored.txt", { "ignored" })
  file("visible.txt", { "visible" })
  local result, done
  local job = mentions.index(source, function(files) result, done = files, true end)
  H.ok(job ~= nil, "index is a subprocess")
  H.ok(vim.wait(2000, function() return done end, 5), "index completes")
  H.ok(vim.tbl_contains(result, "visible.txt"), "normal file offered")
  H.ok(not vim.tbl_contains(result, "ignored.txt"), "ignored file excluded")
end)

vim.cmd.cd(saved_cwd)
vim.fn.delete(temp, "rf")
H.finish()
