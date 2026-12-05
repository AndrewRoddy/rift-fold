-- rift-fold: folding by indent, with Vim's keys (zc zo za zR zM).
--
-- rift has no way to hide lines. It draws every line in the buffer, and
-- conceal only works inside a line. So closing a fold actually cuts its
-- lines out of the buffer and keeps them here. The fold's first line stays,
-- with "··· N lines" after it, and opening the fold puts the lines back.
--
-- Since the lines really are gone, saving would write the file without
-- them. So after every save they get written back into the file on disk,
-- and the file always has all of its text, even while folded.
--
-- Folds work like Vim's foldmethod=indent: a fold is the lines under a line
-- that are indented more than it. If nothing under the cursor line is
-- indented more, it's the fold the cursor is inside. A closing line like
-- `}`, `)`, `end` or `</tag>` at the same indent as the first line gets
-- folded too.
local M = {
  name = "rift-fold",
  version = "0.2.0",
  api_level = 1,
  options = {
    text = { type = "string", default = "  ··· %d lines", desc = "Shown after a closed fold's first line; %d is how many lines it hides" },
    style = { type = "table", default = { fg = "#928374", italic = true }, desc = "Style of that text" },
    keys = { type = "boolean", default = true, desc = "Map zc zo za zR zM" },
  },
}

local KIND = "fold.closed"
local NS = "rift-fold"

local opts = { text = "  ··· %d lines", style = { fg = "#928374", italic = true } }

local function cur_buf() return rift.buf() end
local function cursor()
  local c = rift.win():cursor()
  return c.row, c.col
end
local function set_cursor(row, col)
  local line = rift.buf():line(row)
  rift.win():set_cursor({ row = row, col = math.min(col, math.max(#line - 1, 0)) })
end

-- The closed folds in each buffer, by the id of the annotation that marks
-- them: folds[buf][id] = { lines = the hidden lines, seen = ... }.
local folds = {}

local function buf_folds(buf)
  folds[buf] = folds[buf] or {}
  return folds[buf]
end

local function is_blank(line) return line:match("^%s*$") ~= nil end

local function indent_of(line)
  local tw = rift.buf():opt("tabwidth") or 4
  local n = 0
  for c in line:gmatch(".") do
    if c == " " then n = n + 1
    elseif c == "\t" then n = n + tw - (n % tw)
    else break end
  end
  return n
end

local function is_closer(line)
  local s = line:match("^%s*(.-)%s*$")
  return s:match("^[%]%)}]+[%)%],;]*$") ~= nil
    or s:match("^end[%s%),;]*$") ~= nil
    or s:match("^</[%w%-%.:_]+>$") ~= nil
end

-- The annotation marking fold `id` in `buf`, or nil.
local function annotation(buf, id)
  return buf:annotations({ id = id })[1]
end

-- Which line a fold's lines go back in front of. A fold's annotation sits at
-- the end of its first line, so normally that's the next line. If the first
-- line was deleted, the annotation moves to the start of the next line and
-- the lines go back in front of that one. (A fold's first line is never
-- blank, so the annotation is only at the start of a line if that happened.)
local function insert_line(pos)
  if pos.col == 0 then
    return pos.row, nil
  end
  return pos.row + 1, pos.row
end

-- The current buffer's closed folds, bottom one first. `L` is the line they
-- go back in front of, and `header` is their first line.
local function closed_folds()
  local list = {}
  local buf = cur_buf()
  local recs = folds[buf.id]
  if not recs then return list end
  for id, rec in pairs(recs) do
    local a = annotation(buf, id)
    if a and a.pos then
      local L, header = insert_line(a.pos)
      list[#list + 1] = { id = id, rec = rec, L = L, header = header }
    end
  end
  table.sort(list, function(x, y) return x.L > y.L end)
  return list
end

local function drop(buf, id)
  pcall(function() buf:unannotate({ id = id }) end)
  if folds[buf.id] then folds[buf.id][id] = nil end
end

-- Forget folds that aren't there any more. Pressing `u` after closing a
-- fold puts its lines back, and reloading the file can drop an annotation.
local function validate()
  local buf = cur_buf()
  local recs = folds[buf.id]
  if not recs or next(recs) == nil then return end
  local lines = buf:lines()
  for id, rec in pairs(recs) do
    local a = annotation(buf, id)
    if not a or not a.pos then
      if rec.seen then recs[id] = nil end
    else
      rec.seen = true
      local L = insert_line(a.pos)
      local same = L + #rec.lines - 1 <= #lines
      for i = 1, #rec.lines do
        if not same or lines[L + i - 1] ~= rec.lines[i] then same = false; break end
      end
      if same then drop(buf, id) end
    end
  end
end

-- Put the `stored` lines back in front of line L. (A plugin's edits in one
-- go are one undo step.)
local function put_back(lines, L, stored)
  local buf = cur_buf()
  if L <= #lines then
    buf:set_lines(L, L - 1, stored)
  else
    buf:append(stored)
  end
end

-- The fold that starts on line `h`, as { s = h, e = its last line }, or nil.
local function block_from(lines, h)
  if is_blank(lines[h]) then return nil end
  local hi = indent_of(lines[h])
  local e, i = h, h + 1
  while i <= #lines do
    if not is_blank(lines[i]) then
      if indent_of(lines[i]) <= hi then break end
      e = i
    end
    i = i + 1
  end
  if e == h then return nil end
  local j = e + 1
  while j <= #lines and is_blank(lines[j]) do j = j + 1 end
  if j <= #lines and indent_of(lines[j]) == hi and is_closer(lines[j]) then e = j end
  return { s = h, e = e }
end

-- The fold for a cursor on `row`: the one starting there, or else the one
-- it's inside.
local function block_at(lines, row)
  local b = block_from(lines, row)
  if b then return b end
  local r = row
  while r <= #lines and is_blank(lines[r]) do r = r + 1 end
  if r > #lines then return nil end
  local ind = indent_of(lines[r])
  if is_closer(lines[r]) then ind = ind + 1 end -- a `}` goes with the fold above it
  for h = row - 1, 1, -1 do
    if not is_blank(lines[h]) and indent_of(lines[h]) < ind then
      b = block_from(lines, h)
      if b and b.e >= row then return b end
      if not b then return nil end
      ind = indent_of(lines[h])
    end
  end
  return nil
end

-- Close fold b. Any closed folds inside it (from `closed`) become part of
-- it, so opening b shows everything again.
local function close_block(lines, b, closed)
  local buf = cur_buf()
  local stored = {}
  for i = b.s + 1, b.e do
    for _, f in ipairs(closed) do
      if not f.header and f.L == i then
        for _, l in ipairs(f.rec.lines) do stored[#stored + 1] = l end
        drop(buf, f.id)
      end
    end
    stored[#stored + 1] = lines[i]
    for _, f in ipairs(closed) do
      if f.L == i + 1 and f.header == i then
        for _, l in ipairs(f.rec.lines) do stored[#stored + 1] = l end
        drop(buf, f.id)
      end
    end
  end

  if b.e < #lines then
    buf:set_lines(b.s + 1, b.e, {})
  else
    -- The fold goes to the end of a file with no newline at the end, so
    -- take the newline after its first line too.
    buf:set_lines(b.s, b.e, { lines[b.s] })
  end

  local id = buf:annotate({
    ns = NS,
    kind = KIND,
    pos = { row = b.s, col = #lines[b.s] },
    stickiness = "persist",
    adornment = { text = string.format(opts.text, #stored), placement = "trailing",
                  style = opts.style },
  })
  buf_folds(buf.id)[id] = { lines = stored, seen = false }
end

local function fold_on(closed, row)
  for _, f in ipairs(closed) do
    if f.header == row or (not f.header and f.L == row) then return f end
  end
end

local function context()
  if cur_buf():info().kind ~= "file" then return nil end
  validate()
  local lines = cur_buf():lines()
  return lines, closed_folds()
end

function M.close()
  local lines, closed = context()
  if not lines then return end
  local row, col = cursor()
  local b = block_at(lines, row)
  if not b then return end
  close_block(lines, b, closed)
  set_cursor(b.s, col)
end

function M.open()
  local lines, closed = context()
  if not lines then return end
  local row, col = cursor()
  local f = fold_on(closed, row)
  if not f then return end
  put_back(lines, f.L, f.rec.lines)
  drop(cur_buf(), f.id)
  set_cursor(row, col)
end

function M.toggle()
  local lines, closed = context()
  if not lines then return end
  local row = cursor()
  if fold_on(closed, row) then M.open() else M.close() end
end

function M.open_all()
  local lines, closed = context()
  if not lines or #closed == 0 then return end
  local row, col = cursor()
  local buf = cur_buf()
  -- Bottom to top, so the line numbers above don't change.
  for _, f in ipairs(closed) do put_back(lines, f.L, f.rec.lines) end
  -- Keep the cursor on the same text.
  for _, f in ipairs(closed) do
    if f.L <= row then row = row + #f.rec.lines end
    drop(buf, f.id)
  end
  set_cursor(row, col)
end

function M.close_all()
  local lines, closed = context()
  if not lines then return end
  local row, col = cursor()
  local blocks, r = {}, 1
  while r <= #lines do
    local b = block_from(lines, r)
    if b then blocks[#blocks + 1] = b; r = b.e + 1 else r = r + 1 end
  end
  if #blocks == 0 then return end
  for i = #blocks, 1, -1 do close_block(lines, blocks[i], closed) end
  for i = #blocks, 1, -1 do
    local b = blocks[i]
    if row > b.e then row = row - (b.e - b.s)
    elseif row > b.s then row = b.s end
  end
  set_cursor(row, col)
end

-- `buf` is a Buf handle or a buffer id; the current buffer if nil.
function M.has_folds(buf)
  local id = buf == nil and cur_buf().id or (type(buf) == "number" and buf or buf.id)
  local recs = folds[id]
  return recs ~= nil and next(recs) ~= nil
end

-- rift just saved the folded buffer, so put the hidden lines back into the
-- file.
local function restore_file(ev)
  if not M.has_folds(ev.buf) or cur_buf().id ~= ev.buf.id or not ev.path then return end
  local closed = closed_folds()
  if #closed == 0 then return end

  local data = rift.fs.read(ev.path)
  if not data then return end

  local crlf = ev.buf:info().line_ending == "crlf"
  local parts, pos = {}, 1
  while true do
    local nl = data:find("\n", pos, true)
    if not nl then parts[#parts + 1] = data:sub(pos); break end
    local line = data:sub(pos, nl - 1)
    if crlf then line = line:gsub("\r$", "") end
    parts[#parts + 1] = line
    pos = nl + 1
  end

  -- The file has the same lines as the buffer. Go bottom to top.
  for _, c in ipairs(closed) do
    for i = #c.rec.lines, 1, -1 do
      table.insert(parts, math.min(c.L, #parts + 1), c.rec.lines[i])
    end
  end

  local ok, err = rift.fs.write(ev.path, table.concat(parts, crlf and "\r\n" or "\n"))
  if not ok then
    rift.notify("rift-fold: couldn't write folded lines back to " .. ev.path .. ": " .. tostring(err), "error")
  end
end

function M.setup(o)
  opts = o

  local function cmd(name, fn, desc) rift.cmd.register(name, fn, { desc = desc }) end
  cmd("FoldClose", M.close, "Close the fold under the cursor")
  cmd("FoldOpen", M.open, "Open the fold under the cursor")
  cmd("FoldToggle", M.toggle, "Toggle the fold under the cursor")
  cmd("FoldOpenAll", M.open_all, "Open every fold")
  cmd("FoldCloseAll", M.close_all, "Close every top-level block")

  if opts.keys then
    rift.map.set("n", "zc", M.close, { desc = "Close the fold under the cursor" })
    rift.map.set("n", "zo", M.open, { desc = "Open the fold under the cursor" })
    rift.map.set("n", "za", M.toggle, { desc = "Toggle the fold under the cursor" })
    rift.map.set("n", "zR", M.open_all, { desc = "Open every fold" })
    rift.map.set("n", "zM", M.close_all, { desc = "Close every top-level block" })
  end

  rift.event.on("BufSavePost", restore_file)
  rift.event.on("TextChanged", validate)
  rift.event.on("CursorHold", validate)
  rift.event.on("BufClose", function(ev) folds[ev.id] = nil end)
end

return M
