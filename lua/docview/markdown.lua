-- Reads the Markdown converters write and lays it out as plain text: wrapped to a width, with
-- box-drawn tables and the markup gone. Nothing here touches a buffer; docview.style shows
-- the result, and uses the same parsing to hide markup in the Markdown being edited.
--
-- A laid-out row is a list of segments, `{ text, hl = { groups }, url = "…" }`, plus `src`,
-- the number of the line it comes from.
local M = {}

local ok_tnew, tnew = pcall(require, "table.new")
if not ok_tnew then
  tnew = function()
    return {}
  end
end

local byte, sub, find, gsub, match, rep = string.byte, string.sub, string.find, string.gsub, string.match, string.rep
local concat = table.concat
local min, max, floor = math.min, math.max, math.floor

local BORDER = "DocviewBorder"
local BORDER_HL = { BORDER }
local CODE_BLOCK_HL = { "@markup.raw.block.markdown" }
local HEADING_HL = {
  "@markup.heading.1.markdown",
  "@markup.heading.2.markdown",
  "@markup.heading.3.markdown",
  "@markup.heading.4.markdown",
  "@markup.heading.5.markdown",
  "@markup.heading.6.markdown",
}
local BULLETS = { "•", "◦", "▪" }
local QUOTE_BAR = { "▌ ", hl = BORDER_HL }
local SEG_LEFT_BORDER = { "│ ", hl = BORDER_HL }
local SEG_MID_BORDER = { " │ ", hl = BORDER_HL }
local SEG_RIGHT_BORDER = { " │", hl = BORDER_HL }
local EMPTY_SEG = { "" }
local RULE_TOP = { "╭", "─", "┬", "╮" }
local RULE_MID = { "├", "─", "┼", "┤" }
local RULE_HEAD_TALL = { "╞", "═", "╪", "╡" }
local RULE_BOT = { "╰", "─", "┴", "╯" }

local space_cache, dash_cache, dbl_cache, heavy_cache = { [0] = "" }, { [0] = "" }, { [0] = "" }, { [0] = "" }
local space_seg_cache = { [0] = EMPTY_SEG }
local function rep_cached(cache, ch, n)
  if n <= 0 then
    return ""
  end
  local s = cache[n]
  if s ~= nil then
    return s
  end
  s = rep(ch, n)
  if n <= 256 then
    cache[n] = s
  end
  return s
end

local function rep_space(n)
  return rep_cached(space_cache, " ", n)
end

local function space_seg(n)
  if n <= 0 then
    return EMPTY_SEG
  end
  local seg = space_seg_cache[n]
  if seg ~= nil then
    return seg
  end
  seg = { rep_space(n) }
  if n <= 256 then
    space_seg_cache[n] = seg
  end
  return seg
end

local function rep_rule(ch, n)
  if ch == "─" then
    return rep_cached(dash_cache, "─", n)
  elseif ch == "═" then
    return rep_cached(dbl_cache, "═", n)
  elseif ch == "━" then
    return rep_cached(heavy_cache, "━", n)
  end
  return rep(ch, n)
end

-- Bytes at which M.inline has something to do; a string without them is plain text.
-- Dense lookup table (FFI uint8_t[256] under LuaJIT, dense Lua array fallback) avoids
-- hash-table probes on every byte scanned.
local ok_ffi, ffi = pcall(require, "ffi")
local SPECIAL_OLD, SPECIAL_NEW
if ok_ffi then
  SPECIAL_OLD = ffi.new("uint8_t[256]")
  SPECIAL_NEW = ffi.new("uint8_t[256]")
  for _, b in ipairs({ 92, 96, 42, 95, 126, 91, 33, 60, 38, 10, 36 }) do
    SPECIAL_OLD[b] = 1
    SPECIAL_NEW[b] = 1
  end
  SPECIAL_NEW[35] = 1 -- #
else
  SPECIAL_OLD, SPECIAL_NEW = {}, {}
  for i = 0, 255 do
    SPECIAL_OLD[i] = 0
    SPECIAL_NEW[i] = 0
  end
  for _, b in ipairs({ 92, 96, 42, 95, 126, 91, 33, 60, 38, 10, 36 }) do
    SPECIAL_OLD[b] = 1
    SPECIAL_NEW[b] = 1
  end
  SPECIAL_NEW[35] = 1 -- #
end

local function special_for(opts)
  return (opts and opts.obsidian) and SPECIAL_NEW or SPECIAL_OLD
end

local function space_byte(b)
  return b == 32 or (b >= 9 and b <= 13)
end

local function punct_byte(b)
  return (b >= 33 and b <= 47) or (b >= 58 and b <= 64) or (b >= 91 and b <= 96) or (b >= 123 and b <= 126)
end

local function has_inline(s, opts)
  local special = special_for(opts)
  for i = 1, #s do
    if special[byte(s, i)] ~= 0 then
      return true
    end
  end
  return false
end

-- The first byte that isn't a space or tab, or nil for an empty line. Cheap guards use
-- this instead of running a Lua pattern on every line of a document.
local function first_byte(line)
  local i, n = 1, #line
  while i <= n do
    local b = byte(line, i)
    if b ~= 32 and b ~= 9 then
      return b
    end
    i = i + 1
  end
end

-- Pure-byte trim for ASCII whitespace (same semantics as vim.trim on ASCII).
local function trim_ws(s)
  local n = #s
  local a = 1
  while a <= n and space_byte(byte(s, a)) do
    a = a + 1
  end
  local b = n
  while b >= a and space_byte(byte(s, b)) do
    b = b - 1
  end
  if a == 1 and b == n then
    return s
  end
  return sub(s, a, b)
end

local function has_scheme(url)
  local n = #url
  if n < 3 then
    return false
  end
  local b = byte(url, 1)
  if not ((b >= 65 and b <= 90) or (b >= 97 and b <= 122)) then
    return false
  end
  for i = 2, n do
    local c = byte(url, i)
    if c == 58 then -- :
      return i > 2
    end
    if not ((c >= 65 and c <= 90) or (c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 43 or c == 45 or c == 46) then
      return false
    end
  end
  return false
end

-- Most tokens have no highlight of their own, or a single common highlight group.
-- Share read-only highlight lists and copy-on-write before appending a second group.
local EMPTY_HL = {}
local HL_INLINE_CODE = { "@markup.raw.markdown_inline", "DocviewInlineCode" }
local HL_SINGLE = {
  ["@markup.strong"] = { "@markup.strong" },
  ["@markup.italic"] = { "@markup.italic" },
  ["@markup.strikethrough"] = { "@markup.strikethrough" },
  ["@markup.link"] = { "@markup.link" },
  ["@markup.link.label"] = { "@markup.link.label" },
  ["@markup.link.url"] = { "@markup.link.url" },
  ["@markup.list.markdown"] = { "@markup.list.markdown" },
  ["DocviewWikiLink"] = { "DocviewWikiLink" },
  ["DocviewTag"] = { "DocviewTag" },
  ["@markup.heading.1.markdown"] = { "@markup.heading.1.markdown" },
  ["@markup.heading.2.markdown"] = { "@markup.heading.2.markdown" },
  ["@markup.heading.3.markdown"] = { "@markup.heading.3.markdown" },
  ["@markup.heading.4.markdown"] = { "@markup.heading.4.markdown" },
  ["@markup.heading.5.markdown"] = { "@markup.heading.5.markdown" },
  ["@markup.heading.6.markdown"] = { "@markup.heading.6.markdown" },
}
local HL_HEADING_BOLD = {
  { "@markup.heading.1.markdown", "DocviewHeadingBold" },
  { "@markup.heading.2.markdown", "DocviewHeadingBold" },
}
local HL_SHARED = {
  [EMPTY_HL] = true,
  [HL_INLINE_CODE] = true,
  [HL_HEADING_BOLD[1]] = true,
  [HL_HEADING_BOLD[2]] = true,
}
for _, t in pairs(HL_SINGLE) do
  HL_SHARED[t] = true
end

local function add_hl(tok, hl)
  local list = tok.hl
  if list == EMPTY_HL or not list then
    tok.hl = HL_SINGLE[hl] or { hl }
  elseif HL_SHARED[list] then
    local n = #list
    local copy = {}
    for i = 1, n do
      copy[i] = list[i]
    end
    copy[n + 1] = hl
    tok.hl = copy
  else
    list[#list + 1] = hl
  end
end

local width_cache, width_cached = {}, 0

local function has_wide_or_tab(s)
  for i = 1, #s do
    local b = byte(s, i)
    if b >= 128 or b == 9 then
      return true
    end
  end
  return false
end

local function width(s)
  if find(s, "\t", 1, true) then
    return vim.fn.strdisplaywidth(s)
  end
  local w = width_cache[s]
  if w ~= nil then
    return w
  end
  w = has_wide_or_tab(s) and vim.fn.strdisplaywidth(s) or #s
  if #s <= 32 then
    if width_cached >= 8192 then
      width_cache, width_cached = {}, 0
    end
    width_cache[s], width_cached = w, width_cached + 1
  end
  return w
end
M.width = width

-- Inline markup --------------------------------------------------------------------------

local entities = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = "\194\160" }

local function entity(src, pos)
  local n = #src
  local b1 = byte(src, pos + 1)
  if not b1 then
    return
  end
  if b1 == 35 then -- #
    local b2 = byte(src, pos + 2)
    if not b2 then
      return
    end
    if b2 == 120 or b2 == 88 then -- x / X
      local j, code = pos + 3, 0
      while j <= n do
        local c = byte(src, j)
        local d
        if c >= 48 and c <= 57 then
          d = c - 48
        elseif c >= 65 and c <= 70 then
          d = c - 55
        elseif c >= 97 and c <= 102 then
          d = c - 87
        else
          break
        end
        if code < 0x110000 then
          code = code * 16 + d
        end
        j = j + 1
      end
      if j > pos + 3 and byte(src, j) == 59 and code > 31 and code < 0x110000 then
        return vim.fn.nr2char(code, 1), j
      end
    else
      local j, code = pos + 2, 0
      while j <= n do
        local c = byte(src, j)
        if c >= 48 and c <= 57 then
          if code < 0x110000 then
            code = code * 10 + (c - 48)
          end
          j = j + 1
        else
          break
        end
      end
      if j > pos + 2 and byte(src, j) == 59 and code > 31 and code < 0x110000 then
        return vim.fn.nr2char(code, 1), j
      end
    end
    return
  end
  -- Named entity: longest key in `entities` is 4 bytes.
  local j = pos + 1
  local limit = min(n, pos + 5)
  while j <= limit do
    local c = byte(src, j)
    if (c >= 97 and c <= 122) or (c >= 65 and c <= 90) or (c >= 48 and c <= 57) then
      j = j + 1
    else
      break
    end
  end
  if j > pos + 1 and byte(src, j) == 59 then
    local val = entities[sub(src, pos + 1, j - 1)]
    if val then
      return val, j
    end
  end
end

-- End of the code span starting at `pos`, and how many backticks mark it.
local function code_span(src, pos)
  local n = #src
  local ticks = 1
  while pos + ticks <= n and byte(src, pos + ticks) == 96 do
    ticks = ticks + 1
  end
  local from = pos + ticks
  while true do
    local s = find(src, "`", from, true)
    if not s then
      return nil, ticks
    end
    local e = s
    while e < n and byte(src, e + 1) == 96 do
      e = e + 1
    end
    if e - s + 1 == ticks then
      return e, ticks
    end
    from = e + 1
  end
end

-- HTML that READMEs use for layout and that Markdown has no markup for. Other things between
-- < and > are text.
local html_tags = {}
for name in ("a abbr b blockquote br center code dd del details div dl dt em font h1 h2 h3 h4 h5 h6 hr i img ins kbd li "
  .. "ol p picture pre q s samp small source span strong sub summary sup table tbody td tfoot th thead tr tt u ul var video"):gmatch("%S+") do
  html_tags[name] = true
end
local html_styles = {
  b = "@markup.strong", strong = "@markup.strong", summary = "@markup.strong",
  i = "@markup.italic", em = "@markup.italic",
  s = "@markup.strikethrough", del = "@markup.strikethrough",
  code = "DocviewInlineCode", kbd = "DocviewInlineCode", samp = "DocviewInlineCode",
}

-- The bracket closing the one at `pos`.
local function closing(src, pos, open_b, close_b)
  local depth, i, n = 0, pos, #src
  while i <= n do
    local c = byte(src, i)
    if c == 92 then -- \
      i = i + 1
    elseif c == 96 then -- `
      local e, ticks = code_span(src, i)
      i = e or (i + ticks - 1)
    elseif open_b == 40 and (c == 34 or c == 39) and i > 1 and space_byte(byte(src, i - 1)) then
      -- A link title, which may hold the parenthesis that ends the link.
      local j = i + 1
      while j <= n do
        local d = byte(src, j)
        if d == 92 then
          j = j + 2
        elseif d == c then
          break
        else
          j = j + 1
        end
      end
      i = j
    elseif c == open_b then
      depth = depth + 1
    elseif c == close_b then
      depth = depth - 1
      if depth == 0 then
        return i
      end
    end
    i = i + 1
  end
end

--- Splits the inline Markdown `src` into tokens `{ s, e, text, hl, url }`: the bytes s–e of
--- `src` show as `text`, which is "" for markup.
--- `opts.edit`: the tokens are for hiding markup in the source, so nothing is added to it.
--- `opts.treesitter`: also hide what Neovim's treesitter queries hide in any case.
--- `opts.reflow`: a line break in the source is just a space.
--- `opts.html`: tags of HTML are markup too.
--- A token's `label` is to be shown where its markup would leave nothing to see (pictures).
local function tag_boundary(b)
  return b and ((b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
    or b == 95 or b == 45 or b == 47 or b >= 128)
end

-- The next byte after a character that may be in a tag, and whether it is a letter (an
-- ASCII letter or any non-ASCII character). Unicode is allowed except spaces and punctuation
-- that terminate a tag.
local function tag_char(s, i)
  local b = s:byte(i)
  if not b then
    return
  end
  if b < 128 then
    if (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
      or b == 95 or b == 45 or b == 47 then
      return i + 1, (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
    end
    return
  end
  if b < 0xC2 or b > 0xF4 then
    return
  end
  local len = b < 0xE0 and 2 or (b < 0xF0 and 3 or 4)
  if i + len - 1 > #s then
    return
  end
  local cp = b < 0xE0 and (b % 32) or (b < 0xF0 and (b % 16) or (b % 8))
  for k = 1, len - 1 do
    cp = cp * 64 + (s:byte(i + k) % 64)
  end
  if cp == 0xA0 or cp == 0x3000 or (cp >= 0x2000 and cp < 0x2070) then
    return
  end
  return i + len, true
end


--- End of an Obsidian #tag at `pos`, or nil when this # is not one.
local function tag_end(src, pos)
  local before = pos > 1 and src:byte(pos - 1)
  if tag_boundary(before) or before == 123 then
    return
  end
  local i, letter, digit, separator = pos + 1, false, false, false
  local first = src:byte(i)
  while true do
    local b = src:byte(i)
    local nxt, is_letter = tag_char(src, i)
    if not nxt then
      break
    end
    letter = letter or is_letter
    digit = digit or (b >= 48 and b <= 57)
    separator = separator or b == 45 or b == 95 or b == 47
    i = nxt
  end
  local first_digit = first and first >= 48 and first <= 57
  if not letter and not (digit and separator and first_digit) then
    return
  end
  local j = pos - 1
  while j >= 1 and src:byte(j) ~= 62 and src:byte(j) ~= 10 do
    if src:byte(j) == 60 then
      local n = src:byte(j + 1)
      if n == 47 then
        n = src:byte(j + 2)
      end
      if n == 33 or (n and ((n >= 65 and n <= 90) or (n >= 97 and n <= 122))) then
        return
      end
    end
    j = j - 1
  end
  local from = j + 1
  while from < pos and (src:byte(from) == 32 or src:byte(from) == 9) do
    from = from + 1
  end
  if src:sub(from, pos - 1):find("://", 1, true) then
    return
  end
  return i - 1
end

local DELIM_CHAR = { [42] = "*", [95] = "_", [126] = "~" }

local function inline_push(toks, src, opts, s, e, text, hl, url)
  if e >= s then
    local t = text or sub(src, s, e)
    local list = hl or EMPTY_HL
    local pool = opts.__pool
    local tok
    if url == nil then
      if pool and pool.n > 0 then
        local pn = pool.n
        tok = pool[pn]
        pool[pn], pool.n = nil, pn - 1
        tok.s, tok.e, tok.text, tok.hl = s, e, t, list
      else
        tok = { s = s, e = e, text = t, hl = list }
      end
    else
      tok = { s = s, e = e, text = t, hl = list, url = url }
    end
    toks[#toks + 1] = tok
  end
end

-- The tokens of `src:sub(s, e)`, within a link.
local function inline_nested(toks, src, opts, s, e, hl, url)
  if s > e then
    return
  end
  local text = sub(src, s, e)
  if not has_inline(text, opts) then
    toks[#toks + 1] = { s = s, e = e, text = text, hl = hl and (HL_SINGLE[hl] or { hl }) or EMPTY_HL, url = url }
    return
  end
  local inner = M.inline(text, opts)
  for i = 1, #inner do
    local tok = inner[i]
    tok.s, tok.e, tok.url = tok.s + s - 1, tok.e + s - 1, url or tok.url
    if hl then
      add_hl(tok, hl)
    end
    toks[#toks + 1] = tok
  end
end

local function inline_wiki_link(toks, src, opts, pos, embed)
  local from = pos + (embed and 3 or 2)
  local close = find(src, "]]", from, true)
  if not close then
    return
  end
  local inner = sub(src, from, close - 1)
  if opts.edit then
    -- Keep the source text that is shown; only the brackets (and a target before an
    -- alias) are hidden, so conceal never has to stand in for several characters.
    if embed then
      inline_push(toks, src, opts, pos, from - 1, "")
      local name = match(inner, "^([^|]*)")
      inline_push(toks, src, opts, from, from + #name - 1, nil, HL_SINGLE["DocviewWikiLink"])
      if from + #name <= close - 1 then
        inline_push(toks, src, opts, from + #name, close - 1, "")
      end
    else
      local bar = find(inner, "|", 1, true)
      if bar then
        inline_push(toks, src, opts, pos, from + bar - 1, "")
        inline_push(toks, src, opts, from + bar, close - 1, nil, HL_SINGLE["DocviewWikiLink"])
      else
        inline_push(toks, src, opts, pos, from - 1, "")
        inline_push(toks, src, opts, from, close - 1, nil, HL_SINGLE["DocviewWikiLink"])
      end
    end
    inline_push(toks, src, opts, close, close + 1, "")
    return close + 1
  end
  local display
  if embed then
    display = match(inner, "^([^|#]*)")
  else
    local target, alias = match(inner, "^(.-)|(.*)$")
    target = target or inner
    if alias == "" then
      alias = nil
    end
    if byte(target, 1) == 35 then
      display = sub(target, 2)
    else
      display = alias or gsub(target, "#", " > ")
    end
  end
  inline_push(toks, src, opts, pos, pos + (embed and 2 or 1), "")
  inline_push(toks, src, opts, from, close - 1, display, HL_SINGLE["DocviewWikiLink"])
  inline_push(toks, src, opts, close, close + 1, "")
  return close + 1
end

-- `[text](url "title")` or `![alt](url)` with its bracket at `open`; returns its end.
local function inline_link(toks, src, opts, pos, open)
  local close = closing(src, open, 91, 93)
  if not close then
    return
  end
  local image = open > pos
  if byte(src, close + 1) == 40 then -- (
    local last = closing(src, close + 1, 40, 41)
    if last then
      local dest = trim_ws(sub(src, close + 2, last - 1))
      local url
      if byte(dest, 1) == 60 then
        url = match(dest, "^<(.-)>")
      end
      if not url then
        local dn, u = #dest, 1
        while u <= dn and not space_byte(byte(dest, u)) do
          u = u + 1
        end
        url = u > dn and dest or sub(dest, 1, u - 1)
      end
      -- Pandoc's attributes (the size of an image) right after it.
      local attrs = opts.edit and byte(src, last + 1) == 123 and match(src, "^%b{}", last + 1)
      last = last + (attrs and #attrs or 0)
      local tags = opts.obsidian
      opts.obsidian = false
      if image and not opts.edit then
        inline_push(toks, src, opts, pos, open, close > open + 1 and "[image: " or "[image", HL_SINGLE["@markup.link"])
        inline_nested(toks, src, opts, open + 1, close - 1, "@markup.link")
        inline_push(toks, src, opts, close, last, "]", HL_SINGLE["@markup.link"])
      else
        inline_push(toks, src, opts, pos, open, "")
        inline_nested(toks, src, opts, open + 1, close - 1, "@markup.link.label", not image and url or nil)
        inline_push(toks, src, opts, close, last, "")
        if image and close == open + 1 then
          toks[#toks].label = "[image]"
        end
      end
      opts.obsidian = tags
      return last
    end
  end
  if not image and byte(src, open + 1) == 94 then -- ^
    local note = match(src, "^%^([^%]%s]+)%]", open + 1)
    if note then
      inline_push(toks, src, opts, open, open + 1, opts.edit and "" or "[", HL_SINGLE["@markup.link"])
      -- In the source only the brackets go: ^1 still tells it from a number.
      if opts.edit then
        toks[#toks].e = open
        inline_push(toks, src, opts, open + 1, open + 1, "^")
      end
      inline_push(toks, src, opts, open + 2, close - 1, nil, HL_SINGLE["@markup.link"])
      inline_push(toks, src, opts, close, close, opts.edit and "" or "]", HL_SINGLE["@markup.link"])
      return close
    end
  end
  if opts.treesitter and not image then
    local has_ns = false
    for k = open + 1, close - 1 do
      if not space_byte(byte(src, k)) then
        has_ns = true
        break
      end
    end
    if has_ns then
      inline_push(toks, src, opts, open, open, "")
      inline_nested(toks, src, opts, open + 1, close - 1)
      inline_push(toks, src, opts, close, close, "")
      return close
    end
  end
end

-- Reusable stack-segmented delimiter arrays for M.inline (supports recursion via d_top).
local d_c, d_n, d_low, d_high, d_open, d_close = {}, {}, {}, {}, {}, {}
local d_top = 0

local function opener_for(base, ci, treesitter)
  local cc = d_c[ci]
  local c_open, c_n = d_open[ci], d_n[ci]
  local c_span = d_high[ci] - d_low[ci] + 1
  for oi = ci - 1, base + 1, -1 do
    if d_c[oi] == cc and d_open[oi] and d_low[oi] <= d_high[oi] then
      local o_n = d_n[oi]
      local clash = (d_close[oi] or c_open) and (o_n + c_n) % 3 == 0 and (o_n % 3 ~= 0 or c_n % 3 ~= 0)
      if cc == 126 then -- ~
        local n = d_high[oi] - d_low[oi] + 1
        clash = n ~= c_span or n > 2 or (n == 1 and not treesitter)
      end
      if not clash then
        return oi
      end
    end
  end
end

function M.inline(src, opts)
  opts = opts or {}
  local toks = {}
  local d_base = d_top
  local has_closer = false

  local pos, nsrc = 1, #src
  local src_lower
  local special = special_for(opts)
  while pos <= nsrc do
    -- Scanned by byte: Lua's pattern matcher is much slower here than this loop.
    local at = pos
    while at <= nsrc do
      if special[byte(src, at)] ~= 0 then
        break
      end
      at = at + 1
    end
    if at > pos then
      inline_push(toks, src, opts, pos, at - 1)
    end
    pos = at
    if pos > nsrc then
      break
    end
    local b = byte(src, pos)
    local done -- last byte of what was recognised here
    if b == 92 then -- \
      local nb = byte(src, pos + 1)
      if nb == 10 then
        inline_push(toks, src, opts, pos, pos + 1, "\n")
        done = pos + 1
      elseif nb and punct_byte(nb) then
        inline_push(toks, src, opts, pos, pos, "")
        inline_push(toks, src, opts, pos + 1, pos + 1)
        done = pos + 1
      end
    elseif b == 10 then -- \n
      local prev = toks[#toks]
      local hard = not opts.reflow
      if not hard and prev then
        local pt = prev.text
        local pn = #pt
        hard = pn >= 2 and byte(pt, pn) == 32 and byte(pt, pn - 1) == 32
      end
      inline_push(toks, src, opts, pos, pos, hard and "\n" or " ")
      done = pos
    elseif b == 96 then -- `
      local e, ticks = code_span(src, pos)
      if e then
        -- One space inside each end is part of the markup: `` `x` ``.
        local is, ie = pos + ticks, e - ticks
        local pad = 0
        if not opts.edit and ie > is and byte(src, is) == 32 and byte(src, ie) == 32 then
          for k = is + 1, ie - 1 do
            if not space_byte(byte(src, k)) then
              pad = 1
              break
            end
          end
        end
        inline_push(toks, src, opts, pos, pos + ticks - 1 + pad, "")
        inline_push(toks, src, opts, is + pad, ie - pad, nil, HL_INLINE_CODE)
        if opts.reflow then
          local code_tok = toks[#toks]
          if find(code_tok.text, "\n", 1, true) then
            code_tok.text = gsub(code_tok.text, "\n", " ")
          end
        end
        inline_push(toks, src, opts, e - ticks + 1 - pad, e, "")
        done = e
      else
        inline_push(toks, src, opts, pos, pos + ticks - 1)
        done = pos + ticks - 1
      end
    elseif b == 36 then -- $
      -- Math keeps its source. "$5 and $6" is none: a space comes before the second $.
      if find(src, "$", pos + 1, true) then
        local _, e = find(src, "^%$%$.-%$%$", pos)
        if not e then
          _, e = find(src, "^%$[^%s$][^$]-%$", pos)
        end
        if not e then
          _, e = find(src, "^%$[^%s$]%$", pos)
        end
        if e and not space_byte(byte(src, e - 1)) then
          local nb = byte(src, e + 1)
          if not (nb and nb >= 48 and nb <= 57) then
            inline_push(toks, src, opts, pos, e)
            done = e
          end
        end
      end
    elseif b == 60 then -- <
      -- Fast byte scan to '>' before running any patterns.
      local j = pos + 1
      local has_colon, has_at, has_ws_or_lt = false, false, false
      while j <= nsrc do
        local c = byte(src, j)
        if c == 62 then -- >
          break
        elseif c == 58 then -- :
          has_colon = true
        elseif c == 64 then -- @
          has_at = true
        elseif c == 60 or space_byte(c) then
          has_ws_or_lt = true
        end
        j = j + 1
      end
      if j <= nsrc then
        local url, mail, br
        if not has_ws_or_lt then
          if has_colon then
            url = match(src, "^<(%a[%w+.-]+:[^%s<>]*)>", pos)
          end
          if not url and has_at then
            mail = match(src, "^<([^%s<>@]+@[^%s<>]+)>", pos)
          end
        end
        if not url and not mail and not opts.edit then
          local b1, b2 = byte(src, pos + 1), byte(src, pos + 2)
          if (b1 == 98 or b1 == 66) and (b2 == 114 or b2 == 82) then
            br = match(src, "^<[bB][rR]%s*/?>", pos)
          end
        end
        if url or mail then
          done = pos + #(url or mail) + 1
          inline_push(toks, src, opts, pos, pos, "")
          inline_push(toks, src, opts, pos + 1, done - 1, nil, HL_SINGLE["@markup.link.url"], url or ("mailto:" .. mail))
          inline_push(toks, src, opts, done, done, "")
        elseif br then
          done = pos + #br - 1
          inline_push(toks, src, opts, pos, done, "\n")
        elseif opts.html then
          local tag, name = match(src, "^(</?(%a%w*)[^<>]*>)", pos)
          name = name and name:lower()
          local comment = byte(src, pos + 1) == 33 and match(src, "^<!%-%-.-%-%->", pos)
          if comment then
            done = pos + #comment - 1
            inline_push(toks, src, opts, pos, done, "")
          elseif name and html_tags[name] then
            done = pos + #tag - 1
            inline_push(toks, src, opts, pos, done, "")
            if name == "img" then
              local alt = match(tag, '%salt%s*=%s*"([^"]+)"') or match(tag, "%salt%s*=%s*'([^']+)'")
              local label = alt and ("[image: " .. alt .. "]") or "[image]"
              if opts.edit then
                toks[#toks].label = label
              else
                toks[#toks].text, toks[#toks].hl = label, HL_SINGLE["@markup.link"]
              end
            elseif html_styles[name] and byte(tag, 2) ~= 47 then
              -- What it applies to, up to its end.
              src_lower = src_lower or src:lower()
              local from, to = find(src_lower, "</" .. name .. ">", done + 1, true)
              if from then
                inline_nested(toks, src, opts, done + 1, from - 1, html_styles[name])
                inline_push(toks, src, opts, from, to, "")
                done = to
              end
            end
          end
        end
      end
    elseif b == 38 then -- &
      local text, e = entity(src, pos)
      if text then
        inline_push(toks, src, opts, pos, e, text)
        done = e
      end
    elseif b == 91 then -- [
      if (opts.obsidian or opts.wiki) and byte(src, pos + 1) == 91 then
        done = inline_wiki_link(toks, src, opts, pos, false)
      end
      if not done then
        done = inline_link(toks, src, opts, pos, pos)
      end
    elseif b == 33 then -- !
      if (opts.obsidian or opts.wiki) and byte(src, pos + 1) == 91 and byte(src, pos + 2) == 91 then
        done = inline_wiki_link(toks, src, opts, pos, true)
      elseif byte(src, pos + 1) == 91 then
        done = inline_link(toks, src, opts, pos, pos + 1)
      end
    elseif b == 35 and opts.obsidian then -- #
      local e = tag_end(src, pos)
      if e then
        inline_push(toks, src, opts, pos, pos, "")
        inline_push(toks, src, opts, pos + 1, e, "\194\160" .. sub(src, pos + 1, e) .. "\194\160", HL_SINGLE["DocviewTag"])
        done = e
      end
    elseif b == 42 or b == 95 or b == 126 then -- * _ ~
      local n = 1
      while byte(src, pos + n) == b do
        n = n + 1
      end
      local before = pos > 1 and byte(src, pos - 1) or 32
      local after = byte(src, pos + n) or 32
      local left = not space_byte(after) and (not punct_byte(after) or space_byte(before) or punct_byte(before))
      local right = not space_byte(before) and (not punct_byte(before) or space_byte(after) or punct_byte(after))
      local open, close = left, right
      if b == 95 then
        open = left and (not right or punct_byte(before))
        close = right and (not left or punct_byte(after))
      end
      d_top = d_top + 1
      -- `low` and `high` are the first and last marker still there for a closer (which
      -- takes them from the left) and an opener (which takes them from the right).
      local tlen = #toks
      d_c[d_top], d_n[d_top], d_low[d_top], d_high[d_top], d_open[d_top], d_close[d_top] =
        b, n, tlen + 1, tlen + n, open, close
      if close then
        has_closer = true
      end
      local ch = DELIM_CHAR[b]
      for i = pos, pos + n - 1 do
        inline_push(toks, src, opts, i, i, ch)
      end
      done = pos + n - 1
    end
    if not done then
      inline_push(toks, src, opts, pos, pos)
      done = pos
    end
    pos = done + 1
  end

  -- Pair up the emphasis marks, innermost first.
  if has_closer then
    local ts = opts.treesitter
    for ci = d_base + 1, d_top do
      while d_close[ci] and d_low[ci] <= d_high[ci] do
        local oi = opener_for(d_base, ci, ts)
        if not oi then
          break
        end
        local use = (d_high[oi] - d_low[oi] >= 1 and d_high[ci] - d_low[ci] >= 1) and 2 or 1
        local hl = d_c[ci] == 126 and "@markup.strikethrough" or use == 2 and "@markup.strong" or "@markup.italic"
        local from, to = d_high[oi] - use + 1, d_low[ci]
        for i = from, from + use - 1 do
          toks[i].text = ""
        end
        for i = to, to + use - 1 do
          toks[i].text = ""
        end
        for i = from + use, to - 1 do
          add_hl(toks[i], hl)
        end
        for i = oi + 1, ci - 1 do
          d_low[i] = d_high[i] + 1
        end
        d_high[oi], d_low[ci] = d_high[oi] - use, d_low[ci] + use
      end
    end
  end
  d_top = d_base
  return toks
end

local function segments(src, opts, hl)
  if src == "" then
    return {}
  end
  if not has_inline(src, opts) then
    return { { src, hl = hl and (HL_SINGLE[hl] or { hl }) or nil } }
  end
  local toks = M.inline(src, opts)
  local segs, sn = {}, 0
  local ntoks = #toks
  for i = 1, ntoks do
    local tok = toks[i]
    if tok.text ~= "" then
      if hl then
        add_hl(tok, hl)
      end
      sn = sn + 1
      segs[sn] = { tok.text, hl = tok.hl, url = tok.url }
    end
  end
  local pool = opts.__pool
  if pool then
    local pn = pool.n
    for i = 1, ntoks do
      local tok = toks[i]
      if tok.url == nil and tok.label == nil then
        pn = pn + 1
        pool[pn] = tok
      end
    end
    pool.n = pn
  end
  return segs
end

-- Wrapping -------------------------------------------------------------------------------

local function row_width(row)
  local w = 0
  for i = 1, #row do
    w = w + width(row[i][1])
  end
  return w
end

-- Breaks segments into rows at most `max` wide, at spaces and between wide (CJK)
-- characters; a longer word is cut. Also returns the widest piece that can't be broken.
local char_widths, char_width_n = {}, 0

-- The width of one UTF-8 character, which many documents repeat over and over.
-- char_widths is keyed by character, so #char_widths is always 0: char_width_n
-- is the entry count that bounds it, reset with the table when it is full.
local function char_width(char)
  local w = char_widths[char]
  if w == nil then
    w = width(char)
    if char_width_n > 4096 then
      char_widths, char_width_n = {}, 0
    end
    char_widths[char] = w
    char_width_n = char_width_n + 1
  end
  return w
end

-- Entries in the char width cache, for tests only.
function M._char_width_cache_size()
  return char_width_n
end

-- Scratch lists and state for wrapping, used by one wrap call at a time (wrapping is
-- never re-entered). Decoupling tokenization from line breaking prevents LuaJIT side-trace
-- explosion across nested loops.
local a_kind, a_src, a_s, a_e, a_seg, a_w, cur_buf = {}, {}, {}, {}, {}, {}, {}
local w_rows, w_row, w_used, w_max, w_src, w_longest
local w_cur_like, w_cur_src, w_cur_s, w_cur_e, w_cur_n

local function wrap_commit()
  if w_cur_like == nil then
    return
  end
  local text = sub(w_cur_src, w_cur_s, w_cur_e)
  if w_cur_n > 0 then
    w_cur_n = w_cur_n + 1
    cur_buf[w_cur_n] = text
    text = concat(cur_buf, "", 1, w_cur_n)
  end
  if text == w_cur_like[1] then
    w_row[#w_row + 1] = w_cur_like
  else
    w_row[#w_row + 1] = { text, hl = w_cur_like.hl, url = w_cur_like.url }
  end
  w_cur_like, w_cur_src, w_cur_n = nil, nil, 0
end

local function wrap_append_slice(src_str, s, e, like)
  if like == w_cur_like then
    if w_cur_src == src_str and w_cur_e + 1 == s then
      w_cur_e = e
      return
    end
    w_cur_n = w_cur_n + 1
    cur_buf[w_cur_n] = sub(w_cur_src, w_cur_s, w_cur_e)
    w_cur_src, w_cur_s, w_cur_e = src_str, s, e
  else
    if w_cur_like ~= nil then
      wrap_commit()
    end
    w_cur_like, w_cur_src, w_cur_s, w_cur_e, w_cur_n = like, src_str, s, e, 0
  end
end

local function wrap_newline()
  wrap_commit()
  w_rows[#w_rows + 1] = w_row
  w_row, w_used = { src = w_src }, 0
end

local function wrap_cut_word(src_str, s, e, like)
  local i = s
  while i <= e do
    local b = byte(src_str, i)
    local len = 1
    if b >= 0xC0 and b < 0xE0 then
      len = 2
    elseif b >= 0xE0 and b < 0xF0 then
      len = 3
    elseif b >= 0xF0 then
      len = 4
    end
    if i + len - 1 > e then
      len = 1
    end
    local cw = (len == 1 and b >= 32 and b < 127) and 1 or char_width(sub(src_str, i, i + len - 1))
    if w_used > 0 and w_used + cw > w_max then
      wrap_newline()
    end
    wrap_append_slice(src_str, i, i + len - 1, like)
    w_used = w_used + cw
    i = i + len
  end
end

local function wrap_flush_range(ws, we, word_width, space_idx)
  if word_width > w_longest then
    w_longest = word_width
  end
  local gap = (space_idx > 0 and w_used > 0) and a_w[space_idx] or 0
  if w_used > 0 and w_used + gap + word_width > w_max then
    wrap_newline()
    gap = 0
  end
  if gap > 0 then
    wrap_append_slice(a_src[space_idx], a_s[space_idx], a_e[space_idx], a_seg[space_idx])
    w_used = w_used + gap
  end
  for k = ws, we do
    local w = a_w[k]
    if w_used + w <= w_max then
      wrap_append_slice(a_src[k], a_s[k], a_e[k], a_seg[k])
      w_used = w_used + w
    else
      wrap_cut_word(a_src[k], a_s[k], a_e[k], a_seg[k])
    end
  end
end

local function wrap_unbounded(segs, src)
  local nsegs = #segs
  local longest = 0
  for s = 1, nsegs do
    local text = segs[s][1]
    local tn, i = #text, 1
    while i <= tn do
      local b = byte(text, i)
      if b == 10 or b == 9 then
        return nil
      elseif b == 32 then
        i = i + 1
      else
        local start, nonascii = i, false
        while i <= tn do
          local c = byte(text, i)
          if c == 32 then
            break
          elseif c == 10 or c == 9 then
            return nil
          elseif c >= 128 then
            nonascii = true
          end
          i = i + 1
        end
        local rw = nonascii and width(sub(text, start, i - 1)) or (i - start)
        if rw > longest then
          longest = rw
        end
      end
    end
  end
  local row = { src = src }
  for s = 1, nsegs do
    row[s] = segs[s]
  end
  return { row }, longest
end

local function wrap(segs, limit, src)
  local nsegs = #segs
  if limit == math.huge then
    -- Measuring a table cell: nothing can wrap, so the word/space state machine is wasted.
    local rows, longest = wrap_unbounded(segs, src)
    if rows then
      return rows, longest
    end
  end

  -- Pass 1: tokenize segments into flat atom arrays (no line-breaking branches).
  local an = 0
  for s = 1, nsegs do
    local seg = segs[s]
    local text = seg[1]
    if find(text, "\t", 1, true) then
      text = gsub(text, "\t", "    ")
    end
    local n, pos = #text, 1
    while pos <= n do
      local b = byte(text, pos)
      if b == 10 then
        an = an + 1
        a_kind[an] = 3
        pos = pos + 1
      elseif b == 32 then
        local e = pos + 1
        if e <= n and byte(text, e) == 32 then
          repeat
            e = e + 1
          until e > n or byte(text, e) ~= 32
        end
        an = an + 1
        a_kind[an], a_src[an], a_s[an], a_e[an], a_seg[an], a_w[an] = 2, text, pos, e - 1, seg, e - pos
        pos = e
      else
        -- The run up to the next space or newline, and what it holds.
        local start, at, nonascii, wide = pos, pos, false, false
        while at <= n do
          local c = byte(text, at)
          if c == 32 or c == 10 then
            break
          end
          if c >= 128 then
            nonascii = true
            if (c >= 227 and c <= 237) or c == 240 then
              wide = true
            end
          end
          at = at + 1
        end
        pos = at
        if not nonascii then
          an = an + 1
          a_kind[an], a_src[an], a_s[an], a_e[an], a_seg[an], a_w[an] = 1, text, start, at - 1, seg, at - start
        elseif wide then
          -- May hold wide characters, which can be broken between.
          local i, rn = start, at - 1
          while i <= rn do
            local c = byte(text, i)
            local len = 1
            if c >= 0xC0 and c < 0xE0 then
              len = 2
            elseif c >= 0xE0 and c < 0xF0 then
              len = 3
            elseif c >= 0xF0 then
              len = 4
            end
            if i + len - 1 > rn then
              len = 1
            end
            local cw = (len == 1 and c >= 32 and c < 127) and 1 or char_width(sub(text, i, i + len - 1))
            local b2, b3 = byte(text, i + 1), byte(text, i + 2)
            -- Closing punctuation stays with the text before it.
            local no_break = (c == 0xE3 and b2 == 0x80 and (b3 == 0x81 or b3 == 0x82))
              or (c == 0xEF and b2 == 0xBC)
            an = an + 1
            a_kind[an] = (cw > 1 and not no_break) and 4 or 1
            a_src[an], a_s[an], a_e[an], a_seg[an], a_w[an] = text, i, i + len - 1, seg, cw
            i = i + len
          end
        else
          local rw = width(sub(text, start, at - 1))
          an = an + 1
          a_kind[an], a_src[an], a_s[an], a_e[an], a_seg[an], a_w[an] = 1, text, start, at - 1, seg, rw
        end
      end
    end
  end

  -- Pass 2: break flat atoms into rows.
  w_rows, w_row, w_used, w_max, w_src, w_longest = {}, { src = src }, 0, limit, src, 0
  w_cur_like, w_cur_src, w_cur_n = nil, nil, 0
  local word_start, word_width, space_idx = 0, 0, 0

  for i = 1, an do
    local k = a_kind[i]
    if k == 1 then
      if word_start == 0 then
        word_start = i
      end
      word_width = word_width + a_w[i]
    elseif k == 2 then
      if word_start > 0 then
        wrap_flush_range(word_start, i - 1, word_width, space_idx)
        word_start, word_width, space_idx = 0, 0, 0
      end
      if space_idx == 0 then
        space_idx = i
      end
    elseif k == 3 then
      if word_start > 0 then
        wrap_flush_range(word_start, i - 1, word_width, space_idx)
        word_start, word_width = 0, 0
      end
      wrap_newline()
      space_idx = 0
    else -- k == 4: wide char break before
      if word_start > 0 then
        wrap_flush_range(word_start, i - 1, word_width, space_idx)
        space_idx = 0
      end
      word_start, word_width = i, a_w[i]
    end
  end
  if word_start > 0 then
    wrap_flush_range(word_start, an, word_width, space_idx)
  end
  wrap_commit()
  if #w_row > 0 or #w_rows == 0 then
    w_rows[#w_rows + 1] = w_row
  end
  local rows, longest = w_rows, w_longest
  w_rows, w_row, w_cur_like, w_cur_src = nil, nil, nil, nil
  for i = 1, an do
    a_src[i], a_seg[i] = nil, nil
  end
  for i = 1, #cur_buf do
    cur_buf[i] = nil
  end
  return rows, longest
end

-- Tables ---------------------------------------------------------------------------------

-- Positions of the column dividers of a pipe table's row; an escaped \| is text.
function M.pipes(line)
  local found, fn = {}, 0
  local pos, n = 1, #line
  while pos <= n do
    local b = byte(line, pos)
    if b == 124 then -- |
      fn = fn + 1
      found[fn] = pos
      pos = pos + 1
    elseif b == 92 then -- \
      pos = pos + 2
    else
      pos = pos + 1
    end
  end
  return found
end

local function has_unescaped_pipe(line)
  local pos, n = 1, #line
  while pos <= n do
    local b = byte(line, pos)
    if b == 124 then
      return true
    elseif b == 92 then
      pos = pos + 2
    else
      pos = pos + 1
    end
  end
  return false
end

--- Whether `line` separates a pipe table's header from its rows.
function M.is_separator(line)
  local n = #line
  if n == 0 then
    return false
  end
  local has_pipe, has_dash = false, false
  for i = 1, n do
    local b = byte(line, i)
    if b == 124 then -- |
      has_pipe = true
    elseif b == 45 then -- -
      has_dash = true
    elseif b ~= 58 and not space_byte(b) then
      return false
    end
  end
  return has_pipe and has_dash
end

--- The cells of a pipe table's row as `{ first, last }` byte ranges, without the dividers.
function M.pipe_cells(line, pipes)
  local bounds = pipes or M.pipes(line)
  local nb, n = #bounds, #line
  local a = 1
  while a <= n and space_byte(byte(line, a)) do
    a = a + 1
  end
  local b = n
  while b >= a and space_byte(byte(line, b)) do
    b = b - 1
  end
  local cells, cn = {}, 0
  local prev, start_i
  if a > n or byte(line, a) ~= 124 or nb == 0 then
    prev, start_i = 0, 1
  else
    prev, start_i = bounds[1], 2
  end
  for i = start_i, nb do
    local cur = bounds[i]
    cn = cn + 1
    cells[cn] = { prev + 1, cur - 1 }
    prev = cur
  end
  if b < a or byte(line, b) ~= 124 or nb == 0 or bounds[nb] ~= b then
    cn = cn + 1
    cells[cn] = { prev + 1, n }
  end
  return cells
end

local function alignment(dashes)
  local n = #dashes
  local a = 1
  while a <= n and space_byte(byte(dashes, a)) do
    a = a + 1
  end
  local b = n
  while b >= a and space_byte(byte(dashes, b)) do
    b = b - 1
  end
  local l = a <= n and byte(dashes, a) == 58
  local r = b >= a and byte(dashes, b) == 58
  return l and r and "center" or r and "right" or "left"
end

--- How columns are aligned, from the separator under a pipe table's header.
function M.pipe_aligns(separator)
  local cells = M.pipe_cells(separator)
  local aligns = {}
  for i = 1, #cells do
    local cell = cells[i]
    aligns[i] = alignment(sub(separator, cell[1], cell[2]))
  end
  return aligns
end

local function pipe_member(line, header)
  if not line or not find(line, "|", 1, true) or not has_unescaped_pipe(line) then
    return false
  end
  if header then
    return true
  end
  local n = #line
  local a = 1
  while a <= n and space_byte(byte(line, a)) do
    a = a + 1
  end
  if a > n or byte(line, a) ~= 124 then
    return false
  end
  local b = n
  while b >= a and space_byte(byte(line, b)) do
    b = b - 1
  end
  return b > a and byte(line, b) == 124
end

--- The last line of the pipe table starting at `first`, and whether it has a header; nil
--- when there is none. Rows of pipes without a separator (the built-in Word reader's
--- tables) count when both ends are pipes.
function M.pipe_table(lines, first)
  local line = lines[first]
  if not find(line, "|", 1, true) then
    return
  end
  local pipes1 = M.pipes(line)
  if #pipes1 == 0 then
    return
  end
  local next_line = lines[first + 1]
  local header = next_line ~= nil and M.is_separator(next_line)
    and #M.pipe_cells(next_line) == #M.pipe_cells(line, pipes1)
  if not header and not pipe_member(line, false) then
    return
  end
  local last = first
  while pipe_member(lines[last + 1], header) do
    last = last + 1
  end
  return last, header
end

--- The last line of the grid table starting at `first`, or nil.
function M.grid_table(lines, first)
  if first_byte(lines[first]) ~= 43 then
    return
  end
  local rule = "^%s*%+[%-=:+]*[%-=][%-=:+]*%+%s*$"
  if not lines[first]:match(rule) then
    return
  end
  local last, i = nil, first + 1
  while lines[i] and lines[i]:match("^%s*[|+]") do
    last = lines[i]:match(rule) and i or last
    i = i + 1
  end
  return last
end

-- Display column -> byte position of the characters a table's frame can be made of.
local function frame_at(line)
  local at, col, from = {}, 0, 1
  while true do
    local pos = line:find("[|+]", from)
    if not pos then
      return at
    end
    col = col + width(line:sub(from, pos - 1))
    at[col] = pos
    col, from = col + 1, pos + 1
  end
end

--- The frame of the grid table `lines`. For each line: `frame`, the box-drawing character of
--- each byte position that is part of it, and `cells`, the byte ranges of the text between.
--- `plain` when no cells are merged, so every row has the same columns.
function M.grid(lines)
  local at, corners, rules = {}, {}, {}
  for r, line in ipairs(lines) do
    at[r], rules[r] = frame_at(line), {}
    local from = 1
    while true do
      -- A stretch of rule between two +, which may also end the next one.
      local s, e = line:find("%+[%-=:]+%+", from)
      if not s then
        break
      end
      for i = s, e do
        rules[r][i] = true
      end
      from = e
    end
    for col, pos in pairs(at[r]) do
      if rules[r][pos] and line:sub(pos, pos) == "+" then
        corners[col] = true
      end
    end
  end
  -- What of the frame is at a column of a line: a "|", or a "+" of a rule.
  local function part(r, col)
    local pos = at[r] and corners[col] and at[r][col]
    local c = pos and lines[r]:sub(pos, pos)
    return pos and (c == "|" and lines[r]:sub(pos - 1, pos - 1) ~= "\\" or c == "+" and rules[r][pos]) or false
  end

  local out, plain, count = {}, true, vim.tbl_count(corners)
  for r, line in ipairs(lines) do
    local frame, stops, double = {}, {}, false
    for pos in pairs(rules[r]) do
      double = double or line:sub(pos, pos) == "="
    end
    for col, pos in pairs(at[r]) do
      if part(r, col) then
        stops[#stops + 1] = pos
        local c = "│"
        if line:sub(pos, pos) == "+" then
          local up, down = part(r - 1, col), part(r + 1, col)
          local left, right = rules[r][pos - 1], rules[r][pos + 1]
          local set = double and { "╪", "╤", "╧", "╞", "╡" } or { "┼", "┬", "┴", "├", "┤" }
          if left and right then
            c = up and down and set[1] or down and set[2] or up and set[3] or (double and "═" or "─")
          elseif right then
            c = up and down and set[4] or down and "╭" or "╰"
          else
            c = up and down and set[5] or down and "╮" or "╯"
          end
        end
        frame[pos] = c
      end
    end
    for pos in pairs(rules[r]) do
      frame[pos] = frame[pos] or (double and "═" or "─")
    end
    table.sort(stops)
    local cells = {}
    for i = 1, #stops - 1 do
      if not rules[r][stops[i] + 1] then
        cells[#cells + 1] = { stops[i] + 1, stops[i + 1] - 1 }
      end
    end
    local is_rule = next(rules[r]) ~= nil
    plain = plain and #stops == count and (not is_rule or #cells == 0)
    out[r] = { frame = frame, cells = cells, rule = is_rule }
  end
  return out, plain
end

local function share_grow(widths, limit, left)
  local n = #widths
  while left > 0 do
    local pick
    for c = 1, n do
      local w = widths[c]
      if w < limit[c] and (not pick or w < widths[pick]) then
        pick = c
      end
    end
    if not pick then
      return left
    end
    widths[pick], left = widths[pick] + 1, left - 1
  end
  return left
end

-- How wide columns get, sharing `avail`: what fits stays as wide as its text, and the rest
-- share what is left, without breaking words while there is room for them.
local function share(natural, words, avail)
  local n = #natural
  local widths, total = {}, 0
  for c = 1, n do
    local w = natural[c]
    total = total + w
    widths[c] = w
  end
  if total <= avail then
    return widths
  end
  local left = avail
  for c = 1, n do
    local w = min(natural[c], 3)
    widths[c] = w
    left = left - w
  end
  local limit = {}
  for c = 1, #words do
    limit[c] = min(words[c], 24)
  end
  left = share_grow(widths, limit, left)
  share_grow(widths, natural, left)
  return widths
end

local rule_parts = {}
local function table_rule(out, widths, n, chars, src)
  local ch = chars[2]
  for c = 1, n do
    rule_parts[c] = rep_rule(ch, widths[c] + 2)
  end
  out[#out + 1] = { { chars[1] .. concat(rule_parts, chars[3], 1, n) .. chars[4], hl = BORDER_HL }, src = src }
end

local function measure_content(content)
  local nc = #content
  if nc == 1 then
    local w = row_width(content[1])
    return w > 1 and w or 1, w
  end
  local widest, rws = 1, {}
  for j = 1, nc do
    local w = row_width(content[j])
    rws[j] = w
    if w > widest then
      widest = w
    end
  end
  return widest, rws
end

-- Draws a table. `rows[r][c]` is either a `{ segs, src }` pair (pipe cells) or a function
-- giving a cell's rows of segments at a width, and its widest unbreakable piece; `head` is
-- how many rows are the header.
local function draw_table(rows, aligns, head, limit, srcs)
  local nrows = #rows
  local n = 0
  for r = 1, nrows do
    local nc = #rows[r]
    if nc > n then
      n = nc
    end
  end
  local natural, words, measured = {}, {}, {}
  for c = 1, n do
    natural[c], words[c] = 1, 1
  end
  for r = 1, nrows do
    local cells = rows[r]
    local mr = {}
    measured[r] = mr
    for c = 1, n do
      local cell = cells[c]
      if cell then
        local content, longest
        if type(cell) == "function" then
          content, longest = cell(math.huge)
        else
          content, longest = wrap(cell[1], math.huge, cell[2])
        end
        if longest and longest > words[c] then
          words[c] = longest
        end
        local widest, rws = measure_content(content)
        if widest > natural[c] then
          natural[c] = widest
        end
        mr[c] = { content, widest, rws }
      end
    end
  end
  local widths = share(natural, words, limit - 3 * n - 1)

  local out = {}
  local drawn, drawn_w, tall, any_wrapped = {}, {}, false, false
  for r = 1, nrows do
    local cells = rows[r]
    local mr = measured[r]
    local height, contents, cws = 1, {}, {}
    for c = 1, n do
      local cell = cells[c]
      local measured_cell = mr[c]
      local content, rws
      if cell and not (measured_cell and widths[c] >= measured_cell[2]) then
        if type(cell) == "function" then
          content = cell(widths[c])
        else
          content = wrap(cell[1], widths[c], cell[2])
        end
        local _, ws = measure_content(content)
        rws = ws
        any_wrapped = true
      elseif measured_cell then
        content, rws = measured_cell[1], measured_cell[3]
      end
      contents[c], cws[c] = content, rws
      if content and #content > height then
        height = #content
      end
    end
    drawn[r] = { contents = contents, height = height }
    drawn_w[r] = cws
    -- Rows of several lines need something between them to tell them apart.
    tall = tall or (height > 1 and r > head)
  end
  -- Wrapped at words, text may not need all of its column.
  if any_wrapped then
    for c = 1, n do
      local best = 1
      for r = 1, nrows do
        local rws = drawn_w[r][c]
        if rws then
          if type(rws) == "number" then
            if rws > best then
              best = rws
            end
          else
            for j = 1, #rws do
              if rws[j] > best then
                best = rws[j]
              end
            end
          end
        end
      end
      widths[c] = best
    end
  end

  local head_strong = HL_SINGLE["@markup.strong"]
  table_rule(out, widths, n, RULE_TOP, srcs[1])
  for r = 1, nrows do
    local d = drawn[r]
    local cws = drawn_w[r]
    local rsrc = srcs[r]
    local is_head = r <= head
    for h = 1, d.height do
      local line = { SEG_LEFT_BORDER, src = rsrc }
      local ln = 1
      for c = 1, n do
        local cell_rows = d.contents[c]
        local content = cell_rows and cell_rows[h]
        local rws = cws[c]
        local cw = 0
        if content and rws then
          cw = type(rws) == "number" and (h == 1 and rws or 0) or (rws[h] or 0)
        end
        local gap = widths[c] - cw
        if gap < 0 then
          gap = 0
        end
        local al = aligns[c]
        local before = al == "right" and gap or al == "center" and floor(gap / 2) or 0
        ln = ln + 1
        line[ln] = space_seg(before)
        if content then
          for s = 1, #content do
            local seg = content[s]
            ln = ln + 1
            if is_head then
              local extra = seg.hl
              local hl
              if not extra or extra == EMPTY_HL then
                hl = head_strong
              else
                hl = { "@markup.strong" }
                for k = 1, #extra do
                  hl[k + 1] = extra[k]
                end
              end
              line[ln] = { seg[1], hl = hl, url = seg.url }
            else
              line[ln] = seg
            end
          end
        end
        local after = gap - before
        ln = ln + 1
        line[ln] = space_seg(after)
        ln = ln + 1
        line[ln] = c < n and SEG_MID_BORDER or SEG_RIGHT_BORDER
      end
      out[#out + 1] = line
    end
    if r == head and r < nrows then
      table_rule(out, widths, n, tall and RULE_HEAD_TALL or RULE_MID, rsrc)
    elseif r < nrows and tall and r > head then
      table_rule(out, widths, n, RULE_MID, rsrc)
    end
  end
  table_rule(out, widths, n, RULE_BOT, srcs[#srcs])
  return out
end

-- Blocks ---------------------------------------------------------------------------------

local blocks

local function is_rule(line)
  -- Up to three spaces, then one marker; only whitespace and that marker after it. The
  -- same test as `line:gsub("%s", "")` being three or more markers, without the copy.
  local i = 1
  while i <= 3 and line:byte(i) == 32 do
    i = i + 1
  end
  local marker = line:byte(i)
  if marker ~= 45 and marker ~= 42 and marker ~= 95 then
    return false
  end
  local n = 0
  for j = i, #line do
    local b = line:byte(j)
    if b == marker then
      n = n + 1
    elseif b ~= 32 and b ~= 9 and b ~= 10 and b ~= 11 and b ~= 12 and b ~= 13 then
      return false
    end
  end
  return n >= 3
end

M.is_rule = is_rule

-- The marker of a list item or footnote: its indentation, the marker, and where its text
-- starts.
local function list_marker(line)
  local n = #line
  local ind = 0
  while ind < 3 and byte(line, ind + 1) == 32 do
    ind = ind + 1
  end
  local p = ind + 1
  if p > n then
    return
  end
  local b = byte(line, p)
  if b == 45 or b == 42 or b == 43 then -- - * +
    local g = p + 1
    while g <= n and space_byte(byte(line, g)) do
      g = g + 1
    end
    local marker = b == 45 and "-" or (b == 42 and "*" or "+")
    if g > p + 1 and g <= n then
      return marker, ind + 1 + min(g - p - 1, 4)
    elseif g > n then
      return marker, 2
    end
    return
  end
  local id_start = b == 40 and (p + 1) or p
  if id_start > n then
    return
  end
  local j = id_start
  local all_digit, all_roman = true, true
  while j <= n do
    local c = byte(line, j)
    if c >= 48 and c <= 57 then
      all_roman = false
      j = j + 1
    elseif (c >= 65 and c <= 90) or (c >= 97 and c <= 122) then
      all_digit = false
      if c ~= 105 and c ~= 118 and c ~= 120 and c ~= 108 and c ~= 99 then
        all_roman = false
      end
      j = j + 1
    else
      break
    end
  end
  local id_len = j - id_start
  if id_len == 0 then
    return
  end
  local sep = byte(line, j)
  if sep ~= 46 and sep ~= 41 then -- . or )
    return
  end
  local g = j + 1
  while g <= n and space_byte(byte(line, g)) do
    g = g + 1
  end
  if g == j + 1 or g > n then
    return
  end
  local ok = (all_digit and id_len < 10) or all_roman
    or (id_len == 1 and not all_digit)
  if not ok then
    return
  end
  return sub(line, p, j), ind + (j - p + 1) + min(g - j - 1, 4)
end

local function fence_of(line)
  local i, n = 1, #line
  while i <= n do
    local c = byte(line, i)
    if c ~= 32 and c ~= 9 then
      break
    end
    i = i + 1
  end
  local b = byte(line, i)
  if b ~= 96 and b ~= 126 then
    return
  end
  local j = i + 1
  while j <= n and byte(line, j) == b do
    j = j + 1
  end
  if j - i < 3 then
    return
  end
  if b == 96 and find(line, "`", j, true) then
    return
  end
  return sub(line, i, j - 1)
end
M.fence_of = fence_of

-- Puts `first` before the first row and `rest` before the others.
local function prefixed(rows, first, rest)
  for i = 1, #rows do
    local row = rows[i]
    for j = #row, 1, -1 do
      row[j + 1] = row[j]
    end
    row[1] = i == 1 and first or rest
  end
  return rows
end

-- Obsidian-style reading view ------------------------------------------------------------

local callout_groups = {
  note = "Note", abstract = "Note", summary = "Note", tldr = "Note",
  info = "Note", todo = "Note", tip = "Tip", hint = "Tip", important = "Important",
  success = "Tip", check = "Tip", done = "Tip", question = "Warning", help = "Warning",
  faq = "Warning", warning = "Warning", caution = "Caution", attention = "Warning",
  failure = "Caution", fail = "Caution", missing = "Caution", danger = "Caution",
  error = "Caution", bug = "Caution", example = "Tip", quote = "Note", cite = "Note",
}

local callout_icons = {
  unicode = { Note = "✎", Tip = "✦", Important = "❗", Warning = "⚠", Caution = "✗" },
  nerd = {
    Note = "\239\128\185", Tip = "\239\131\171", Important = "\239\129\170",
    Warning = "\239\129\177", Caution = "\239\128\141",
  },
}

local function obsidian_enabled()
  local dv = package.loaded["docview"]
  local md = dv and dv.config and dv.config.markdown
  return not md or md.obsidian ~= false
end

local function callout_icon(group)
  local dv = package.loaded["docview"]
  local kind = dv and dv.config and dv.config.markdown and dv.config.markdown.icons or "unicode"
  return (callout_icons[kind] or callout_icons.unicode)[group] or "●"
end

local function title_of(kind)
  return kind:sub(1, 1):upper() .. kind:sub(2):lower()
end

local function yaml_line(line)
  if line:match("^%s*$") or line:match("^%s*#") then
    return true
  end
  if line:match("^%s*%-%s+") then
    return true
  end
  if line:match("^%s+") then
    return true
  end
  return line:match("^[%w_%.%-][%w_%.%- ]*:%s*") ~= nil
end

local function front_matter_end(lines)
  if not lines[1] or not lines[1]:match("^%-%-%-%s*$") then
    return
  end
  local close
  for i = 2, #lines do
    if lines[i]:match("^%-%-%-%s*$") or lines[i]:match("^%.%.%.%s*$") then
      close = i
      break
    end
  end
  if not close then
    return
  end
  local first
  for i = 2, close - 1 do
    if not yaml_line(lines[i]) then
      return
    end
    if not first and not lines[i]:match("^%s*$") and not lines[i]:match("^%s*#") then
      first = i
    end
  end
  if first and not lines[first]:match("^[%w_%.%-][%w_%.%- ]*:%s*") then
    return
  end
  return close
end

local function strip_comment(value)
  local out, quote, i = {}, nil, 1
  while i <= #value do
    local c = value:sub(i, i)
    if quote then
      out[#out + 1] = c
      if c == "\\" and quote == '"' and i < #value then
        i = i + 1
        out[#out + 1] = value:sub(i, i)
      elseif c == quote then
        quote = nil
      end
    elseif c == '"' or c == "'" then
      quote = c
      out[#out + 1] = c
    elseif c == "#" and (i == 1 or value:sub(i - 1, i - 1):match("%s")) then
      break
    else
      out[#out + 1] = c
    end
    i = i + 1
  end
  return vim.trim(table.concat(out))
end

local function unquote(value)
  value = vim.trim(value)
  local quote = value:sub(1, 1)
  if #value < 2 or (quote ~= '"' and quote ~= "'") or value:sub(-1) ~= quote then
    return value
  end
  value = value:sub(2, -2)
  if quote == "'" then
    return (value:gsub("''", "'"))
  end
  local function cpchar(cp)
    if not cp or cp == 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
      cp = 0xFFFD
    end
    return vim.fn.nr2char(cp, 1)
  end
  local out, i = {}, 1
  while i <= #value do
    local c = value:sub(i, i)
    if c ~= "\\" then
      out[#out + 1] = c
      i = i + 1
    else
      local n = value:sub(i + 1, i + 1)
      if n == "n" then
        out[#out + 1], i = "\n", i + 2
      elseif n == "t" then
        out[#out + 1], i = "\t", i + 2
      elseif n == "r" then
        out[#out + 1], i = "\r", i + 2
      elseif n == "e" then
        out[#out + 1], i = "\27", i + 2
      elseif n == "a" then
        out[#out + 1], i = "\7", i + 2
      elseif n == "b" then
        out[#out + 1], i = "\8", i + 2
      elseif n == "f" then
        out[#out + 1], i = "\12", i + 2
      elseif n == "v" then
        out[#out + 1], i = "\11", i + 2
      elseif n == "0" then
        out[#out + 1], i = cpchar(0xFFFD), i + 2
      elseif n == "N" then
        out[#out + 1], i = cpchar(0x85), i + 2
      elseif n == "_" then
        out[#out + 1], i = cpchar(0xA0), i + 2
      elseif n == "L" then
        out[#out + 1], i = cpchar(0x2028), i + 2
      elseif n == "P" then
        out[#out + 1], i = cpchar(0x2029), i + 2
      elseif n == '"' or n == "\\" or n == "/" then
        out[#out + 1], i = n, i + 2
      elseif n == "x" then
        local hex = value:sub(i + 2, i + 3):match("^%x%x$")
        if hex then
          out[#out + 1], i = cpchar(tonumber(hex, 16)), i + 4
        else
          out[#out + 1], i = n, i + 2
        end
      elseif n == "u" then
        local hex = value:sub(i + 2, i + 5):match("^%x%x%x%x$")
        if not hex then
          out[#out + 1], i = n, i + 2
        else
          local cp = tonumber(hex, 16)
          if cp >= 0xD800 and cp <= 0xDBFF and value:sub(i + 6, i + 7) == "\\u" then
            local low = value:sub(i + 8, i + 11):match("^%x%x%x%x$")
            local lo = low and tonumber(low, 16)
            if lo and lo >= 0xDC00 and lo <= 0xDFFF then
              cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
              i = i + 12
            else
              cp, i = 0xFFFD, i + 6
            end
          else
            i = i + 6
          end
          out[#out + 1] = cpchar(cp)
        end
      elseif n == "U" then
        local hex = value:sub(i + 2, i + 9):match("^%x%x%x%x%x%x%x%x$")
        if hex then
          out[#out + 1], i = cpchar(tonumber(hex, 16)), i + 10
        else
          out[#out + 1], i = n, i + 2
        end
      else
        out[#out + 1], i = n ~= "" and n or "\\", i + (n ~= "" and 2 or 1)
      end
    end
  end
  return table.concat(out)
end

local function decode_scalar(value)
  return unquote(strip_comment(value))
end

local function split_list(value)
  local items, current, quote, i = {}, {}, nil, 1
  while i <= #value do
    local c = value:sub(i, i)
    if quote then
      current[#current + 1] = c
      if c == "\\" and quote == '"' and i < #value then
        i = i + 1
        current[#current + 1] = value:sub(i, i)
      elseif c == quote then
        quote = nil
      end
    elseif c == '"' or c == "'" then
      quote = c
      current[#current + 1] = c
    elseif c == "," then
      items[#items + 1] = decode_scalar(table.concat(current))
      current = {}
    else
      current[#current + 1] = c
    end
    i = i + 1
  end
  if #current > 0 then
    items[#items + 1] = decode_scalar(table.concat(current))
  end
  return items
end

local function properties(lines, last)
  local props, i, current = {}, 2, nil
  while i < last do
    local line = lines[i]
    local key, value = line:match("^([%w_%.%-][%w_%.%- ]*):%s*(.-)%s*$")
    if key then
      current = { key = key, items = {} }
      props[#props + 1] = current
      value = strip_comment(value)
      local indicator = value:match("^([|>])([%+%-]?%d*)$") or value:match("^([|>])(%d*[%+%-]?)$")
      if indicator then
        local j, indent, raw = i + 1, nil, {}
        while j < last do
          local l = lines[j]
          if l:match("^%s*$") then
            raw[#raw + 1] = ""
            j = j + 1
          else
            local lead = #l:match("^ *")
            if lead == 0 then
              break
            end
            indent = math.min(indent or lead, lead)
            raw[#raw + 1] = l
            j = j + 1
          end
        end
        for k = #raw, 1, -1 do
          if raw[k] ~= "" then
            break
          end
          raw[k] = nil
        end
        for k, l in ipairs(raw) do
          raw[k] = l:sub((indent or 0) + 1)
        end
        if indicator == "|" then
          current.items, current.literal = raw, true
        else
          current.items = { table.concat(raw, " ") }
        end
        i = j - 1
      elseif value:match("^%[.*%]$") then
        current.items = split_list(value:sub(2, -2))
      else
        local scalar = decode_scalar(value)
        if scalar ~= "" then
          current.items[1] = scalar
        end
      end
    else
      local item = line:match("^%s*%-%s+(.-)%s*$")
      if current then
        if item then
          current.items[#current.items + 1] = decode_scalar(item)
        elseif vim.trim(line) ~= "" and line:match("^%s+") then
          current.items[#current.items + 1] = decode_scalar(vim.trim(line))
        end
      end
    end
    i = i + 1
  end
  return props
end

local function property_rows(lines, last, src, max)
  local props = properties(lines, last)
  local key_width = 0
  for _, prop in ipairs(props) do
    key_width = math.max(key_width, width(prop.key))
  end
  local key_col = key_width + 2
  local rows = { { { "Properties", hl = { "DocviewProperty", "DocviewHeadingBold" } }, src = src } }
  for _, prop in ipairs(props) do
    local first_prefix, rest_prefix
    local value_width = max - key_col
    if value_width < 4 then
      -- A key wider than the window: it gets its own wrapped rows, values below.
      for _, row in ipairs(wrap({ { prop.key, hl = { "DocviewPropertyKey" } } }, max, src)) do
        rows[#rows + 1] = row
      end
      first_prefix, rest_prefix, value_width = { "  " }, { "  " }, max - 2
    else
      first_prefix = { prop.key .. (" "):rep(key_width - width(prop.key) + 2), hl = { "DocviewPropertyKey" } }
      rest_prefix = { (" "):rep(key_col) }
    end
    local pill = prop.key:lower() == "tags" or prop.key:lower() == "tag"
    if prop.literal then
      for idx, item in ipairs(prop.items) do
        local wrapped = wrap({ { item, hl = { "DocviewPropertyValue" } } }, math.max(4, value_width), src)
        for k, row in ipairs(wrapped) do
          table.insert(row, 1, (idx == 1 and k == 1) and first_prefix or rest_prefix)
          rows[#rows + 1] = row
        end
      end
    elseif pill then
      local has_key = first_prefix[1]:match("%S") ~= nil
      if #prop.items == 0 then
        if has_key then
          rows[#rows + 1] = { first_prefix, src = src }
        end
      else
        local row = { first_prefix, src = src }
        rows[#rows + 1] = row
        local col = width(first_prefix[1])
        local function newrow(prefix)
          row = { { prefix }, src = src }
          rows[#rows + 1] = row
          col = width(prefix)
          has_key = false
        end
        for k, item in ipairs(prop.items) do
          local chunk = "\194\160" .. unquote(item):gsub("^#", "") .. "\194\160"
          local w = width(chunk)
          if k > 1 then
            if col > 0 and col + 1 + w > max then
              newrow("")
            else
              row[#row + 1] = { " " }
              col = col + 1
            end
          end
          if col > 0 and w > value_width then
            if #row == 1 and not has_key then
              row[1], col = { "" }, 0
            else
              newrow("")
            end
          elseif col > 0 and col + w > max then
            newrow(rest_prefix[1])
          end
          row[#row + 1] = { chunk, hl = { "DocviewTag" } }
          col = col + w
        end
      end
    else
      local segs = {}
      for k, item in ipairs(prop.items) do
        if k > 1 then
          segs[#segs + 1] = { "  " }
        end
        segs[#segs + 1] = { item, hl = { "DocviewPropertyValue" } }
      end
      local wrapped = wrap(segs, math.max(4, value_width), src)
      for k, row in ipairs(wrapped) do
        table.insert(row, 1, k == 1 and first_prefix or rest_prefix)
        rows[#rows + 1] = row
      end
    end
  end
  rows[#rows + 1] = { src = src }
  return rows
end

local function callout_of(line)
  local lead = 0
  while line:byte(lead + 1) == 32 do
    lead = lead + 1
  end
  if lead >= 4 then
    return
  end
  local kind, fold, rest = line:match("^%s*>%s*%[!([%w_-]+)%]([+-]?)%s*(.*)$")
  if not kind then
    return
  end
  kind = kind:lower()
  return kind, fold, rest
end

local function heading(text, level, limit, src, opts)
  local hl = HEADING_HL[level] or ("@markup.heading.%d.markdown"):format(level)
  local segs = segments(text, opts, hl)
  if opts.obsidian and level <= 2 then
    local base_hl = HL_SINGLE[hl]
    local bold_hl = HL_HEADING_BOLD[level]
    for i = 1, #segs do
      local seg = segs[i]
      if seg.hl == base_hl then
        seg.hl = bold_hl
      else
        add_hl(seg, "DocviewHeadingBold")
      end
    end
  end
  local rows = wrap(segs, min(limit, opts.prose), src)
  if level <= 2 then
    local w = 0
    for i = 1, #rows do
      local rw = row_width(rows[i])
      if rw > w then
        w = rw
      end
    end
    rows[#rows + 1] = { { rep_rule(level == 1 and "━" or "─", w), hl = HL_SINGLE[hl] or { hl } }, src = src }
  end
  rows[1].heading = true
  return rows
end

-- A grid table with merged cells keeps the size and place of its cells.
local function merged_grid(lines, grid, base, opts)
  local out = {}
  for r, line in ipairs(lines) do
    local row, pos = { src = base + r }, 1
    local cell_at = {}
    for _, cell in ipairs(grid[r].cells) do
      cell_at[cell[1]] = cell[2]
    end
    while pos <= #line do
      local last = cell_at[pos]
      if last then
        local text = line:sub(pos, last)
        local segs = segments(text, opts)
        vim.list_extend(row, segs)
        row[#row + 1] = { (" "):rep(width(text) - row_width(segs)) }
        pos = last + 1
      else
        row[#row + 1] = { grid[r].frame[pos] or line:sub(pos, pos), hl = { BORDER } }
        pos = pos + 1
      end
    end
    out[r] = row
  end
  return out
end

-- Cells of grid tables are indented by a space, or more when not aligned to the left.
local function dedent(lines)
  local least
  for _, line in ipairs(lines) do
    local indent = line:find("%S")
    least = indent and math.min(least or indent, indent) or least
  end
  return vim.tbl_map(function(line)
    return line:sub(least or 1)
  end, lines)
end

local function grid_rows(lines, base, max, opts)
  local grid, plain = M.grid(lines)
  if not plain then
    return merged_grid(lines, grid, base, opts)
  end
  local rows, srcs, head, aligns = {}, {}, 0, {}
  local cells, from
  for r, line in ipairs(lines) do
    if grid[r].rule then
      if cells then
        rows[#rows + 1] = vim.tbl_map(function(text)
          return function(w)
            return blocks(dedent(text), from, w, opts)
          end
        end, cells)
        srcs[#srcs + 1] = from + 1
      end
      if line:find("=", 1, true) and head == 0 and r < #lines then
        head = #rows
      end
      -- The colons are in the rule under the header, or the first one without a header.
      if r == 1 or line:find("=", 1, true) and head == #rows then
        local c = 0
        for dashes in line:gmatch("%+([%-=:]+)") do
          c = c + 1
          aligns[c] = alignment(dashes)
        end
      end
      cells = nil
    else
      if not cells then
        cells, from = {}, base + r - 1
      end
      for c, cell in ipairs(grid[r].cells) do
        cells[c] = cells[c] or {}
        table.insert(cells[c], (line:sub(cell[1], cell[2]):gsub("%s+$", "")))
      end
    end
  end
  if #rows == 0 then
    -- A table of rules with no cells still has a frame worth keeping.
    return merged_grid(lines, grid, base, opts)
  end
  for _, row in ipairs(rows) do
    if #row == 0 then
      return merged_grid(lines, grid, base, opts)
    end
  end
  return draw_table(rows, aligns, head, max, srcs)
end

local function pipe_rows(lines, first, last, header, base, limit, opts)
  local rows, srcs, aligns = {}, {}, {}
  local rn = 0
  for r = first, last do
    local line = lines[r]
    if header and r == first + 1 then
      aligns = M.pipe_aligns(line)
    else
      local pcells = M.pipe_cells(line)
      local cells = {}
      local rsrc = base + r
      for c = 1, #pcells do
        local cell = pcells[c]
        local segs = segments(trim_ws(sub(line, cell[1], cell[2])), opts)
        cells[c] = { segs, rsrc }
      end
      rn = rn + 1
      rows[rn], srcs[rn] = cells, rsrc
    end
  end
  -- Pandoc gives a table without a header an empty one.
  if header and match(lines[first], "^[%s|]*$") and rn > 1 then
    table.remove(rows, 1)
    table.remove(srcs, 1)
    header = false
  end
  return draw_table(rows, aligns, header and 1 or 0, limit, srcs)
end

local function is_blank(line)
  if line == nil then
    return true
  end
  local b = byte(line, 1)
  if b == nil then
    return true
  end
  if b ~= 32 and b ~= 9 and b ~= 11 and b ~= 12 and b ~= 13 then
    return false
  end
  for i = 2, #line do
    if not space_byte(byte(line, i)) then
      return false
    end
  end
  return true
end

local function strip_lead(line)
  local b = byte(line, 1)
  if b == 32 or b == 9 or b == 11 or b == 12 or b == 13 then
    local i, n = 2, #line
    while i <= n and space_byte(byte(line, i)) do
      i = i + 1
    end
    return sub(line, i)
  end
  return line
end

local function leading_spaces(line)
  local i, n = 1, #line
  while i <= n and byte(line, i) == 32 do
    i = i + 1
  end
  return i - 1
end

local function is_four_spaces(line)
  return byte(line, 1) == 32 and byte(line, 2) == 32 and byte(line, 3) == 32 and byte(line, 4) == 32
end

local function is_closing_fence(line, fbyte, flen)
  local i, n = 1, #line
  while i <= n and space_byte(byte(line, i)) do
    i = i + 1
  end
  if i + flen - 1 > n then
    return false
  end
  for k = 0, flen - 1 do
    if byte(line, i + k) ~= fbyte then
      return false
    end
  end
  i = i + flen
  while i <= n do
    local c = byte(line, i)
    if c ~= 96 and c ~= 126 then
      break
    end
    i = i + 1
  end
  while i <= n do
    if not space_byte(byte(line, i)) then
      return false
    end
    i = i + 1
  end
  return true
end

-- The lines of an item whose text starts `indent` columns in, from line `i`.
local function collect_item(lines, i, first, indent)
  local sub_lines, sn = { first }, 1
  local j = i + 1
  while lines[j] do
    local lj = lines[j]
    if is_blank(lj) then
      local k = j
      while lines[k] and is_blank(lines[k]) do
        k = k + 1
      end
      if not lines[k] or leading_spaces(lines[k]) < indent then
        break
      end
      sn = sn + 1
      sub_lines[sn] = ""
    elseif leading_spaces(lj) >= indent then
      sn = sn + 1
      sub_lines[sn] = sub(lj, indent + 1)
    else
      break
    end
    j = j + 1
  end
  return sub_lines, j
end

local function blocks_put(out, rows)
  local n = #out
  for k = 1, #rows do
    out[n + k] = rows[k]
  end
end

-- Lays out `lines`, which follow line `base` of the document, at most `limit` wide. The second
-- result is the widest piece that can't be broken.
function blocks(lines, base, limit, opts, depth, top)
  depth = depth or 0
  local out, longest, i = {}, 0, 1
  local nlines = #lines
  local obsidian = opts.obsidian
  local reflow = opts.reflow
  local prose_limit = min(limit, opts.prose)

  while i <= nlines do
    local line = lines[i]
    local src = base + i
    if top and obsidian and i == 1 and byte(line, 1) == 45 and match(line, "^%-%-%-%s*$") then
      local last = front_matter_end(lines)
      if last then
        blocks_put(out, property_rows(lines, last, src, limit))
        i = last + 1
        goto continue
      end
    end

    local first = first_byte(line)
    if not first or (first <= 13 and is_blank(line)) then
      if #out > 0 and #out[#out] > 0 then
        out[#out + 1] = { src = src }
      end
      i = i + 1
      goto continue
    end

    if first == 96 or first == 126 then
      local fence = fence_of(line)
      if fence then
        local fbyte, flen = byte(fence, 1), #fence
        i = i + 1
        while i <= nlines and not is_closing_fence(lines[i], fbyte, flen) do
          out[#out + 1] = { { lines[i], hl = CODE_BLOCK_HL }, src = base + i }
          i = i + 1
        end
        i = i + 1
        goto continue
      end
    end

    if reflow and is_four_spaces(line) and (i == 1 or is_blank(lines[i - 1]) or is_four_spaces(lines[i - 1])) then
      out[#out + 1] = { { line, hl = CODE_BLOCK_HL }, src = src }
      i = i + 1
      goto continue
    end

    if first == 35 then
      local hashes, title = match(line, "^ ? ? ?(#+)%s+(.-)%s*$")
      if hashes and #hashes <= 6 then
        local level = #hashes
        if obsidian and level <= 2 and #out > 0 and #out[#out] > 0 then
          out[#out + 1] = { src = src }
        end
        local rows, unb = heading(gsub(title, "%s+#+$", ""), level, limit, src, opts)
        blocks_put(out, rows)
        if unb and unb > longest then
          longest = unb
        end
        i = i + 1
        goto continue
      end
    end

    if (first == 45 or first == 42 or first == 95) and is_rule(line) then
      out[#out + 1] = { { rep_rule("─", prose_limit), hl = BORDER_HL }, src = src }
      i = i + 1
      goto continue
    end

    if first == 43 then
      local grid_end = M.grid_table(lines, i)
      if grid_end then
        local rows, unb = grid_rows(vim.list_slice(lines, i, grid_end), src - 1, limit, opts)
        blocks_put(out, rows)
        if unb and unb > longest then
          longest = unb
        end
        i = grid_end + 1
        goto continue
      end
    end

    local pipe_end, header = M.pipe_table(lines, i)
    if pipe_end then
      local rows, unb = pipe_rows(lines, i, pipe_end, header, base, limit, opts)
      blocks_put(out, rows)
      if unb and unb > longest then
        longest = unb
      end
      i = pipe_end + 1
      goto continue
    end

    if first == 62 then
      if obsidian then
        local kind, _, rest = callout_of(line)
        if kind then
          local group = callout_groups[kind] or "Note"
          local title = rest ~= "" and rest or title_of(kind)
          local fg, bg = "DocviewCallout" .. group, "DocviewCallout" .. group .. "Bg"
          local body, cfence = {}, nil
          i = i + 1
          while lines[i] and match(lines[i], "^%s*>") do
            local text = (gsub(lines[i], "^%s*>%s?", ""))
            if cfence then
              body[#body + 1] = text
              if is_closing_fence(text, byte(cfence, 1), #cfence) then
                cfence = nil
              end
            else
              local opened = fence_of(text)
              if opened then
                cfence = opened
                body[#body + 1] = text
              elseif callout_of(lines[i]) then
                break
              else
                body[#body + 1] = text
              end
            end
            i = i + 1
          end
          local title_rows = wrap(segments(callout_icon(group) .. " " .. title, opts, fg), limit, src)
          for r = 1, #title_rows do
            local row = title_rows[r]
            row.line_hl = bg
            for s = 1, #row do
              add_hl(row[s], "DocviewHeadingBold")
            end
          end
          title_rows[#title_rows + 1] = { src = src, line_hl = bg }
          local rows = title_rows
          local body_rows = blocks(body, src, limit, opts, depth)
          for r = 1, #body_rows do
            local row = body_rows[r]
            row.line_hl = bg
            rows[#rows + 1] = row
          end
          blocks_put(out, rows)
          goto continue
        end
      end
      if match(line, "^ ? ? ?>") then
        local sub_lines = {}
        while lines[i] and match(lines[i], "^ ? ? ?>") do
          sub_lines[#sub_lines + 1] = gsub(lines[i], "^ *> ?", "")
          i = i + 1
        end
        local rows, unb = blocks(sub_lines, src - 1, limit - 2, opts, depth)
        blocks_put(out, prefixed(rows, QUOTE_BAR, QUOTE_BAR))
        if unb and unb > longest then
          longest = unb
        end
        goto continue
      end
    end

    if byte(line, 1) == 91 and byte(line, 2) == 94 then
      local note, note_text = match(line, "^%[%^([^%]%s]+)%]:%s*(.*)$")
      if note then
        local sub_lines, after = collect_item(lines, i, note_text, 4)
        local label = "[" .. note .. "] "
        local lw = width(label)
        local rows = blocks(sub_lines, src - 1, limit - lw, opts, depth)
        if #rows == 0 then
          -- An empty definition still shows that it exists, like a non-empty one.
          rows = { {} }
        end
        blocks_put(out, prefixed(rows, { label, hl = { "@markup.link" } }, { rep_space(lw) }))
        i = after
        goto continue
      end
    end

    local marker, indent = list_marker(line)
    if marker then
      local sub_lines, after = collect_item(lines, i, sub(line, indent + 1), indent)
      local mb = #marker == 1 and byte(marker, 1)
      local bullet = (mb == 45 or mb == 42 or mb == 43) and BULLETS[depth % 3 + 1] or marker
      local s1 = sub_lines[1]
      if byte(s1, 1) == 91 and byte(s1, 3) == 93 then
        local box = match(s1, "^%[([ xX])%]%s")
        if box then
          bullet, sub_lines[1] = box == " " and "☐" or "☑", sub(s1, 5)
        end
      end
      local bw = width(bullet)
      local rows, unbreakable = blocks(sub_lines, src - 1, limit - bw - 1, opts, depth + 1)
      if #rows == 0 then
        -- A marker with nothing after it still shows its bullet.
        rows = { {} }
      end
      local w = bw + 1
      blocks_put(out, prefixed(rows, { bullet .. " ", hl = { "@markup.list.markdown" } }, { rep_space(w) }))
      local total_unb = (unbreakable or 0) + w
      if total_unb > longest then
        longest = total_unb
      end
      i = after
      goto continue
    end

    if find(line, " │ ", 1, true) then
      -- A row of a spreadsheet, already lined up in columns.
      out[#out + 1] = { { line }, src = src }
      i = i + 1
      goto continue
    end

    -- A paragraph, up to a blank line or something else.
    local p1 = reflow and strip_lead(line) or line
    local para, pn, level = nil, 1, nil
    i = i + 1
    while not is_blank(lines[i]) do
      local l = lines[i]
      local lb1 = byte(l, 1)
      if lb1 == 61 and match(l, "^=+%s*$") then
        level = 1
        i = i + 1
        break
      elseif lb1 == 45 and match(l, "^%-%-+%s*$") then
        level = 2
        i = i + 1
        break
      end
      local lfirst = first_byte(l)
      if ((lfirst == 96 or lfirst == 126) and fence_of(l))
        or (lfirst == 35 and match(l, "^ ? ? ?#+%s"))
        or (lfirst == 62 and match(l, "^ ? ? ?>"))
        or ((lfirst == 45 or lfirst == 42 or lfirst == 95) and is_rule(l))
        or find(l, " │ ", 1, true)
        or (lfirst == 43 and M.grid_table(lines, i))
        or M.pipe_table(lines, i)
        or ((lfirst == 45 or lfirst == 42 or lfirst == 43) and match(l, "^ ? ? ?[%-*+] %S"))
        or (not reflow and list_marker(l)) then
        break
      end
      if not para then
        para = { p1 }
      end
      pn = pn + 1
      para[pn] = reflow and strip_lead(l) or l
      i = i + 1
    end
    local text = para and concat(para, "\n", 1, pn) or p1
    if level then
      if obsidian and #out > 0 and #out[#out] > 0 then
        out[#out + 1] = { src = src }
      end
      local rows, unb = heading(gsub(text, "\n", " "), level, limit, src, opts)
      blocks_put(out, rows)
      if unb and unb > longest then
        longest = unb
      end
    else
      local rows, unb = wrap(segments(text, opts), prose_limit, src)
      blocks_put(out, rows)
      if unb and unb > longest then
        longest = unb
      end
    end
    ::continue::
  end
  while #out > 0 and #out[#out] == 0 do
    out[#out] = nil
  end
  return out, longest
end

local shells = {}
for name in ("bash sh shell zsh fish console shellsession shell-session terminal powershell ps1 pwsh"):gmatch("%S+") do
  shells[name] = true
end
local shell_keywords = {}
for kw in ("if then else fi for while do done case esac function"):gmatch("%S+") do
  shell_keywords[kw] = true
end

--- Which lines of a shell code block are commands to type, as `{ typed }` with the length of a
--- prompt that is there already ("$ "); false for comments, output and continued lines. Nil
--- when the block isn't commands but a script, or another language.
function M.prompts(code, language)
  if not shells[language:lower()] then
    return
  end
  local shown = false -- "$ " marks the commands; the rest is their output
  for _, line in ipairs(code) do
    shown = shown or line:match("^%s*[$%%] +%S") ~= nil
  end
  local out, continued = {}, false
  for k, line in ipairs(code) do
    local text = vim.trim(line)
    local typed = line:match("^%s*([$%%] +)%S")
    if not shown then
      local word = text:match("^[%a_]+")
      local quotes = select(2, text:gsub("\\.", ""):gsub('"', "")) % 2 == 1
        or select(2, text:gsub("\\.", ""):gsub('"[^"]*"', ""):gsub("'", "")) % 2 == 1
      local comment = text:sub(1, 1) == "#"
      if text:match("^#!") or text:find("<<", 1, true) or text:match("%(%)%s*{?$") or text:match("^[})]")
        or (quotes and not comment)
        or (word and shell_keywords[word])
      then
        return
      end
      out[k] = text ~= "" and not comment and not continued and { typed = 0 }
    else
      out[k] = typed and not continued and { typed = #typed } or false
    end
    continued = text:match("[\\`]$") ~= nil and text:sub(1, 1) ~= "#"
  end
  return out
end

M.list_marker = list_marker
M.front_matter_end = front_matter_end

--- A table, `lines`, as rows of segments at most `max` wide, and how wide it is.
function M.table_rows(lines, max)
  local indent = #lines[1]:match("^ *")
  local obs = obsidian_enabled()
  local rows = blocks(dedent(lines), 0, math.max(20, max - indent),
    { prose = 100, reflow = true, html = true, obsidian = obs, wiki = obs, __pool = { n = 0 } })
  local widest = 0
  for _, row in ipairs(rows) do
    table.insert(row, 1, { (" "):rep(indent) })
    widest = math.max(widest, row_width(row))
  end
  return rows, widest
end

--- Lays out the Markdown `lines` at most `opts.width` columns wide, and text outside of
--- tables at most 100. With `opts.reflow`, line breaks within paragraphs are only there
--- because the converter wrapped them.
--- Returns the lines; their highlights as `{ row, col, end_col, hl, url, priority }`, counting
--- from 0, and a line-background mark as `{ row, line = group }`; and for each line the one
--- it comes from, and whether it starts a heading.
function M.render(lines, opts)
  local limit = max(20, opts.width)
  local obsidian = opts.obsidian
  if obsidian == nil then
    obsidian = obsidian_enabled()
  end
  if obsidian then
    local clean
    local nlines = #lines
    for i = 1, nlines do
      local line = lines[i]
      local fixed = line
      local ln = #fixed
      if ln > 0 and byte(fixed, ln) == 13 then
        fixed = sub(fixed, 1, ln - 1)
      end
      if i == 1 and byte(fixed, 1) == 239 and byte(fixed, 2) == 187 and byte(fixed, 3) == 191 then
        fixed = sub(fixed, 4)
      end
      if fixed ~= line then
        clean = clean or vim.list_extend({}, lines)
        clean[i] = fixed
      end
    end
    if clean then
      lines = clean
    end
  end
  local rows = blocks(lines, 0, limit,
    { prose = min(limit, 100), reflow = opts.reflow, obsidian = obsidian, __pool = { n = 0 } }, 0, true)
  local nrows = #rows
  local out = tnew(nrows, 0)
  local marks = tnew(nrows * 2, 0)
  local src = tnew(nrows, 0)
  local headings = tnew(nrows, 0)
  local parts = {}
  local mn = 0
  for r = 1, nrows do
    local row = rows[r]
    local r0 = r - 1
    local row_mn = mn
    local rlen = #row
    local text
    if rlen == 1 then
      -- A line of one piece, which is most of them: no table.concat.
      local seg = row[1]
      text = seg[1]
      local tlen = #text
      if tlen > 0 then
        local hl = seg.hl
        if hl and hl ~= EMPTY_HL then
          for k = 1, #hl do
            mn = mn + 1
            marks[mn] = { r0, 0, tlen, hl = hl[k], priority = 100 + k }
          end
        end
        local url = seg.url
        if url and has_scheme(url) then
          mn = mn + 1
          marks[mn] = { r0, 0, tlen, url = url, priority = 100 }
        end
      end
    elseif rlen == 0 then
      text = ""
    else
      local col = 0
      for s = 1, rlen do
        local seg = row[s]
        local st = seg[1]
        local last = col + #st
        if last > col then
          local hl = seg.hl
          if hl and hl ~= EMPTY_HL then
            for k = 1, #hl do
              mn = mn + 1
              marks[mn] = { r0, col, last, hl = hl[k], priority = 100 + k }
            end
          end
          local url = seg.url
          if url and has_scheme(url) then
            mn = mn + 1
            marks[mn] = { r0, col, last, url = url, priority = 100 }
          end
        end
        parts[s], col = st, last
      end
      text = concat(parts, "", 1, rlen)
    end
    local len = #text
    if len > 0 and space_byte(byte(text, len)) then
      local trimmed = len - 1
      while trimmed > 0 and space_byte(byte(text, trimmed)) do
        trimmed = trimmed - 1
      end
      text = sub(text, 1, trimmed)
      -- Trailing spaces are gone, so highlights can't reach into them.
      for j = row_mn + 1, mn do
        local m = marks[j]
        if m[3] > trimmed then
          m[3] = trimmed
        end
      end
    end
    out[r] = text
    if row.line_hl then
      mn = mn + 1
      marks[mn] = { r0, line = row.line_hl }
    end
    src[r], headings[r] = row.src or 1, row.heading or false
  end
  return out, marks, src, headings
end

return M
