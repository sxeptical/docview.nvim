-- Reads the Markdown converters write and lays it out as plain text: wrapped to a width, with
-- box-drawn tables and the markup gone. Nothing here touches a buffer; docview.style shows
-- the result, and uses the same parsing to hide markup in the Markdown being edited.
--
-- A laid-out row is a list of segments, `{ text, hl = { groups }, url = "…" }`, plus `src`,
-- the number of the line it comes from.
local M = {}

local BORDER = "DocviewBorder"

-- Bytes at which M.inline has something to do; a string without them is plain text. The
-- table is much faster to test in a byte loop than a Lua pattern is to search with.
local SPECIAL_OLD, SPECIAL_NEW = {}, {}
for _, b in ipairs({ 92, 96, 42, 95, 126, 91, 33, 60, 38, 10, 36 }) do
  SPECIAL_OLD[b] = true
  SPECIAL_NEW[b] = true
end
SPECIAL_NEW[35] = true -- #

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
  local byte, special = string.byte, special_for(opts)
  for i = 1, #s do
    if special[byte(s, i)] then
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
    local b = line:byte(i)
    if b ~= 32 and b ~= 9 then
      return b
    end
    i = i + 1
  end
end

-- Most tokens have no highlight of their own, and tokens are made by the thousand: share
-- one empty list, and copy it before adding a highlight.
local EMPTY_HL = {}
local function add_hl(tok, hl)
  local list = tok.hl
  if list == EMPTY_HL or not list then
    tok.hl = { hl }
  else
    list[#list + 1] = hl
  end
end

local width_cache, width_cached = {}, 0

local function width(s)
  local w = width_cache[s]
  if w ~= nil then
    return w
  end
  w = s:find("[\128-\255\t]") and vim.fn.strdisplaywidth(s) or #s
  if #s <= 32 and width_cached < 8192 then
    width_cache[s], width_cached = w, width_cached + 1
  end
  return w
end
M.width = width

-- Inline markup --------------------------------------------------------------------------

local entities = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = "\194\160" }

local function entity(src, pos)
  local name = src:match("^&(%w+);", pos)
  if name and entities[name] then
    return entities[name], pos + #name + 1
  end
  local hex, num = src:match("^&#[xX](%x+);", pos), src:match("^&#(%d+);", pos)
  local code = hex and tonumber(hex, 16) or tonumber(num or "")
  if code and code > 31 and code < 0x110000 then
    return vim.fn.nr2char(code, 1), pos + #(hex or num) + (hex and 3 or 2)
  end
end

-- End of the code span starting at `pos`, and how many backticks mark it.
local function code_span(src, pos)
  local ticks = src:match("^`+", pos)
  local from = pos + #ticks
  while true do
    local s, e = src:find("`+", from)
    if not s then
      return nil, #ticks
    end
    if e - s + 1 == #ticks then
      return e, #ticks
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
local function closing(src, pos, open, close)
  local depth, i = 0, pos
  while i <= #src do
    local c = src:sub(i, i)
    if c == "\\" then
      i = i + 1
    elseif c == "`" then
      local e, ticks = code_span(src, i)
      i = e or (i + ticks - 1)
    elseif open == "(" and (c == '"' or c == "'") and src:sub(i - 1, i - 1):match("%s") then
      -- A link title, which may hold the parenthesis that ends the link.
      local j = i + 1
      while j <= #src do
        local d = src:sub(j, j)
        if d == "\\" then
          j = j + 2
        elseif d == c then
          break
        else
          j = j + 1
        end
      end
      i = j
    elseif c == open then
      depth = depth + 1
    elseif c == close then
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
  local len = b < 0xE0 and 2 or (b < 0xF0 and 3 or 4)
  if i + len - 1 > #s then
    return
  end
  local cp = b % 32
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

function M.inline(src, opts)
  opts = opts or {}
  local toks, delims = {}, {}
  local function push(s, e, text, hl, url)
    if e >= s then
      local text = text or src:sub(s, e)
      local list = hl and { hl } or EMPTY_HL
      local pool = opts.__pool
      local tok
      if pool and pool.n > 0 then
        tok = pool[pool.n]
        pool[pool.n], pool.n = nil, pool.n - 1
        tok.s, tok.e, tok.text, tok.hl, tok.url, tok.label = s, e, text, list, url, nil
      else
        tok = { s = s, e = e, text = text, hl = list, url = url }
      end
      toks[#toks + 1] = tok
    end
  end
  -- The tokens of `src:sub(s, e)`, within a link.
  local function nested(s, e, hl, url)
    if s > e then
      return
    end
    local text = src:sub(s, e)
    if not has_inline(text, opts) then
      toks[#toks + 1] = { s = s, e = e, text = text, hl = hl and { hl } or EMPTY_HL, url = url }
      return
    end
    for _, tok in ipairs(M.inline(text, opts)) do
      tok.s, tok.e, tok.url = tok.s + s - 1, tok.e + s - 1, url or tok.url
      if hl then
        add_hl(tok, hl)
      end
      toks[#toks + 1] = tok
    end
  end

local function wiki_link(src, pos, embed)
  local from = pos + (embed and 3 or 2)
  local close = src:find("]]", from, true)
  if not close then
    return
  end
  local inner = src:sub(from, close - 1)
  if opts.edit then
    -- Keep the source text that is shown; only the brackets (and a target before an
    -- alias) are hidden, so conceal never has to stand in for several characters.
    if embed then
      push(pos, from - 1, "")
      local name = inner:match("^([^|]*)")
      push(from, from + #name - 1, nil, "DocviewWikiLink")
      if from + #name <= close - 1 then
        push(from + #name, close - 1, "")
      end
    else
      local bar = inner:find("|", 1, true)
      if bar then
        push(pos, from + bar - 1, "")
        push(from + bar, close - 1, nil, "DocviewWikiLink")
      else
        push(pos, from - 1, "")
        push(from, close - 1, nil, "DocviewWikiLink")
      end
    end
    push(close, close + 1, "")
    return close + 1
  end
  local display
  if embed then
    display = inner:match("^([^|#]*)")
  else
    local target, alias = inner:match("^(.-)|(.*)$")
    target = target or inner
    if alias == "" then
      alias = nil
    end
    if target:sub(1, 1) == "#" then
      display = target:sub(2)
    else
      display = alias or target:gsub("#", " > ")
    end
  end
  push(pos, pos + (embed and 2 or 1), "")
  push(from, close - 1, display, "DocviewWikiLink")
  push(close, close + 1, "")
  return close + 1
end

  -- `[text](url "title")` or `![alt](url)` with its bracket at `open`; returns its end.
  local function link(pos, open)
    local close = closing(src, open, "[", "]")
    if not close then
      return
    end
    local image = open > pos
    if src:sub(close + 1, close + 1) == "(" then
      local last = closing(src, close + 1, "(", ")")
      if last then
        local dest = vim.trim(src:sub(close + 2, last - 1))
        local url = dest:match("^<(.-)>") or dest:match("^%S*")
        -- Pandoc's attributes (the size of an image) right after it.
        local attrs = opts.edit and src:match("^%b{}", last + 1)
        last = last + (attrs and #attrs or 0)
        local tags = opts.obsidian
        opts.obsidian = false
        if image and not opts.edit then
          push(pos, open, "[image" .. (close > open + 1 and ": " or ""), "@markup.link")
          nested(open + 1, close - 1, "@markup.link")
          push(close, last, "]", "@markup.link")
        else
          push(pos, open, "")
          nested(open + 1, close - 1, "@markup.link.label", not image and url or nil)
          push(close, last, "")
          if image and close == open + 1 then
            toks[#toks].label = "[image]"
          end
        end
        opts.obsidian = tags
        return last
      end
    end
    local note = not image and src:match("^%^([^%]%s]+)%]", open + 1)
    if note then
      push(open, open + 1, opts.edit and "" or "[", "@markup.link")
      -- In the source only the brackets go: ^1 still tells it from a number.
      if opts.edit then
        toks[#toks].e = open
        push(open + 1, open + 1)
      end
      push(open + 2, close - 1, nil, "@markup.link")
      push(close, close, opts.edit and "" or "]", "@markup.link")
      return close
    end
    if opts.treesitter and not image and src:sub(open + 1, close - 1):find("%S") then
      push(open, open, "")
      nested(open + 1, close - 1)
      push(close, close, "")
      return close
    end
  end

  local pos, nsrc = 1, #src
  local byte, special = string.byte, special_for(opts)
  while pos <= nsrc do
    -- Scanned by byte: Lua's pattern matcher is much slower here than this loop.
    local at = pos
    while at <= nsrc do
      if special[byte(src, at)] then
        break
      end
      at = at + 1
    end
    push(pos, at - 1)
    pos = at
    local c = src:sub(pos, pos)
    local done -- last byte of what was recognised here
    if c == "\\" then
      local nxt = src:sub(pos + 1, pos + 1)
      if nxt == "\n" then
        push(pos, pos + 1, "\n")
        done = pos + 1
      elseif nxt:match("%p") then
        push(pos, pos, "")
        push(pos + 1, pos + 1)
        done = pos + 1
      end
    elseif c == "\n" then
      local prev = toks[#toks]
      local hard = not opts.reflow or (prev and prev.text:match("  $"))
      push(pos, pos, hard and "\n" or " ")
      done = pos
    elseif c == "`" then
      local e, ticks = code_span(src, pos)
      if e then
        -- One space inside each end is part of the markup: `` `x` ``.
        local inner = src:sub(pos + ticks, e - ticks)
        local pad = inner:match("^ .* $") and inner:find("%S") and 1 or 0
        pad = opts.edit and 0 or pad
        push(pos, pos + ticks - 1 + pad, "")
        push(pos + ticks + pad, e - ticks - pad, nil, "@markup.raw.markdown_inline")
        toks[#toks].hl[2] = "DocviewInlineCode"
        if opts.reflow and toks[#toks].text:find("\n") then
          toks[#toks].text = toks[#toks].text:gsub("\n", " ")
        end
        push(e - ticks + 1 - pad, e, "")
        done = e
      else
        push(pos, pos + ticks - 1)
        done = pos + ticks - 1
      end
    elseif c == "$" then
      -- Math keeps its source. "$5 and $6" is none: a space comes before the second $.
      local e = select(2, src:find("^%$%$.-%$%$", pos)) or select(2, src:find("^%$[^%s$][^$]-%$", pos))
        or select(2, src:find("^%$[^%s$]%$", pos))
      if e and not src:sub(e - 1, e - 1):match("%s") and not src:sub(e + 1, e + 1):match("%d") then
        push(pos, e)
        done = e
      end
    elseif c == "<" then
      local url = src:match("^<(%a[%w+.-]+:[^%s<>]*)>", pos)
      local mail = not url and src:match("^<([^%s<>@]+@[^%s<>]+)>", pos)
      local br = not opts.edit and src:match("^<[bB][rR]%s*/?>", pos)
      if url or mail then
        done = pos + #(url or mail) + 1
        push(pos, pos, "")
        push(pos + 1, done - 1, nil, "@markup.link.url", url or ("mailto:" .. mail))
        push(done, done, "")
      elseif br then
        done = pos + #br - 1
        push(pos, done, "\n")
      elseif opts.html then
        local tag, name = src:match("^(</?(%a%w*)[^<>]*>)", pos)
        name = name and name:lower()
        local comment = src:match("^<!%-%-.-%-%->", pos)
        if comment then
          done = pos + #comment - 1
          push(pos, done, "")
        elseif name and html_tags[name] then
          done = pos + #tag - 1
          push(pos, done, "")
          if name == "img" then
            local alt = tag:match('%salt%s*=%s*"([^"]+)"') or tag:match("%salt%s*=%s*'([^']+)'")
            local label = alt and ("[image: %s]"):format(alt) or "[image]"
            if opts.edit then
              toks[#toks].label = label
            else
              toks[#toks].text, toks[#toks].hl = label, { "@markup.link" }
            end
          elseif html_styles[name] and tag:sub(2, 2) ~= "/" then
            -- What it applies to, up to its end.
            local from, to = src:lower():find("</" .. name .. ">", done + 1, true)
            if from then
              nested(done + 1, from - 1, html_styles[name])
              push(from, to, "")
              done = to
            end
          end
        end
      end
    elseif c == "&" then
      local text, e = entity(src, pos)
      if text then
        push(pos, e, text)
        done = e
      end
    elseif c == "[" then
      if (opts.obsidian or opts.wiki) and src:byte(pos + 1) == 91 then
        done = wiki_link(src, pos, false)
      end
      if not done then
        done = link(pos, pos)
      end
    elseif c == "!" then
      if (opts.obsidian or opts.wiki) and src:byte(pos + 1) == 91 and src:byte(pos + 2) == 91 then
        done = wiki_link(src, pos, true)
      else
        done = src:sub(pos + 1, pos + 1) == "[" and link(pos, pos + 1) or nil
      end
    elseif c == "#" and opts.obsidian then
      local e = tag_end(src, pos)
      if e then
        push(pos, pos, "")
        push(pos + 1, e, "\194\160" .. src:sub(pos + 1, e) .. "\194\160", "DocviewTag")
        done = e
      end
    elseif c == "*" or c == "_" or c == "~" then
      local code = src:byte(pos)
      local n = 1
      while src:byte(pos + n) == code do
        n = n + 1
      end
      local before = pos > 1 and src:byte(pos - 1) or 32
      local after = src:byte(pos + n) or 32
      local left = not space_byte(after) and (not punct_byte(after) or space_byte(before) or punct_byte(before))
      local right = not space_byte(before) and (not punct_byte(before) or space_byte(after) or punct_byte(after))
      local open, close = left, right
      if c == "_" then
        open = left and (not right or punct_byte(before))
        close = right and (not left or punct_byte(after))
      end
      -- `low` and `high` are the first and last marker still there for a closer (which
      -- takes them from the left) and an opener (which takes them from the right).
      delims[#delims + 1] =
        { c = c, n = n, low = #toks + 1, high = #toks + n, open = open, close = close }
      for i = pos, pos + n - 1 do
        push(i, i)
      end
      done = pos + n - 1
    end
    if not done and pos <= #src then
      push(pos, pos)
      done = pos
    end
    pos = (done or pos) + 1
  end

  -- Pair up the emphasis marks, innermost first.
  local function opener_for(ci)
    local closer = delims[ci]
    for oi = ci - 1, 1, -1 do
      local o = delims[oi]
      if o.c == closer.c and o.open and o.low <= o.high then
        local clash = (o.close or closer.open) and (o.n + closer.n) % 3 == 0 and (o.n % 3 ~= 0 or closer.n % 3 ~= 0)
        if closer.c == "~" then
          local n = o.high - o.low + 1
          clash = n ~= closer.high - closer.low + 1 or n > 2 or (n == 1 and not opts.treesitter)
        end
        if not clash then
          return oi
        end
      end
    end
  end
  for ci, closer in ipairs(delims) do
    while closer.close and closer.low <= closer.high do
      local oi = opener_for(ci)
      if not oi then
        break
      end
      local o = delims[oi]
      local use = (o.high - o.low >= 1 and closer.high - closer.low >= 1) and 2 or 1
      local hl = closer.c == "~" and "@markup.strikethrough" or use == 2 and "@markup.strong" or "@markup.italic"
      local from, to = o.high - use + 1, closer.low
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
        delims[i].low = delims[i].high + 1
      end
      o.high, closer.low = o.high - use, closer.low + use
    end
  end
  return toks
end

local function segments(src, opts, hl)
  if src == "" then
    return {}
  end
  if not has_inline(src, opts) then
    return { { src, hl = hl and { hl } } }
  end
  local toks = M.inline(src, opts)
  local segs = {}
  for _, tok in ipairs(toks) do
    if tok.text ~= "" then
      if hl then
        add_hl(tok, hl)
      end
      segs[#segs + 1] = { tok.text, hl = tok.hl, url = tok.url }
    end
  end
  local pool = opts.__pool
  if pool then
    for _, tok in ipairs(toks) do
      pool.n = pool.n + 1
      pool[pool.n] = tok
    end
  end
  return segs
end

-- Wrapping -------------------------------------------------------------------------------

local function row_width(row)
  local w = 0
  for _, seg in ipairs(row) do
    w = w + width(seg[1])
  end
  return w
end

-- Adds text to a row, joining it to the last segment when that looks the same.
local function add(row, text, like)
  local last = row[#row]
  if last and last.like == like and like then
    last[1] = last[1] .. text
  else
    row[#row + 1] = { text, hl = like and like.hl, url = like and like.url, like = like }
  end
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

-- Scratch lists for the word being assembled, used by one wrap call at a time (wrapping is
-- never re-entered) so words don't allocate a table each.
local word, word_like, word_w = {}, {}, {}

local function wrap(segs, max, src)
  if max == math.huge then
    -- Measuring a table cell: nothing can wrap, so the word/space state machine is wasted.
    local simple = true
    for _, seg in ipairs(segs) do
      if seg[1]:find("[\n\t]") then
        simple = false
        break
      end
    end
    if simple then
      local row, longest = { src = src }, 0
      for _, seg in ipairs(segs) do
        local text = seg[1]
        add(row, text, seg)
        for run in text:gmatch("[^ ]+") do
          local w = width(run)
          if w > longest then
            longest = w
          end
        end
      end
      return { row }, longest
    end
  end
  local rows, row, used = {}, { src = src }, 0
  local word_n, word_width = 0, 0
  local space, space_at, longest = nil, nil, 0

  local function newline()
    rows[#rows + 1] = row
    row, used = { src = src }, 0
  end
  local function flush()
    if word_n == 0 then
      return
    end
    if word_width > longest then
      longest = word_width
    end
    local gap = space and used > 0 and (space == " " and 1 or width(space)) or 0
    if used > 0 and used + gap + word_width > max then
      newline()
      gap = 0
    end
    if gap > 0 then
      local last = row[#row]
      if last and last.like == space_at then
        last[1] = last[1] .. space
      else
        row[#row + 1] = { space, hl = space_at.hl, url = space_at.url, like = space_at }
      end
      used = used + gap
    end
    for k = 1, word_n do
      local text, like, w = word[k], word_like[k], word_w[k]
      if used + w <= max then
        local last = row[#row]
        if last and last.like == like then
          last[1] = last[1] .. text
        else
          row[#row + 1] = { text, hl = like.hl, url = like.url, like = like }
        end
        used = used + w
      else
        -- A word too long for the line: cut it between characters.
        local i, n = 1, #text
        while i <= n do
          local b = text:byte(i)
          local len = 1
          if b >= 0xC0 and b < 0xE0 then
            len = 2
          elseif b >= 0xE0 and b < 0xF0 then
            len = 3
          elseif b >= 0xF0 then
            len = 4
          end
          if i + len - 1 > n then
            len = 1
          end
          local char = text:sub(i, i + len - 1)
          local cw = char_width(char)
          if used > 0 and used + cw > max then
            newline()
          end
          add(row, char, like)
          used = used + cw
          i = i + len
        end
      end
    end
    word_n, word_width, space, space_at = 0, 0, nil, nil
  end

  for _, seg in ipairs(segs) do
    local text = seg[1]
    if text:find("\t", 1, true) then
      text = (text:gsub("\t", "    "))
    end
    local n, pos = #text, 1
    while pos <= n do
      local b = text:byte(pos)
      if b == 10 then
        flush()
        newline()
        space, space_at, pos = nil, nil, pos + 1
      elseif b == 32 then
        flush()
        local e = pos + 1
        while e <= n and text:byte(e) == 32 do
          e = e + 1
        end
        if not space then
          space, space_at = e - pos == 1 and " " or text:sub(pos, e - 1), seg
        end
        pos = e
      else
        -- The run up to the next space or newline, and what it holds.
        local start, at, nonascii, wide = pos, pos, false, false
        while at <= n do
          local c = text:byte(at)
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
        local run = text:sub(start, at - 1)
        pos = at
        if not nonascii then
          local rw = #run
          word_n = word_n + 1
          word[word_n], word_like[word_n], word_w[word_n] = run, seg, rw
          word_width = word_width + rw
        elseif wide then
          -- May hold wide characters, which can be broken between.
          local i, rn = 1, #run
          while i <= rn do
            local c = run:byte(i)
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
            local char = run:sub(i, i + len - 1)
            local cw = char_width(char)
            local b2, b3 = run:byte(i + 1), run:byte(i + 2)
            -- Closing punctuation stays with the text before it.
            local no_break = (c == 0xE3 and b2 == 0x80 and (b3 == 0x81 or b3 == 0x82))
              or (c == 0xEF and b2 == 0xBC)
            if cw > 1 and not no_break then
              flush()
            end
            word_n = word_n + 1
            word[word_n], word_like[word_n], word_w[word_n] = char, seg, cw
            word_width = word_width + cw
            i = i + len
          end
        else
          local rw = width(run)
          word_n = word_n + 1
          word[word_n], word_like[word_n], word_w[word_n] = run, seg, rw
          word_width = word_width + rw
        end
      end
    end
  end
  flush()
  if #row > 0 or #rows == 0 then
    newline()
  end
  return rows, longest
end

-- Tables ---------------------------------------------------------------------------------

-- Positions of the column dividers of a pipe table's row; an escaped \| is text.
function M.pipes(line)
  local found, pos = {}, 1
  while true do
    pos = line:find("[\\|]", pos)
    if not pos then
      return found
    end
    if line:sub(pos, pos) == "|" then
      found[#found + 1] = pos
      pos = pos + 1
    else
      pos = pos + 2
    end
  end
end

--- Whether `line` separates a pipe table's header from its rows.
function M.is_separator(line)
  return line:find("|", 1, true) ~= nil and line:find("%-") ~= nil and line:match("^[%s:|%-]+$") ~= nil
end

--- The cells of a pipe table's row as `{ first, last }` byte ranges, without the dividers.
function M.pipe_cells(line)
  local bounds = M.pipes(line)
  local cells = {}
  if not line:match("^%s*|") then
    table.insert(bounds, 1, 0)
  end
  if not line:match("|%s*$") or bounds[#bounds] ~= #line:match("^(.-)%s*$") then
    bounds[#bounds + 1] = #line + 1
  end
  for i = 1, #bounds - 1 do
    cells[i] = { bounds[i] + 1, bounds[i + 1] - 1 }
  end
  return cells
end

local function alignment(dashes)
  local l, r = dashes:match("^%s*:") ~= nil, dashes:match(":%s*$") ~= nil
  return l and r and "center" or r and "right" or "left"
end

--- How columns are aligned, from the separator under a pipe table's header.
function M.pipe_aligns(separator)
  return vim.tbl_map(function(cell)
    return alignment(separator:sub(cell[1], cell[2]))
  end, M.pipe_cells(separator))
end

--- The last line of the pipe table starting at `first`, and whether it has a header; nil
--- when there is none. Rows of pipes without a separator (the built-in Word reader's
--- tables) count when both ends are pipes.
function M.pipe_table(lines, first)
  local line = lines[first]
  if not line:find("|", 1, true) or #M.pipes(line) == 0 then
    return
  end
  local header = lines[first + 1] ~= nil and M.is_separator(lines[first + 1])
    and #M.pipe_cells(lines[first + 1]) == #M.pipe_cells(lines[first])
  local function member(line)
    return line and #M.pipes(line) > 0 and (header or line:match("^%s*|.*|%s*$") ~= nil)
  end
  if not member(lines[first]) then
    return
  end
  local last = first
  while member(lines[last + 1]) do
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

-- How wide columns get, sharing `avail`: what fits stays as wide as its text, and the rest
-- share what is left, without breaking words while there is room for them.
local function share(natural, words, avail)
  local widths, total = {}, 0
  for c, w in ipairs(natural) do
    total = total + w
    widths[c] = w
  end
  if total <= avail then
    return widths
  end
  local left = avail
  for c in ipairs(natural) do
    widths[c] = math.min(natural[c], 3)
    left = left - widths[c]
  end
  local function grow(limit)
    while left > 0 do
      local pick
      for c, w in ipairs(widths) do
        if w < limit[c] and (not pick or w < widths[pick]) then
          pick = c
        end
      end
      if not pick then
        return
      end
      widths[pick], left = widths[pick] + 1, left - 1
    end
  end
  local limit = {}
  for c = 1, #words do
    limit[c] = math.min(words[c], 24)
  end
  grow(limit)
  grow(natural)
  return widths
end

-- Draws a table. `rows[r][c]` is a function giving a cell's rows of segments at a width, and
-- its widest unbreakable piece; `head` is how many rows are the header.
local function draw_table(rows, aligns, head, max, srcs)
  local n = 0
  for _, cells in ipairs(rows) do
    n = math.max(n, #cells)
  end
  local natural, words, measured = {}, {}, {}
  for c = 1, n do
    natural[c], words[c] = 1, 1
  end
  for r, cells in ipairs(rows) do
    measured[r] = {}
    for c = 1, n do
      if cells[c] then
        local content, longest = cells[c](math.huge)
        words[c] = math.max(words[c], longest or 0)
        local widest = 1
        for _, row in ipairs(content) do
          widest = math.max(widest, row_width(row))
        end
        natural[c] = math.max(natural[c], widest)
        measured[r][c] = { content, widest }
      end
    end
  end
  local widths = share(natural, words, max - 3 * n - 1)

  local out = {}
  local function rule(chars, src)
    local parts = {}
    for c, w in ipairs(widths) do
      parts[c] = chars[2]:rep(w + 2)
    end
    out[#out + 1] = { { chars[1] .. table.concat(parts, chars[3]) .. chars[4], hl = { BORDER } }, src = src }
  end

  local drawn, tall = {}, false
  for r, cells in ipairs(rows) do
    local height, contents = 1, {}
    for c = 1, n do
      local measured_cell = measured[r][c]
      if cells[c] and not (measured_cell and widths[c] >= measured_cell[2]) then
        contents[c] = cells[c](widths[c])
      else
        contents[c] = measured_cell and measured_cell[1] or {}
      end
      height = math.max(height, #contents[c])
    end
    drawn[r] = { contents = contents, height = height }
    -- Rows of several lines need something between them to tell them apart.
    tall = tall or (height > 1 and r > head)
  end
  -- Wrapped at words, text may not need all of its column.
  for c = 1, n do
    widths[c] = 1
    for _, d in ipairs(drawn) do
      for _, row in ipairs(d.contents[c]) do
        widths[c] = math.max(widths[c], row_width(row))
      end
    end
  end

  rule({ "╭", "─", "┬", "╮" }, srcs[1])
  for r, d in ipairs(drawn) do
    for h = 1, d.height do
      local line = { { "│ ", hl = { BORDER } }, src = srcs[r] }
      for c = 1, n do
        local content = d.contents[c][h] or {}
        local gap = math.max(0, widths[c] - row_width(content))
        local before = aligns[c] == "right" and gap or aligns[c] == "center" and math.floor(gap / 2) or 0
        line[#line + 1] = { (" "):rep(before) }
        for _, seg in ipairs(content) do
          if r <= head then
            local hl = { "@markup.strong" }
            local extra = seg.hl
            if extra then
              for k = 1, #extra do
                hl[#hl + 1] = extra[k]
              end
            end
            line[#line + 1] = { seg[1], hl = hl, url = seg.url }
          else
            line[#line + 1] = seg
          end
        end
        line[#line + 1] = { (" "):rep(gap - before) }
        line[#line + 1] = { c < n and " │ " or " │", hl = { BORDER } }
      end
      out[#out + 1] = line
    end
    if r == head and r < #drawn then
      rule(tall and { "╞", "═", "╪", "╡" } or { "├", "─", "┼", "┤" }, srcs[r])
    elseif r < #drawn and tall and r > head then
      rule({ "├", "─", "┼", "┤" }, srcs[r])
    end
  end
  rule({ "╰", "─", "┴", "╯" }, srcs[#srcs])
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
  local first = first_byte(line)
  if not first or not (first == 45 or first == 42 or first == 43 or first == 40
    or (first >= 48 and first <= 57) or (first >= 65 and first <= 90) or (first >= 97 and first <= 122)) then
    return
  end
  local indent, marker, gap = line:match("^( ? ? ?)([%-*+])(%s+)%S")
  if not marker then
    indent, marker, gap = line:match("^( ? ? ?)(%(?%w+[.)])(%s+)%S")
    -- Numbers, single letters and roman numerals; "Mr. Smith" and "e.g. this" are text.
    local id = marker and marker:match("%w+")
    if not id or not (id:match("^%d+$") and #id < 10 or id:match("^%a$") or id:match("^[ivxlc]+$")) then
      marker = line:match("^ ? ? ?([%-*+])%s*$")
      indent, gap = "", " "
      if not marker then
        return
      end
    end
  end
  return marker, #indent + #marker + math.min(#gap, 4)
end

local function fence_of(line)
  local first = first_byte(line)
  if first ~= 96 and first ~= 126 then
    return
  end
  return line:match("^%s*(```+)[^`]*$") or line:match("^%s*(~~~+)")
end
M.fence_of = fence_of

-- Puts `first` before the first row and `rest` before the others.
local function prefixed(rows, first, rest)
  for i, row in ipairs(rows) do
    table.insert(row, 1, { i == 1 and first[1] or rest[1], hl = (i == 1 and first or rest).hl })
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
        segs[#segs + 1] = { unquote(item), hl = { "DocviewPropertyValue" } }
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

local function heading(text, level, max, src, opts)
  local hl = ("@markup.heading.%d.markdown"):format(level)
  local segs = segments(text, opts, hl)
  if opts.obsidian and level <= 2 then
    for _, seg in ipairs(segs) do
      seg.hl[#seg.hl + 1] = "DocviewHeadingBold"
    end
  end
  local rows = wrap(segs, math.min(max, opts.prose), src)
  if level <= 2 then
    local w = 0
    for _, row in ipairs(rows) do
      w = math.max(w, row_width(row))
    end
    rows[#rows + 1] = { { (level == 1 and "━" or "─"):rep(w), hl = { hl } }, src = src }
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

local function pipe_rows(lines, header, base, max, opts)
  local rows, srcs, aligns = {}, {}, {}
  for r, line in ipairs(lines) do
    if header and r == 2 then
      aligns = M.pipe_aligns(line)
    else
      local cells = {}
      for c, cell in ipairs(M.pipe_cells(line)) do
        local segs = segments(vim.trim(line:sub(cell[1], cell[2])), opts)
        cells[c] = function(w)
          return wrap(segs, w, base + r)
        end
      end
      rows[#rows + 1], srcs[#srcs + 1] = cells, base + r
    end
  end
  -- Pandoc gives a table without a header an empty one.
  if header and lines[1]:match("^[%s|]*$") and #rows > 1 then
    table.remove(rows, 1)
    table.remove(srcs, 1)
    header = false
  end
  return draw_table(rows, aligns, header and 1 or 0, max, srcs)
end

-- Lays out `lines`, which follow line `base` of the document, at most `max` wide. The second
-- result is the widest piece that can't be broken.
function blocks(lines, base, max, opts, depth, top)
  depth = depth or 0
  local out, longest, i = {}, 0, 1
  local function put(rows, unbreakable)
    local n = #out
    for k = 1, #rows do
      out[n + k] = rows[k]
    end
    longest = math.max(longest, unbreakable or 0)
  end
  local function blank(line)
    if line == nil then
      return true
    end
    local b = line:byte(1)
    if b == nil then
      return true
    end
    if b ~= 32 and b ~= 9 and b ~= 11 and b ~= 12 and b ~= 13 then
      return false
    end
    return line:match("^%s*$") ~= nil
  end
  local function strip(line)
    local b = line:byte(1)
    if b == 32 or b == 9 or b == 11 or b == 12 or b == 13 then
      return (line:gsub("^%s+", ""))
    end
    return line
  end
  -- The lines of an item whose text starts `indent` columns in, from line `i`.
  local function item(first, indent)
    local sub = { first }
    local j = i + 1
    while lines[j] do
      local spaces = #lines[j]:match("^ *")
      if blank(lines[j]) then
        local k = j
        while lines[k] and blank(lines[k]) do
          k = k + 1
        end
        if not lines[k] or #lines[k]:match("^ *") < indent then
          break
        end
        sub[#sub + 1] = ""
      elseif spaces >= indent then
        sub[#sub + 1] = lines[j]:sub(indent + 1)
      else
        break
      end
      j = j + 1
    end
    return sub, j
  end

  while i <= #lines do
    local line = lines[i]
    local src = base + i
    local first = first_byte(line)
    local obsidian = opts.obsidian
    if top and obsidian and i == 1 and line:match("^%-%-%-%s*$") then
      local last = front_matter_end(lines)
      if last then
        put(property_rows(lines, last, src, max))
        i = last + 1
        goto continue
      end
    end
    local fence = fence_of(line)
    local hashes, title
    if first == 35 then
      hashes, title = line:match("^ ? ? ?(#+)%s+(.-)%s*$")
    end
    local grid_end = M.grid_table(lines, i)
    local pipe_end, header = nil, nil
    if not grid_end then
      pipe_end, header = M.pipe_table(lines, i)
    end
    local marker, indent = list_marker(line)
    local note, note_text
    if line:byte(1) == 91 and line:byte(2) == 94 then
      note, note_text = line:match("^%[%^([^%]%s]+)%]:%s*(.*)$")
    end

    if blank(line) then
      if #out > 0 and #out[#out] > 0 then
        out[#out + 1] = { src = src }
      end
      i = i + 1
    elseif fence then
      i = i + 1
      while lines[i] and not (lines[i]:match("^%s*" .. fence:gsub("%p", "%%%0")) and lines[i]:match("^%s*[`~]+%s*$")) do
        put({ { { lines[i], hl = { "@markup.raw.block.markdown" } }, src = base + i } })
        i = i + 1
      end
      i = i + 1
    elseif opts.reflow and line:match("^    ") and (i == 1 or blank(lines[i - 1]) or lines[i - 1]:match("^    ")) then
      put({ { { line, hl = { "@markup.raw.block.markdown" } }, src = src } })
      i = i + 1
    elseif hashes and #hashes <= 6 then
      local level = #vim.trim(hashes)
      if opts.obsidian and level <= 2 and #out > 0 and #out[#out] > 0 then
        out[#out + 1] = { src = src }
      end
      put(heading(title:gsub("%s+#+$", ""), #hashes, max, src, opts))
      i = i + 1
    elseif is_rule(line) then
      put({ { { ("─"):rep(math.min(max, opts.prose)), hl = { BORDER } }, src = src } })
      i = i + 1
    elseif grid_end then
      put(grid_rows(vim.list_slice(lines, i, grid_end), src - 1, max, opts))
      i = grid_end + 1
    elseif pipe_end then
      put(pipe_rows(vim.list_slice(lines, i, pipe_end), header, src - 1, max, opts))
      i = pipe_end + 1
    elseif first == 62 and obsidian and callout_of(line) then
      local kind, _, rest = callout_of(line)
      local group = callout_groups[kind] or "Note"
      local title = rest ~= "" and rest or title_of(kind)
      local fg, bg = "DocviewCallout" .. group, "DocviewCallout" .. group .. "Bg"
      local body, fence = {}, nil
      i = i + 1
      while lines[i] and lines[i]:match("^%s*>") do
        local text = (lines[i]:gsub("^%s*>%s?", ""))
        if fence then
          body[#body + 1] = text
          if text:match("^%s*[`~]+%s*$") and vim.trim(text):sub(1, #fence) == fence then
            fence = nil
          end
        else
          local opened = fence_of(text)
          if opened then
            fence = opened
            body[#body + 1] = text
          elseif callout_of(lines[i]) then
            break
          else
            body[#body + 1] = text
          end
        end
        i = i + 1
      end
      local title_rows = wrap(segments(callout_icon(group) .. " " .. title, opts, fg), max, src)
      for _, row in ipairs(title_rows) do
        row.line_hl = bg
        for _, seg in ipairs(row) do
          seg.hl[#seg.hl + 1] = "DocviewHeadingBold"
        end
      end
      title_rows[#title_rows + 1] = { src = src, line_hl = bg }
      local rows = title_rows
      for _, row in ipairs(blocks(body, src, max, opts, depth)) do
        row.line_hl = bg
        rows[#rows + 1] = row
      end
      put(rows)
    elseif first == 62 and line:match("^ ? ? ?>") then
      local sub = {}
      while lines[i] and lines[i]:match("^ ? ? ?>") do
        sub[#sub + 1] = lines[i]:gsub("^ *> ?", "")
        i = i + 1
      end
      local bar = { "▌ ", hl = { BORDER } }
      put(prefixed(blocks(sub, src - 1, max - 2, opts, depth), bar, bar))
    elseif note then
      local sub, after = item(note_text, 4)
      local label = ("[%s] "):format(note)
      local rows = blocks(sub, src - 1, max - #label, opts, depth)
      if #rows == 0 then
        -- An empty definition still shows that it exists, like a non-empty one.
        rows = { {} }
      end
      put(prefixed(rows, { label, hl = { "@markup.link" } }, { (" "):rep(#label) }))
      i = after
    elseif marker then
      local sub, after = item(line:sub(indent + 1), indent)
      local bullet = marker:match("^[%-*+]$") and ({ "•", "◦", "▪" })[depth % 3 + 1] or marker
      local box = sub[1]:match("^%[([ xX])%]%s")
      if box then
        bullet, sub[1] = box == " " and "☐" or "☑", sub[1]:sub(5)
      end
      local rows, unbreakable = blocks(sub, src - 1, max - width(bullet) - 1, opts, depth + 1)
      if #rows == 0 then
        -- A marker with nothing after it still shows its bullet.
        rows = { {} }
      end
      local w = width(bullet) + 1
      put(prefixed(rows, { bullet .. " ", hl = { "@markup.list.markdown" } }, { (" "):rep(w) }), (unbreakable or 0) + w)
      i = after
    elseif line:find(" │ ", 1, true) then
      -- A row of a spreadsheet, already lined up in columns.
      put({ { { line }, src = src } })
      i = i + 1
    else
      -- A paragraph, up to a blank line or something else.
      local para, level = { opts.reflow and strip(line) or line }, nil
      i = i + 1
      while not blank(lines[i]) do
        local l = lines[i]
        level = l:match("^=+%s*$") and 1 or l:match("^%-%-+%s*$") and 2
        if level then
          i = i + 1
          break
        end
        local lfirst = first_byte(l)
        if fence_of(l) or (lfirst == 35 and l:match("^ ? ? ?#+%s")) or (lfirst == 62 and l:match("^ ? ? ?>"))
          or is_rule(l) or l:find(" │ ", 1, true)
          or M.grid_table(lines, i) or M.pipe_table(lines, i)
          or (lfirst and (lfirst == 45 or lfirst == 42 or lfirst == 43) and l:match("^ ? ? ?[%-*+] %S"))
          or (not opts.reflow and list_marker(l)) then
          break
        end
        para[#para + 1] = opts.reflow and strip(l) or l
        i = i + 1
      end
      local text = #para == 1 and para[1] or table.concat(para, "\n")
      if level then
        if opts.obsidian and #out > 0 and #out[#out] > 0 then
          out[#out + 1] = { src = src }
        end
        put(heading(text:gsub("\n", " "), level, max, src, opts))
      else
        put(wrap(segments(text, opts), math.min(max, opts.prose), src))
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
        or vim.tbl_contains({ "if", "then", "else", "fi", "for", "while", "do", "done", "case", "esac", "function" }, word)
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

--- A table, `lines`, as rows of segments at most `max` wide, and how wide it is.
function M.table_rows(lines, max)
  local indent = #lines[1]:match("^ *")
  local rows = blocks(dedent(lines), 0, math.max(20, max - indent),
    { prose = 100, reflow = true, html = true, __pool = { n = 0 } })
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
  local max = math.max(20, opts.width)
  local obsidian = opts.obsidian
  if obsidian == nil then
    obsidian = obsidian_enabled()
  end
  if obsidian then
    local clean
    for i, line in ipairs(lines) do
      local fixed = line
      if fixed:byte(-1) == 13 then
        fixed = fixed:sub(1, -2)
      end
      if i == 1 and fixed:byte(1) == 239 and fixed:byte(2) == 187 and fixed:byte(3) == 191 then
        fixed = fixed:sub(4)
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
  local rows = blocks(lines, 0, max,
    { prose = math.min(max, 100), reflow = opts.reflow, obsidian = obsidian, __pool = { n = 0 } }, 0, true)
  local out, marks, src, headings, lens = {}, {}, {}, {}, {}
  local mn = 0
  for r, row in ipairs(rows) do
    local text
    if #row == 1 and row[1] then
      -- A line of one piece, which is most of them: no table.concat.
      local seg = row[1]
      text = seg[1]
      if #text > 0 then
        local hl = seg.hl
        if hl then
          for k = 1, #hl do
            mn = mn + 1
            marks[mn] = { r - 1, 0, #text, hl = hl[k], priority = 100 + k }
          end
        end
        if seg.url and seg.url:match("^%a[%w+.-]+:") then
          mn = mn + 1
          marks[mn] = { r - 1, 0, #text, url = seg.url, priority = 100 }
        end
      end
    else
      local parts, col = {}, 0
      for _, seg in ipairs(row) do
        local last = col + #seg[1]
        if last > col then
          local hl = seg.hl
          if hl then
            for k = 1, #hl do
              mn = mn + 1
            marks[mn] = { r - 1, col, last, hl = hl[k], priority = 100 + k }
            end
          end
          if seg.url and seg.url:match("^%a[%w+.-]+:") then
            mn = mn + 1
          marks[mn] = { r - 1, col, last, url = seg.url, priority = 100 }
          end
        end
        parts[#parts + 1], col = seg[1], last
      end
      text = table.concat(parts)
    end
    local len = #text
    if len > 0 then
      local b = text:byte(len)
      if b == 32 or (b >= 9 and b <= 13) then
        text = (text:gsub("%s+$", ""))
      end
    end
    out[r] = text
    lens[r] = #text
    if row.line_hl then
      mn = mn + 1
      marks[mn] = { r - 1, line = row.line_hl }
    end
    src[r], headings[r] = row.src or 1, row.heading or false
  end
  -- Trailing spaces are gone, so highlights can't reach into them.
  for _, mark in ipairs(marks) do
    if not mark.line then
      mark[3] = math.min(mark[3], lens[mark[1] + 1])
    end
  end
  return out, marks, src, headings
end

return M
