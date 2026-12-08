-- Dependency-free readers for Office Open XML files (.docx, .pptx, .xlsx).
-- They only need `unzip`, so they work anywhere pandoc and friends are missing.
local M = {}

local byte = string.byte
local char = string.char
local find = string.find
local sub = string.sub
local rep = string.rep
local concat = table.concat
local floor = math.floor
local max = math.max
local min = math.min
local tonumber = tonumber

local ok_tnew, table_new = pcall(require, "table.new")
if not ok_tnew then
  table_new = function()
    return {}
  end
end

local zip_globs = { ["["] = "[[]", ["*"] = "[*]", ["?"] = "[?]" }
local function zip_escape(member)
  return (member:gsub("[%[%*%?]", zip_globs))
end

local function unzip_list(path)
  local ok, proc = pcall(vim.system, { "unzip", "-Z1", vim.fn.fnamemodify(path, ":p") }, { text = true, timeout = 30000 })
  if not ok then
    return nil
  end
  local r = proc:wait()
  if r.code ~= 0 or (r.signal or 0) ~= 0 then
    return nil
  end
  return vim.split(r.stdout, "\n", { trimempty = true })
end

local function expand_cdata(xml)
  if not find(xml, "<![CDATA[", 1, true) then
    return xml
  end
  -- CDATA is text in which nothing is markup. Escape its "&" and "<" as element text,
  -- so the readers' one entity-decoding pass turns it back into exactly what it held.
  return (xml:gsub("<!%[CDATA%[(.-)%]%]>", function(text)
    return (text:gsub("&", "&amp;"):gsub("<", "&lt;"))
  end))
end

local function unzip_read(path, member)
  local ok, proc = pcall(vim.system, { "unzip", "-p", vim.fn.fnamemodify(path, ":p"), zip_escape(member) }, { text = true, timeout = 30000 })
  if not ok then
    return nil
  end
  local r = proc:wait()
  if r.code ~= 0 or (r.signal or 0) ~= 0 or r.stdout == "" then
    return nil
  end
  return expand_cdata(r.stdout)
end

local function utf8_char(cp)
  if cp <= 0x7F then
    return char(cp)
  elseif cp <= 0x7FF then
    return char(0xC0 + floor(cp / 64), 0x80 + cp % 64)
  elseif cp <= 0xFFFF then
    return char(0xE0 + floor(cp / 4096), 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
  else
    return char(0xF0 + floor(cp / 262144), 0x80 + floor(cp / 4096) % 64, 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
  end
end

-- Decodes one entity starting at `&` (position `amp`) within `s[1..limit]`.
-- Returns (decoded_str, next_pos) or nil if not a valid XML entity.
local function decode_entity(s, amp, limit)
  local b1 = byte(s, amp + 1)
  if b1 == 97 then -- 'a': amp; or apos;
    local b2 = byte(s, amp + 2)
    if b2 == 109 and amp + 4 <= limit and byte(s, amp + 3) == 112 and byte(s, amp + 4) == 59 then
      return "&", amp + 5
    elseif
      b2 == 112
      and amp + 5 <= limit
      and byte(s, amp + 3) == 111
      and byte(s, amp + 4) == 115
      and byte(s, amp + 5) == 59
    then
      return "'", amp + 6
    end
  elseif b1 == 108 then -- 'l': lt;
    if amp + 3 <= limit and byte(s, amp + 2) == 116 and byte(s, amp + 3) == 59 then
      return "<", amp + 4
    end
  elseif b1 == 103 then -- 'g': gt;
    if amp + 3 <= limit and byte(s, amp + 2) == 116 and byte(s, amp + 3) == 59 then
      return ">", amp + 4
    end
  elseif b1 == 113 then -- 'q': quot;
    if
      amp + 5 <= limit
      and byte(s, amp + 2) == 117
      and byte(s, amp + 3) == 111
      and byte(s, amp + 4) == 116
      and byte(s, amp + 5) == 59
    then
      return '"', amp + 6
    end
  elseif b1 == 35 then -- '#': numeric entity
    local semi = find(s, ";", amp + 2, true)
    if semi and semi <= limit and semi - amp <= 40 then
      local b2 = byte(s, amp + 2)
      local hex = b2 == 120 or b2 == 88
      local j = hex and amp + 3 or amp + 2
      if j < semi then
        local num = 0
        local valid = true
        if hex then
          while j < semi do
            local c = byte(s, j)
            local d
            if c >= 48 and c <= 57 then
              d = c - 48
            elseif c >= 97 and c <= 102 then
              d = c - 87
            elseif c >= 65 and c <= 70 then
              d = c - 55
            else
              valid = false
              break
            end
            num = num * 16 + d
            if num > 0x10FFFF then
              valid = false
              break
            end
            j = j + 1
          end
        else
          while j < semi do
            local c = byte(s, j)
            if c >= 48 and c <= 57 then
              num = num * 10 + (c - 48)
              if num > 0x10FFFF then
                valid = false
                break
              end
            else
              valid = false
              break
            end
            j = j + 1
          end
        end
        -- XML has no NUL, surrogates or code points past U+10FFFF.
        if valid and num >= 1 and (num < 0xD800 or num > 0xDFFF) then
          return utf8_char(num), semi + 1
        end
      end
    end
  end
  return nil
end

local unescape_buf = table_new(32, 0)

function M.unescape(s)
  local amp = find(s, "&", 1, true)
  if not amp then
    return s
  end
  local len = #s
  -- Decode in one pass: something decoded here must not be decoded again.
  local n, pos = 0, 1
  while amp do
    local decoded, next_pos = decode_entity(s, amp, len)
    if decoded then
      if amp > pos then
        n = n + 1
        unescape_buf[n] = sub(s, pos, amp - 1)
      end
      n = n + 1
      unescape_buf[n] = decoded
      pos = next_pos
      amp = find(s, "&", pos, true)
    else
      amp = find(s, "&", amp + 1, true)
    end
  end
  if n == 0 then
    return s
  end
  if pos <= len then
    n = n + 1
    unescape_buf[n] = sub(s, pos)
  end
  return concat(unescape_buf, "", 1, n)
end

-- Appends `s[first..last]` with XML entities decoded directly into `dst[n+1..]`.
local function append_unescaped(s, first, last, dst, n)
  local amp = find(s, "&", first, true)
  if not amp or amp > last then
    n = n + 1
    dst[n] = sub(s, first, last)
    return n
  end
  local pos = first
  while amp and amp <= last do
    local decoded, next_pos = decode_entity(s, amp, last)
    if decoded then
      if amp > pos then
        n = n + 1
        dst[n] = sub(s, pos, amp - 1)
      end
      n = n + 1
      dst[n] = decoded
      pos = next_pos
      amp = find(s, "&", pos, true)
    else
      amp = find(s, "&", amp + 1, true)
    end
  end
  if pos <= last then
    n = n + 1
    dst[n] = sub(s, pos, last)
  end
  return n
end

local function is_delim(b)
  return b == 62 or b == 47 or b == 32 or b == 9 or b == 10 or b == 13
end

local function is_space(b)
  return b == 32 or b == 9 or b == 10 or b == 11 or b == 12 or b == 13
end

local function trim(s)
  local len = #s
  local a = 1
  while a <= len and is_space(byte(s, a)) do
    a = a + 1
  end
  if a > len then
    return ""
  end
  local z = len
  while z > a and is_space(byte(s, z)) do
    z = z - 1
  end
  if a == 1 and z == len then
    return s
  end
  return sub(s, a, z)
end

local function attr(attrs, name)
  return attrs:match("%s" .. name .. '="([^"]*)"')
end

-- Plain-search attribute lookup inside `xml[from..to]` (matching `%sname="([^"]*)"`).
local function attr_in(xml, from, to, needle)
  local pos = find(xml, needle, from, true)
  local nlen = #needle
  while pos and pos < to do
    if pos > from then
      local prev = byte(xml, pos - 1)
      if prev == 32 or prev == 9 or prev == 10 or prev == 13 then
        local vstart = pos + nlen
        local vend = find(xml, '"', vstart, true)
        if vend and vend <= to then
          return sub(xml, vstart, vend - 1)
        end
        return nil
      end
    end
    pos = find(xml, needle, pos + 1, true)
  end
  return nil
end

-- Maps relationship ids to the part paths they point to, relative to `base`.
local function relationships(path, rels_member, base)
  local map = {}
  for tag in (unzip_read(path, rels_member) or ""):gmatch("<Relationship%s[^>]*>") do
    local id, target = attr(tag, "Id"), attr(tag, "Target")
    if id and target then
      map[id] = byte(target, 1) == 47 and sub(target, 2) or base .. target
    end
  end
  return map
end

local function squeeze_blank_lines(lines, count)
  count = count or #lines
  local n = 0
  for i = 1, count do
    local line = lines[i]
    local e = #line
    while e > 0 and is_space(byte(line, e)) do
      e = e - 1
    end
    if e ~= #line then
      line = sub(line, 1, e)
    end
    if line ~= "" or (n > 0 and lines[n] ~= "") then
      n = n + 1
      lines[n] = line
    end
  end
  return concat(lines, "\n", 1, n)
end

local heading_prefixes = {
  [0] = " ",
  "# ",
  "## ",
  "### ",
  "#### ",
  "##### ",
  "###### ",
  "####### ",
  "######## ",
  "######### ",
}

function M.docx(path)
  local xml = unzip_read(path, "word/document.xml")
  if not xml then
    return nil, "word/document.xml not found (is this a valid .docx?)"
  end

  local len = #xml
  local lines, ln = table_new(max(256, floor(len / 128)), 0), 0
  -- para[1] is reserved for `prefix` so paragraphs need only one concat; content starts at 2.
  local para, pn, prefix = table_new(32, 0), 1, ""
  local in_tabs, cell_depth = false, 0
  local row, rn = table_new(16, 0), 0

  -- Byte-level tokenizer: only touches `w:` tags and decodes entities directly into `para`.
  local lt = find(xml, "<", 1, true)
  while lt do
    local gt = find(xml, ">", lt + 1, true)
    if not gt then
      break
    end
    local start = lt + 1
    local closing = byte(xml, start) == 47
    if closing then
      start = start + 1
    end
    local next_lt = find(xml, "<", gt + 1, true)

    -- Every tag docx handles is in the `w:` namespace (bytes 119, 58).
    if byte(xml, start) == 119 and byte(xml, start + 1) == 58 then
      local c, d = byte(xml, start + 2), byte(xml, start + 3)
      if c == 116 then -- w:t, w:tc, w:tr, w:tbl, w:tab, w:tabs
        if is_delim(d) then -- w:t
          -- Its text follows the opening tag; the closing one would add it twice.
          if not closing and byte(xml, gt - 1) ~= 47 then
            local t_end = (next_lt or len + 1) - 1
            if t_end >= gt + 1 then
              pn = append_unescaped(xml, gt + 1, t_end, para, pn)
            end
          end
        elseif d == 99 and is_delim(byte(xml, start + 4)) then -- w:tc
          if byte(xml, gt - 1) == 47 then
            rn = rn + 1
            row[rn] = ""
          else
            if closing then
              local text = pn == 1 and "" or (pn == 2 and para[2] or concat(para, "", 2, pn))
              pn, prefix = 1, ""
              rn = rn + 1
              row[rn] = trim(text)
            end
            cell_depth = cell_depth + (closing and -1 or 1)
          end
        elseif d == 114 and is_delim(byte(xml, start + 4)) then -- w:tr
          if closing then
            ln = ln + 1
            lines[ln] = "| " .. concat(row, " | ", 1, rn) .. " |"
            rn = 0
          end
        elseif d == 98 and byte(xml, start + 4) == 108 and is_delim(byte(xml, start + 5)) then -- w:tbl
          if closing then
            ln = ln + 1
            lines[ln] = ""
          end
        elseif d == 97 and byte(xml, start + 4) == 98 then -- w:tab / w:tabs
          local b5 = byte(xml, start + 5)
          if is_delim(b5) then -- w:tab
            if not closing and not in_tabs then
              pn = pn + 1
              para[pn] = "\t"
            end
          elseif b5 == 115 and is_delim(byte(xml, start + 6)) then -- w:tabs
            -- Tab stops of a paragraph's style (<w:tabs><w:tab w:pos=…/></w:tabs>), not tabs in its text.
            in_tabs = not closing and byte(xml, gt - 1) ~= 47
          end
        end
      elseif c == 112 then -- w:p, w:pStyle
        if is_delim(d) then -- w:p
          if closing or byte(xml, gt - 1) == 47 then
            if cell_depth > 0 then
              pn = pn + 1
              para[pn] = " "
            else
              ln = ln + 1
              if pn == 1 then
                lines[ln] = prefix
              elseif prefix == "" then
                lines[ln] = pn == 2 and para[2] or concat(para, "", 2, pn)
              else
                para[1] = prefix
                lines[ln] = concat(para, "", 1, pn)
              end
              ln = ln + 1
              lines[ln] = ""
              pn, prefix = 1, ""
            end
          end
        elseif
          d == 83
          and byte(xml, start + 4) == 116
          and byte(xml, start + 5) == 121
          and byte(xml, start + 6) == 108
          and byte(xml, start + 7) == 101
          and is_delim(byte(xml, start + 8))
        then -- w:pStyle
          local val = attr_in(xml, start + 8, gt - 1, 'w:val="')
          if val then
            local style = val:lower()
            if sub(style, 1, 7) == "heading" then
              local dgt = byte(style, 8)
              if dgt and dgt >= 48 and dgt <= 57 then
                prefix = heading_prefixes[dgt - 48]
              end
            elseif style == "title" then
              prefix = "# "
            end
          end
        end
      elseif c == 110 then -- w:numPr
        if
          not closing
          and prefix == ""
          and d == 117
          and byte(xml, start + 4) == 109
          and byte(xml, start + 5) == 80
          and byte(xml, start + 6) == 114
          and is_delim(byte(xml, start + 7))
        then
          prefix = "- "
        end
      elseif (c == 98 or c == 99) and d == 114 and is_delim(byte(xml, start + 4)) then -- w:br / w:cr
        if not closing then
          pn = pn + 1
          para[pn] = cell_depth > 0 and " " or "\n"
        end
      end
    end
    lt = next_lt
  end
  return squeeze_blank_lines(lines, ln)
end

local function paragraphs_text(xml)
  local lines, ln = {}, 0
  local para, pn = table_new(16, 0), 0
  local len = #xml
  local lt = find(xml, "<", 1, true)
  while lt do
    local gt = find(xml, ">", lt + 1, true)
    if not gt then
      break
    end
    local start = lt + 1
    local closing = byte(xml, start) == 47
    if closing then
      start = start + 1
    end
    local next_lt = find(xml, "<", gt + 1, true)
    if byte(xml, start) == 97 and byte(xml, start + 1) == 58 then -- a:
      local c, d = byte(xml, start + 2), byte(xml, start + 3)
      if c == 116 and is_delim(d) then -- a:t
        if not closing and byte(xml, gt - 1) ~= 47 then
          local t_end = (next_lt or len + 1) - 1
          if t_end >= gt + 1 then
            pn = append_unescaped(xml, gt + 1, t_end, para, pn)
          end
        end
      elseif c == 112 and is_delim(d) then -- a:p
        if closing or byte(xml, gt - 1) == 47 then
          ln = ln + 1
          lines[ln] = pn == 0 and "" or (pn == 1 and para[1] or concat(para, "", 1, pn))
          pn = 0
        end
      elseif c == 98 and d == 114 and is_delim(byte(xml, start + 4)) then -- a:br
        if not closing then
          pn = pn + 1
          para[pn] = "\n"
        end
      end
    end
    lt = next_lt
  end
  return lines
end

function M.pptx(path)
  local slides = {}
  local presentation = unzip_read(path, "ppt/presentation.xml")
  if presentation then
    local rels = relationships(path, "ppt/_rels/presentation.xml.rels", "ppt/")
    for tag in presentation:gmatch("<p:sldId%s[^>]*>") do
      local rid = tag:match('%s[%w]+:id="([^"]*)"')
      if rid and rels[rid] then
        slides[#slides + 1] = rels[rid]
      end
    end
  end
  if #slides == 0 then
    local numbered = {}
    for _, member in ipairs(unzip_list(path) or {}) do
      local n = member:match("^ppt/slides/slide(%d+)%.xml$")
      if n then
        numbered[#numbered + 1] = { tonumber(n), member }
      end
    end
    table.sort(numbered, function(a, b)
      return a[1] < b[1]
    end)
    for _, s in ipairs(numbered) do
      slides[#slides + 1] = s[2]
    end
  end
  if #slides == 0 then
    return nil, "no slides found (is this a valid .pptx?)"
  end

  local lines, ln = {}, 0
  for i, member in ipairs(slides) do
    ln = ln + 1
    lines[ln] = ("## Slide %d"):format(i)
    ln = ln + 1
    lines[ln] = ""
    local slide_lines = paragraphs_text(unzip_read(path, member) or "")
    for j = 1, #slide_lines do
      ln = ln + 1
      lines[ln] = slide_lines[j]
    end
    ln = ln + 1
    lines[ln] = ""
  end
  return squeeze_blank_lines(lines, ln)
end

local function column_index(s, first, last)
  local n = 0
  for i = first, last do
    local b = byte(s, i)
    if b >= 65 and b <= 90 then
      n = n * 26 + (b - 64)
    else
      break
    end
  end
  return n > 0 and n or nil
end

local strings_buf = table_new(8, 0)

local function strings_in(xml, first, last)
  if not first then
    first, last = 1, #xml
  end
  local rph = find(xml, "<rPh", first, true)
  if rph and rph <= last then
    xml = sub(xml, first, last):gsub("<rPh.-</rPh>", "")
    first, last = 1, #xml
  end
  local n = 0
  local pos = find(xml, "<t", first, true)
  while pos and pos <= last do
    local after = byte(xml, pos + 2)
    if after == 62 or after == 32 or after == 9 or after == 10 or after == 13 then
      local gt = find(xml, ">", pos + 2, true)
      if not gt or gt > last then
        break
      end
      if byte(xml, gt - 1) ~= 47 then
        local close = find(xml, "</t>", gt + 1, true)
        if not close or close > last then
          break
        end
        if close > gt + 1 then
          n = append_unescaped(xml, gt + 1, close - 1, strings_buf, n)
        end
        pos = find(xml, "<t", close + 4, true)
      else
        pos = find(xml, "<t", gt + 1, true)
      end
    else
      pos = find(xml, "<t", pos + 2, true)
    end
  end
  if n == 0 then
    return ""
  elseif n == 1 then
    return strings_buf[1]
  end
  return concat(strings_buf, "", 1, n)
end

local function display_width(s)
  local len = #s
  for i = 1, len do
    local b = byte(s, i)
    if b < 32 or b >= 127 then
      return vim.fn.strdisplaywidth(s)
    end
  end
  return len
end

local function render_grid(grid, max_col)
  local widths = table_new(max_col, 0)
  for c = 1, max_col do
    widths[c] = 0
  end
  local row_widths = table_new(#grid, 0)
  for r = 1, #grid do
    local cells = grid[r]
    if not cells.gap then
      local rw = table_new(max_col, 0)
      for c = 1, max_col do
        local v = cells[c]
        local w = v and display_width(v) or 0
        rw[c] = w
        if w > widths[c] then
          widths[c] = min(w, 40)
        end
      end
      row_widths[r] = rw
    end
  end
  local lines = table_new(#grid, 0)
  local out = table_new(max_col, 0)
  for r = 1, #grid do
    local cells = grid[r]
    if cells.gap then
      lines[r] = ""
    else
      local rw = row_widths[r]
      for c = 1, max_col do
        local v = cells[c] or ""
        local pad = widths[c] - rw[c]
        out[c] = pad > 0 and (v .. rep(" ", pad)) or v
      end
      lines[r] = concat(out, " │ ", 1, max_col)
    end
  end
  return lines
end

--- Reads every sheet as { name, rows = { [row] = { [col] = value } }, max_row, max_col }.
--- With `opts.formulas`, cells holding a formula read as "=FORMULA" instead of its result.
function M.xlsx_sheets(path, opts)
  opts = opts or {}
  local want_formulas = opts.formulas
  local shared, sn = {}, 0
  local sst = unzip_read(path, "xl/sharedStrings.xml")
  if sst then
    local pos = find(sst, "<si>", 1, true)
    while pos do
      local close = find(sst, "</si>", pos + 4, true)
      if not close then
        break
      end
      sn = sn + 1
      shared[sn] = strings_in(sst, pos + 4, close - 1)
      pos = find(sst, "<si>", close + 5, true)
    end
  end

  local sheets = {}
  local rels = relationships(path, "xl/_rels/workbook.xml.rels", "xl/")
  for tag in (unzip_read(path, "xl/workbook.xml") or ""):gmatch("<sheet%s[^>]*>") do
    local rid = tag:match('%s[%w]+:id="([^"]*)"')
    if rid and rels[rid] then
      sheets[#sheets + 1] = { name = M.unescape(attr(tag, "name") or rid), member = rels[rid] }
    end
  end
  if #sheets == 0 then
    return nil, "no worksheets found (is this a valid .xlsx?)"
  end

  for _, sheet in ipairs(sheets) do
    local xml = unzip_read(path, sheet.member) or ""
    local rows, max_row, max_col = {}, 0, 0
    local sd_open = find(xml, "<sheetData", 1, true)
    local sd_start = sd_open and find(xml, ">", sd_open + 10, true)
    local sd_end = sd_start and find(xml, "</sheetData>", sd_start + 1, true)
    if sd_start and sd_end then
      local rpos = find(xml, "<row", sd_start + 1, true)
      while rpos and rpos < sd_end do
        local rb = byte(xml, rpos + 4)
        if rb == 62 or rb == 32 or rb == 9 or rb == 10 or rb == 13 or rb == 47 then
          local rgt = find(xml, ">", rpos + 4, true)
          if not rgt or rgt >= sd_end then
            break
          end
          if byte(xml, rgt - 1) == 47 then
            rpos = find(xml, "<row", rgt + 1, true)
          else
            local rend = find(xml, "</row>", rgt + 1, true)
            if not rend or rend > sd_end then
              break
            end
            local r_attr = attr_in(xml, rpos + 4, rgt - 1, 'r="')
            local r = (r_attr and tonumber(r_attr)) or (max_row + 1)
            local cells, next_col = {}, 1
            local cpos = find(xml, "<c", rgt + 1, true)
            while cpos and cpos < rend do
              local cb = byte(xml, cpos + 2)
              if cb == 32 or cb == 9 or cb == 10 or cb == 13 or cb == 62 then
                local cgt = cb == 62 and (cpos + 2) or find(xml, ">", cpos + 3, true)
                if not cgt or cgt >= rend then
                  break
                end
                if byte(xml, cgt - 1) == 47 then
                  cpos = find(xml, "<c", cgt + 1, true)
                else
                  local cend = find(xml, "</c>", cgt + 1, true)
                  if not cend or cend > rend then
                    break
                  end
                  local ref_attr = attr_in(xml, cpos + 2, cgt - 1, 'r="')
                  local col = (ref_attr and column_index(ref_attr, 1, #ref_attr)) or next_col
                  local kind = attr_in(xml, cpos + 2, cgt - 1, 't="')

                  local value
                  -- Shared formulas (<f t="shared" si="0"/>) have no text of their own; those keep their result.
                  if want_formulas then
                    local fpos = find(xml, "<f", cgt + 1, true)
                    if fpos and fpos < cend then
                      local fb = byte(xml, fpos + 2)
                      if fb == 62 or fb == 32 or fb == 9 or fb == 10 or fb == 13 then
                        local fgt = find(xml, ">", fpos + 2, true)
                        if fgt and fgt < cend and byte(xml, fgt - 1) ~= 47 then
                          local fend = find(xml, "</f>", fgt + 1, true)
                          if fend and fend <= cend and fend > fgt + 1 then
                            value = "=" .. M.unescape(sub(xml, fgt + 1, fend - 1))
                          end
                        end
                      end
                    end
                  end

                  if not value then
                    if kind == "inlineStr" then
                      value = strings_in(xml, cgt + 1, cend - 1)
                    else
                      local vpos = find(xml, "<v>", cgt + 1, true)
                      local v
                      if vpos and vpos < cend then
                        local vend = find(xml, "</v>", vpos + 3, true)
                        if vend and vend <= cend then
                          v = sub(xml, vpos + 3, vend - 1)
                        end
                      end
                      if kind == "s" then
                        value = shared[(tonumber(v or "") or -1) + 1]
                      elseif kind == "b" then
                        value = v == "1" and "TRUE" or "FALSE"
                      else
                        value = v and M.unescape(v)
                      end
                    end
                  end

                  if value and value ~= "" then
                    cells[col] = value
                    if col > max_col then
                      max_col = col
                    end
                  end
                  next_col = col + 1
                  cpos = find(xml, "<c", cend + 4, true)
                end
              else
                cpos = find(xml, "<c", cpos + 2, true)
              end
            end
            if next(cells) then
              rows[r] = cells
              if r > max_row then
                max_row = r
              end
            end
            rpos = find(xml, "<row", rend + 6, true)
          end
        else
          rpos = find(xml, "<row", rpos + 4, true)
        end
      end
    end
    sheet.rows, sheet.max_row, sheet.max_col = rows, max_row, max_col
  end
  return sheets
end

function M.xlsx(path)
  local sheets, err = M.xlsx_sheets(path)
  if not sheets then
    return nil, err
  end
  local lines, ln = {}, 0
  for _, sheet in ipairs(sheets) do
    ln = ln + 1
    lines[ln] = "## " .. sheet.name
    ln = ln + 1
    lines[ln] = ""
    local numbers = vim.tbl_keys(sheet.rows)
    table.sort(numbers)
    local grid, gn, last = table_new(#numbers, 0), 0, nil
    for _, r in ipairs(numbers) do
      if last and r > last + 1 then
        gn = gn + 1
        grid[gn] = { gap = true }
      end
      last = r
      local cells = {}
      for c, v in pairs(sheet.rows[r]) do
        if find(v, "\n", 1, true) then
          cells[c] = v:gsub("\r?\n", " ↵ ")
        else
          cells[c] = v
        end
      end
      gn = gn + 1
      grid[gn] = cells
    end
    if sheet.max_col == 0 then
      ln = ln + 1
      lines[ln] = "(empty sheet)"
    else
      local rendered = render_grid(grid, sheet.max_col)
      for i = 1, #rendered do
        ln = ln + 1
        lines[ln] = rendered[i]
      end
    end
    ln = ln + 1
    lines[ln] = ""
  end
  return concat(lines, "\n", 1, ln)
end

local xml_escapes = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" }

local function xml_escape(s)
  if find(s, "[%z\1-\8\11\12\14-\31]") then
    s = s:gsub("[%z\1-\8\11\12\14-\31]", "")
  end
  if not find(s, '[&<>"]') then
    return s
  end
  return (s:gsub('[&<>"]', xml_escapes))
end

local col_letters_cache = {}
local function column_letters(n)
  local cached = col_letters_cache[n]
  if cached then
    return cached
  end
  local s, k = "", n
  while k > 0 do
    local r = (k - 1) % 26
    s = char(65 + r) .. s
    k = floor((k - 1) / 26)
  end
  col_letters_cache[n] = s
  return s
end

--- Whether a cell value is written as a number. Leading zeros (postcodes, phone numbers,
--- IDs) stay text so they aren't lost, and so do whole numbers longer than the 15 digits
--- a spreadsheet keeps (order and tracking numbers), which would lose their last digits.
function M.is_number(v)
  local len = #v
  if len == 0 then
    return false
  end
  local i = 1
  if byte(v, i) == 45 then -- '-'
    i = 2
    if i > len then
      return false
    end
  end
  local digit_start = i
  local int_digits = 0
  while i <= len do
    local b = byte(v, i)
    if b >= 48 and b <= 57 then
      int_digits = int_digits + 1
      i = i + 1
    else
      break
    end
  end
  if int_digits >= 2 and byte(v, digit_start) == 48 then
    return false
  end
  local has_dot = false
  if i <= len and byte(v, i) == 46 then -- '.'
    has_dot = true
    i = i + 1
    local frac_digits = 0
    while i <= len do
      local b = byte(v, i)
      if b >= 48 and b <= 57 then
        frac_digits = frac_digits + 1
        i = i + 1
      else
        break
      end
    end
    if frac_digits == 0 then
      return false
    end
  elseif int_digits == 0 then
    return false
  end
  local has_exp = false
  if i <= len then
    local b = byte(v, i)
    if b == 101 or b == 69 then -- 'e' or 'E'
      has_exp = true
      i = i + 1
      if i <= len then
        local sb = byte(v, i)
        if sb == 43 or sb == 45 then -- '+' or '-'
          i = i + 1
        end
      end
      local exp_digits = 0
      while i <= len do
        local eb = byte(v, i)
        if eb >= 48 and eb <= 57 then
          exp_digits = exp_digits + 1
          i = i + 1
        else
          break
        end
      end
      if exp_digits == 0 or i <= len then
        return false
      end
    else
      return false
    end
  end
  if not has_dot and not has_exp and int_digits > 15 then
    return false
  end
  return true
end

--- Writes a minimal .xlsx with the given sheets ({ name, rows = { { values... } } }).
--- Numbers and TRUE/FALSE become typed cells; everything else is text.
function M.write_xlsx(out, sheets)
  -- zip runs in the temporary folder, which a relative path would point into.
  out = vim.fn.fnamemodify(out, ":p")
  local dir = vim.fn.tempname()
  local ok, res, err = pcall(function()
    local function write(name, content)
      local file = dir .. "/" .. name
      vim.fn.mkdir(vim.fn.fnamemodify(file, ":h"), "p")
      local fd = assert(io.open(file, "wb"))
      fd:write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n', content)
      fd:close()
    end

    local ns = 'xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"'
    local rel_ns = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    local overrides, entries, rels = {}, {}, {}
    local cells = table_new(16, 0)
    for i, sheet in ipairs(sheets) do
      local rows, rn = table_new(#sheet.rows, 0), 0
      for r, values in ipairs(sheet.rows) do
        local cn = 0
        for c, v in ipairs(values) do
          if v ~= "" then
            local ref = column_letters(c) .. r
            cn = cn + 1
            if #v > 1 and byte(v, 1) == 61 then -- '='
              cells[cn] = '<c r="' .. ref .. '"><f>' .. xml_escape(sub(v, 2)) .. "</f></c>"
            elseif M.is_number(v) then
              cells[cn] = '<c r="' .. ref .. '"><v>' .. v .. "</v></c>"
            elseif v == "TRUE" then
              cells[cn] = '<c r="' .. ref .. '" t="b"><v>1</v></c>'
            elseif v == "FALSE" then
              cells[cn] = '<c r="' .. ref .. '" t="b"><v>0</v></c>'
            else
              cells[cn] = '<c r="' .. ref .. '" t="inlineStr"><is><t xml:space="preserve">' .. xml_escape(v) .. "</t></is></c>"
            end
          end
        end
        if cn > 0 then
          rn = rn + 1
          rows[rn] = '<row r="' .. r .. '">' .. concat(cells, "", 1, cn) .. "</row>"
        end
      end
      write(("xl/worksheets/sheet%d.xml"):format(i), "<worksheet " .. ns .. "><sheetData>" .. concat(rows, "", 1, rn) .. "</sheetData></worksheet>")
      overrides[#overrides + 1] = ('<Override PartName="/xl/worksheets/sheet%d.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'):format(i)
      entries[#entries + 1] = ('<sheet name="%s" sheetId="%d" r:id="rId%d"/>'):format(xml_escape(sheet.name), i, i)
      rels[#rels + 1] = ('<Relationship Id="rId%d" Type="%s/worksheet" Target="worksheets/sheet%d.xml"/>'):format(i, rel_ns, i)
    end
    rels[#rels + 1] = ('<Relationship Id="rId%d" Type="%s/styles" Target="styles.xml"/>'):format(#sheets + 1, rel_ns)

    write("[Content_Types].xml", concat({
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">',
      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>',
      '<Default Extension="xml" ContentType="application/xml"/>',
      '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>',
      '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>',
      concat(overrides),
      "</Types>",
    }))
    write("_rels/.rels", ('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="%s/officeDocument" Target="xl/workbook.xml"/></Relationships>'):format(rel_ns))
    -- Formulas are written without cached results, so ask the app to calculate on open.
    write("xl/workbook.xml", ('<workbook %s xmlns:r="%s"><sheets>%s</sheets><calcPr fullCalcOnLoad="1"/></workbook>'):format(ns, rel_ns, concat(entries)))
    write("xl/_rels/workbook.xml.rels", ('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">%s</Relationships>'):format(concat(rels)))
    write("xl/styles.xml", ("<styleSheet %s><fonts count=\"1\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts><fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills><borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs><cellXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/></cellXfs></styleSheet>"):format(ns))

    local tmp = dir .. "/out.xlsx"
    local r = vim.system({ "zip", "-q", "-X", "-r", tmp, "[Content_Types].xml", "_rels", "xl" }, { cwd = dir, timeout = 30000 }):wait()
    if r.code ~= 0 or (r.signal or 0) ~= 0 then
      return nil, "zip failed: " .. (r.stderr or "")
    end
    local moved, merr = vim.uv.fs_rename(tmp, out)
    if not moved then
      local copied, cerr = vim.uv.fs_copyfile(tmp, out)
      if not copied then
        return nil, "could not write " .. out .. ": " .. tostring(cerr or merr)
      end
    end
    return true
  end)
  vim.fn.delete(dir, "rf")
  if not ok then
    return nil, tostring(res)
  end
  return res, err
end

return M
