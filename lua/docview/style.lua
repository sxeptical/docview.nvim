-- How the Markdown of a document looks.
--
-- The text view can't be edited, so it shows the document laid out by docview.markdown:
-- real text, wrapped to the window and laid out again when that changes. Edit mode has to
-- keep the Markdown in the buffer, so there the markup is hidden (except on the cursor's
-- line) and tables are drawn over it, or in place of it while the cursor is elsewhere when
-- their lines are too long for that. Markdown files get the same as edit mode. All of it only use Neovim's own extmarks and conceal, and
-- work the same whether treesitter or the old syntax files highlight the buffer.
local markdown = require("docview.markdown")
local winopts = require("docview.winopts")

local M = {}

local set_extmark = vim.api.nvim_buf_set_extmark
local strdisplaywidth = vim.fn.strdisplaywidth
local str_find, str_sub, str_byte, str_char, str_rep = string.find, string.sub, string.byte, string.char, string.rep
local tbl_concat = table.concat
local math_max, math_min, math_floor = math.max, math.min, math.floor
local list_wins, win_get_buf = vim.api.nvim_list_wins, vim.api.nvim_win_get_buf

local SHOW_WINOPTS = { wrap = false, list = false, spell = false }
local EDIT_FILE_WINOPTS = { linebreak = true, breakindent = true, conceallevel = 2, concealcursor = "" }
local EDIT_DOC_WINOPTS = { wrap = true, linebreak = true, breakindent = true, conceallevel = 2, concealcursor = "" }
local BULLETS = { "•", "◦", "▪" }
local LEGACY_CALLOUTS = {
  NOTE = "DiagnosticInfo", TIP = "DiagnosticOk", IMPORTANT = "DiagnosticHint",
  WARNING = "DiagnosticWarn", CAUTION = "DiagnosticError",
}
local ASCII_CHARS = {}
for b = 0, 127 do
  ASCII_CHARS[b] = str_char(b)
end

local function is_rule_line(line, lead, marker)
  local n = 0
  for j = lead + 1, #line do
    local b = str_byte(line, j)
    if b == marker then
      n = n + 1
    elseif b ~= 32 and (b < 9 or b > 13) then
      return false
    end
  end
  return n >= 3
end

local function is_space(b)
  return b == 32 or (b >= 9 and b <= 13)
end

local function is_alnum(b)
  return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
end

local function is_numbered(line, i)
  local n = #line
  while i <= n and is_space(str_byte(line, i)) do
    i = i + 1
  end
  if i <= n and str_byte(line, i) == 40 then
    i = i + 1
  end
  local w_start = i
  while i <= n and is_alnum(str_byte(line, i)) do
    i = i + 1
  end
  if i == w_start or i >= n then
    return false
  end
  local sep = str_byte(line, i)
  return (sep == 46 or sep == 41) and is_space(str_byte(line, i + 1))
end

local function is_closing_fence(line, fc, flen)
  local n = #line
  local i = 1
  while i <= n and is_space(str_byte(line, i)) do
    i = i + 1
  end
  if i > n or str_byte(line, i) ~= fc then
    return false
  end
  local start = i
  while i <= n and str_byte(line, i) == fc do
    i = i + 1
  end
  if i - start < flen then
    return false
  end
  while i <= n do
    local b = str_byte(line, i)
    if b ~= 96 and b ~= 126 then
      break
    end
    i = i + 1
  end
  while i <= n do
    if not is_space(str_byte(line, i)) then
      return false
    end
    i = i + 1
  end
  return true
end

local function find_pipes(line)
  local found, fn = {}, 0
  local i, n = 1, #line
  while i <= n do
    local b = str_byte(line, i)
    if b == 124 then
      fn = fn + 1
      found[fn] = i
      i = i + 1
    elseif b == 92 then
      i = i + 2
    else
      i = i + 1
    end
  end
  return found, fn
end

local function is_separator_line(line)
  local n = #line
  if n == 0 then
    return false
  end
  local has_pipe, has_dash = false, false
  for i = 1, n do
    local b = str_byte(line, i)
    if b == 124 then
      has_pipe = true
    elseif b == 45 then
      has_dash = true
    elseif b ~= 58 and b ~= 32 and (b < 9 or b > 13) then
      return false
    end
  end
  return has_pipe and has_dash
end

local function pipe_cells_from(line, pipes, pn)
  local n = #line
  local s = 1
  while s <= n and is_space(str_byte(line, s)) do
    s = s + 1
  end
  local e = n
  while e >= s and is_space(str_byte(line, e)) do
    e = e - 1
  end
  local cells, cn = {}, 0
  if not (s <= n and str_byte(line, s) == 124) then
    cn = 1
    cells[1] = { 1, pipes[1] - 1 }
  end
  for i = 1, pn - 1 do
    cn = cn + 1
    cells[cn] = { pipes[i] + 1, pipes[i + 1] - 1 }
  end
  if not (e >= 1 and str_byte(line, e) == 124 and pipes[pn] == e) then
    cn = cn + 1
    cells[cn] = { pipes[pn] + 1, n }
  end
  return cells, cn
end

local function cell_width(line, s, e)
  for i = s, e do
    local b = str_byte(line, i)
    if b >= 128 or b == 9 then
      return markdown.width(str_sub(line, s, e))
    end
  end
  return e >= s and (e - s + 1) or 0
end

local function cell_align(line, s, e)
  while s <= e and is_space(str_byte(line, s)) do
    s = s + 1
  end
  while e >= s and is_space(str_byte(line, e)) do
    e = e - 1
  end
  local l = s <= e and str_byte(line, s) == 58
  local r = s <= e and str_byte(line, e) == 58
  return l and r and "center" or r and "right" or "left"
end

M.ns = vim.api.nvim_create_namespace("docview.style")

local BORDER = "DocviewBorder"
local CODE = "DocviewCode"

-- Themes have no colours for these, so they are mixed from the ones for normal text. A theme
-- or config that does define them wins.
local function set_colors()
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  local function mix(amount)
    local out = 0
    for _, unit in ipairs({ 65536, 256, 1 }) do
      local bg, fg = math.floor(normal.bg / unit) % 256, math.floor(normal.fg / unit) % 256
      out = out + math.floor(bg + (fg - bg) * amount + 0.5) * unit
    end
    return out
  end
  local mixed = normal.bg and normal.fg
  local function define(name, color, link)
    color.default = true
    vim.api.nvim_set_hl(0, name, mixed and color or { link = link, default = true })
  end
  define(BORDER, mixed and { fg = mix(0.38) } or {}, "Comment")
  define(CODE, mixed and { bg = mix(0.06) } or {}, "CursorLine")
  define("DocviewInlineCode", mixed and { bg = mix(0.1) } or {}, "CursorLine")
  define("DocviewCodeLabel", mixed and { fg = mix(0.5) } or {}, "Comment")
  vim.api.nvim_set_hl(0, "DocviewPrompt", { link = "String", default = true })

  local function blend(fg, bg, amount)
    local out = 0
    for _, unit in ipairs({ 65536, 256, 1 }) do
      local a, b = math.floor(fg / unit) % 256, math.floor(bg / unit) % 256
      out = out + math.floor(b + (a - b) * amount + 0.5) * unit
    end
    return out
  end
  local function fg_of(link)
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = link, link = false })
    return ok and hl and hl.fg or nil
  end
  local function link(name, group)
    vim.api.nvim_set_hl(0, name, { link = group, default = true })
  end
  link("DocviewProperty", "Title")
  link("DocviewPropertyKey", "Comment")
  link("DocviewPropertyValue", "Normal")
  vim.api.nvim_set_hl(0, "DocviewHeadingBold", { bold = true, default = true })
  local wiki
  for _, name in ipairs({ "@markup.link.label", "@markup.link", "Underlined", "Identifier" }) do
    wiki = fg_of(name)
    if wiki then
      break
    end
  end
  if wiki then
    vim.api.nvim_set_hl(0, "DocviewWikiLink", { fg = wiki, underline = true, default = true })
  else
    link("DocviewWikiLink", "Underlined")
  end
  local tag = fg_of("Special")
  if tag and normal.bg then
    vim.api.nvim_set_hl(0, "DocviewTag", { fg = tag, bg = blend(tag, normal.bg, 0.16), default = true })
  else
    link("DocviewTag", "Special")
  end
  local callouts = {
    Note = "DiagnosticInfo", Tip = "DiagnosticOk", Important = "DiagnosticHint",
    Warning = "DiagnosticWarn", Caution = "DiagnosticError",
  }
  for name, group in pairs(callouts) do
    link("DocviewCallout" .. name, group)
    local fg = fg_of(group)
    if fg and normal.bg then
      vim.api.nvim_set_hl(0, "DocviewCallout" .. name .. "Bg",
        { bg = blend(fg, normal.bg, 0.12), default = true })
    else
      link("DocviewCallout" .. name .. "Bg", "CursorLine")
    end
  end
end
set_colors()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("docview.style.colors", { clear = true }),
  callback = set_colors,
})

local group = vim.api.nvim_create_augroup("docview.style", { clear = true })

local function obsidian()
  local dv = package.loaded["docview"]
  local md = dv and dv.config and dv.config.markdown
  return not md or md.obsidian ~= false
end

function M.enabled()
  return require("docview").config.style_markdown
end

-- Columns for text in the narrowest window showing `buf`. Floating ones (a picker's preview
-- of an open file) only count without another.
local function text_width(buf)
  local least, floating
  local wins = list_wins()
  for i = 1, #wins do
    local win = wins[i]
    if win_get_buf(win) == buf then
      local info = vim.fn.getwininfo(win)[1]
      local width = info.width - info.textoff
      if vim.api.nvim_win_get_config(win).relative == "" then
        if not least or width < least then
          least = width
        end
      else
        if not floating or width < floating then
          floating = width
        end
      end
    end
  end
  return least or floating or vim.o.columns
end

-- Calls `fn` again once the window has been drawn: its number column may be wider by then.
local function after_redraw(buf, fn)
  vim.schedule(function()
    if vim.api.nvim_buf_is_valid(buf) and vim.fn.bufwinid(buf) ~= -1 then
      vim.cmd.redraw()
      fn()
    end
  end)
end

-- Text view ------------------------------------------------------------------------------

---@class docview.Text
---@field lines string[] the Markdown
---@field reflow? boolean see docview.markdown's render
---@field width? number the width it is laid out for
---@field src? number[] the Markdown line each line of the buffer comes from
---@field headings? boolean[] which lines of the buffer start a heading

---@type table<number, docview.Text>
local texts = {}

---@class docview.Edit
---@field width? number the width its tables are drawn for
---@field tables { [1]: number, [2]: number }[] first and last lines of tables another drawing
---  can replace
---@field match? number the line a picker's preview is about, which shows its source
---@field open? number the first line of the one the cursor is in, which shows its source

---@type table<number, docview.Edit>
local edits = {}

-- Buffers whose namespace may hold marks, so an empty one doesn't need clearing.
local has_marks = {}

-- Puts the Markdown `lines`, laid out `width` columns wide, in `buf`.
local function fill_buffer(buf, lines, width, reflow)
  local out, marks, src, headings = markdown.render(lines, { width = width, reflow = reflow })
  if not vim.bo[buf].modifiable then
    vim.bo[buf].modifiable = true
  end
  if has_marks[buf] then
    vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
    has_marks[buf] = false
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, out)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  -- Neighbouring highlights (and a link's address and label) of the same kind are one mark.
  local ns = M.ns
  local opts, line_opts = {}, {}
  local row, col, last, hl, url, priority, any
  for i = 1, #marks do
    local mark = marks[i]
    local mline = mark.line
    if mline then
      if row then
        opts.end_col, opts.hl_group, opts.url, opts.priority = last, hl, url, priority
        set_extmark(buf, ns, row, col, opts)
        row = nil
      end
      line_opts.line_hl_group = mline
      set_extmark(buf, ns, mark[1], 0, line_opts)
      any = true
    else
      local m2, m3 = mark[2], mark[3]
      if m3 > m2 then
        local m1, mhl, murl, mpri = mark[1], mark.hl, mark.url, mark.priority
        if row == m1 and col == m2 and last == m3
          and (not hl or not mhl or hl == mhl)
          and (not url or not murl or url == murl) then
          -- The same range and kind: its highlight and its address can be one mark. Marks of
          -- different groups stay separate: Neovim combines their attributes.
          hl = hl or mhl
          local p1, p2 = priority or 0, mpri or 0
          priority = p1 > p2 and p1 or p2
          url = url or murl
        elseif row == m1 and last == m2 and hl == mhl and url == murl and priority == mpri then
          last = m3
        else
          if row then
            opts.end_col, opts.hl_group, opts.url, opts.priority = last, hl, url, priority
            set_extmark(buf, ns, row, col, opts)
            any = true
          end
          row, col, last = m1, m2, m3
          hl, url, priority = mhl, murl, mpri
        end
      end
    end
  end
  if row then
    opts.end_col, opts.hl_group, opts.url, opts.priority = last, hl, url, priority
    set_extmark(buf, ns, row, col, opts)
    any = true
  end
  if any then
    has_marks[buf] = true
  end
  return src, headings
end

--- Shows the Markdown `lines` in a picker's preview buffer.
function M.preview(buf, lines, reflow)
  local width = text_width(buf)
  fill_buffer(buf, lines, width, reflow)
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  after_redraw(buf, function()
    -- Unless the buffer shows something else by now.
    if text_width(buf) ~= width and vim.api.nvim_buf_get_changedtick(buf) == tick then
      fill_buffer(buf, lines, text_width(buf), reflow)
    end
  end)
end

-- Lays the text out for the width of its windows, unless it already is. They stay at the
-- same place in the document.
local function layout(buf)
  local text = texts[buf]
  local width = text and text_width(buf)
  if not text or width == text.width then
    return
  end
  local places, old = {}, text.src
  -- A line as the Markdown line it comes from and how many lines into that it is.
  local function place(lnum)
    local first = lnum
    while first > 1 and old[first - 1] == old[lnum] do
      first = first - 1
    end
    return { src = old[lnum], offset = lnum - first }
  end
  if old then
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
      local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
      places[win] = { top = place(view.topline), cursor = place(view.lnum), col = view.col }
    end
  end
  text.width = width
  text.src, text.headings = fill_buffer(buf, text.lines, width, text.reflow)
  local function find(p)
    local srcs = text.src
    local n = #srcs
    local target = p.src
    if n == 0 or not target then
      return 1
    end
    local lo, hi = 1, n
    while lo < hi do
      local mid = math_floor((lo + hi) * 0.5)
      if srcs[mid] < target then
        lo = mid + 1
      else
        hi = mid
      end
    end
    if srcs[lo] and srcs[lo] >= target then
      local src_val, last = srcs[lo], lo
      local limit = lo + p.offset
      while srcs[last + 1] == src_val and last < limit do
        last = last + 1
      end
      return last
    end
    return #srcs
  end
  for win, p in pairs(places) do
    vim.api.nvim_win_call(win, function()
      vim.fn.winrestview({ topline = find(p.top), lnum = find(p.cursor), col = p.col, leftcol = 0 })
    end)
  end
end

local function jump_heading(buf, step)
  local headings = texts[buf] and texts[buf].headings or {}
  local target = vim.api.nvim_win_get_cursor(0)[1]
  for _ = 1, vim.v.count1 do
    local lnum = target + step
    while headings[lnum] == false do
      lnum = lnum + step
    end
    if headings[lnum] then
      target = lnum
    end
  end
  vim.cmd("normal! m'")
  vim.api.nvim_win_set_cursor(0, { target, 0 })
end

local heading_keys = { ["]]"] = 1, ["[["] = -1 }

local stop

--- Shows the Markdown `lines` in the text view `buf`, until `M.stop(buf)`.
function M.show(buf, lines, reflow)
  buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
  stop(buf, true)
  -- Not "markdown": this no longer is, so its highlighting and language servers would be wrong.
  if vim.bo[buf].filetype ~= "docview" then
    vim.bo[buf].filetype = "docview"
  end
  texts[buf] = { lines = lines, reflow = reflow }
  -- Everything is already wrapped; what is still wider (code, spreadsheets) scrolls sideways.
  winopts.claim(buf, SHOW_WINOPTS)
  layout(buf)
  after_redraw(buf, function()
    layout(buf)
  end)
  for key, step in pairs(heading_keys) do
    vim.keymap.set("n", key, function()
      jump_heading(buf, step)
    end, { buffer = buf, silent = true, desc = step > 0 and "Next heading" or "Previous heading" })
  end
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = buf,
    callback = function()
      layout(buf)
    end,
  })
end

vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
  group = group,
  callback = vim.schedule_wrap(function()
    for buf in pairs(texts) do
      if vim.api.nvim_buf_is_valid(buf) and vim.fn.bufwinid(buf) ~= -1 then
        layout(buf)
      end
    end
    for buf, edit in pairs(edits) do
      if vim.api.nvim_buf_is_valid(buf) and vim.fn.bufwinid(buf) ~= -1 and text_width(buf) ~= edit.width then
        M.decorate(buf)
      end
    end
  end),
})

-- Edit mode ------------------------------------------------------------------------------

-- The tokens of inline texts that have markup to hide; false for the others. Typing changes
-- one line at a time, so nearly all are known already.
local token_caches, cached = { {}, {}, {}, {} }, 0
-- The bytes M.inline() reacts to: a string without them is plain text.
local function needs_inline(s)
  for i = 1, #s do
    local b = str_byte(s, i)
    if b == 92 or b == 96 or b == 42 or b == 95 or b == 126 or b == 91 or b == 60 or b == 38 then
      return true
    end
  end
  return false
end
local function lead_spaces(s)
  local n = 0
  while str_byte(s, n + 1) == 32 do
    n = n + 1
  end
  return n
end
local function tokens(text, treesitter, modern)
  if modern == nil then
    modern = obsidian()
  end
  local idx = (treesitter and 2 or 0) + (modern and 1 or 0) + 1
  local cache = token_caches[idx]
  local hit = cache[text]
  if hit ~= nil then
    return hit
  end
  if not needs_inline(text) then
    return false
  end
  if cached > 5000 then
    token_caches, cached = { {}, {}, {}, {} }, 0
    cache = token_caches[idx]
  end
  local toks, any = markdown.inline(text, { edit = true, treesitter = treesitter, html = true, wiki = modern }), false
  for i = 1, #toks do
    local tok = toks[i]
    if tok.text ~= str_sub(text, tok.s, tok.e) then
      any = true
      break
    end
  end
  hit = any and toks or false
  cache[text], cached = hit, cached + 1
  return hit
end

-- The characters of a string, as UTF-8 pieces (one byte for ASCII).
local function chars_of(s)
  local out, i = {}, 1
  while i <= #s do
    local b = s:byte(i)
    local len = b < 0x80 and 1 or b < 0xE0 and 2 or b < 0xF0 and 3 or 4
    out[#out + 1] = s:sub(i, i + len - 1)
    i = i + len
  end
  return out
end

-- The characters of a cell with its markup gone, aligned and as wide as it was.
local function cell_chars(toks, text, align)
  local chars, hls = {}, {}
  for _, tok in ipairs(toks) do
    local hl = tok.hl[1] or "Normal"
    for _, char in ipairs(chars_of(tok.text)) do
      chars[#chars + 1], hls[#hls + 1] = char, hl
    end
  end
  local gap = vim.fn.strchars(text) - #chars
  local before = align == "right" and gap or align == "center" and math.floor(gap / 2) or 0
  return chars, hls, gap + #chars, before
end

-- Tables as virtual lines, as `{ lines, width }`.
local drawn_cache, drawn_count = {}, 0
local function drawn_table(lines, first, last, max)
  local key = max .. "\n" .. tbl_concat(lines, "\n", first, last)
  local cached_tbl = drawn_cache[key]
  if not cached_tbl then
    if drawn_count > 500 then
      drawn_cache, drawn_count = {}, 0
    end
    local rows, width = markdown.table_rows(vim.list_slice(lines, first, last), max)
    local vlines = {}
    for r = 1, #rows do
      local row = rows[r]
      local chunks = {}
      for k = 1, #row do
        local seg = row[k]
        chunks[k] = { seg[1], seg.hl and #seg.hl > 0 and seg.hl or "Normal" }
      end
      vlines[r] = chunks
    end
    cached_tbl = { width = width, lines = vlines }
    drawn_cache[key] = cached_tbl
    drawn_count = drawn_count + 1
  end
  return cached_tbl
end

-- The colours of GitHub's callouts: > [!NOTE]
local callouts = {
  NOTE = "DiagnosticInfo", ABSTRACT = "DiagnosticInfo", SUMMARY = "DiagnosticInfo", TLDR = "DiagnosticInfo",
  INFO = "DiagnosticInfo", TODO = "DiagnosticInfo", TIP = "DiagnosticOk", HINT = "DiagnosticOk",
  IMPORTANT = "DiagnosticHint", SUCCESS = "DiagnosticOk", CHECK = "DiagnosticOk", DONE = "DiagnosticOk",
  QUESTION = "DiagnosticWarn", HELP = "DiagnosticWarn", FAQ = "DiagnosticWarn", WARNING = "DiagnosticWarn",
  CAUTION = "DiagnosticError", ATTENTION = "DiagnosticWarn", FAILURE = "DiagnosticError", FAIL = "DiagnosticError",
  MISSING = "DiagnosticError", DANGER = "DiagnosticError", ERROR = "DiagnosticError", BUG = "DiagnosticError",
  EXAMPLE = "DiagnosticOk", QUOTE = "DiagnosticInfo", CITE = "DiagnosticInfo",
}

-- Languages of code blocks that say nothing about them.
local plain_languages = { text = true, txt = true, plain = true, plaintext = true }

-- Hiding whole lines came with Neovim 0.11.
local can_replace = vim.fn.has("nvim-0.11") == 1

-- The table among `tables` the cursor is in, if `buf` is the current buffer.
local function table_at_cursor(buf, tables)
  local lnum = edits[buf].match
  if not lnum and vim.api.nvim_get_current_buf() ~= buf then
    return edits[buf].open
  end
  lnum = lnum or vim.api.nvim_win_get_cursor(0)[1]
  for _, t in ipairs(tables) do
    if lnum >= t[1] and lnum <= t[2] then
      return t[1]
    end
  end
end

--- Hides the markup of the Markdown in `buf` and draws its tables.
function M.decorate(buf)
  local edit = edits[buf]
  if not edit or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  local ns = M.ns
  if has_marks[buf] then
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    has_marks[buf] = false
  end
  local wins = list_wins()
  for i = 1, #wins do
    local win = wins[i]
    if win_get_buf(win) == buf and vim.wo[win].diff then
      -- A comparison has to show every change, also to what would be hidden.
      edit.width = text_width(buf)
      return
    end
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local nlines = #lines
  local treesitter = vim.treesitter.highlighter.active[buf] ~= nil
  local modern = obsidian()
  local avail = text_width(buf)
  edit.width, edit.tables = avail, {}

  local match = edit.match
  local function mark(lnum, col, opts)
    if lnum == match and (opts.conceal or opts.conceal_lines) then
      return
    end
    set_extmark(buf, ns, lnum - 1, col, opts)
  end
  local fill_opts = { virt_text = { { "", BORDER } }, virt_text_pos = "inline" }
  local function fill(lnum, col, n, char)
    if n > 0 then
      fill_opts.virt_text[1][1] = str_rep(char, n)
      set_extmark(buf, ns, lnum - 1, col, fill_opts)
    end
  end
  local conceal_opts = { priority = 200 }
  -- Shows bytes first–last of a line as `char`, or not at all.
  local function conceal(lnum, first, last, char, hl)
    if lnum ~= match then
      conceal_opts.end_col, conceal_opts.conceal, conceal_opts.hl_group = last, char or "", char and hl or nil
      set_extmark(buf, ns, lnum - 1, first - 1, conceal_opts)
    end
  end
  -- Colours bytes first–last without hiding them (a whole run of one highlight).
  local hl_opts = { priority = 200 }
  local function color(lnum, first, last, hl)
    if lnum ~= match then
      hl_opts.end_col, hl_opts.hl_group = last, hl
      set_extmark(buf, ns, lnum - 1, first - 1, hl_opts)
    end
  end
  local inline_hl_opts = { priority = 110 }
  local label_virt = { { "", "@markup.link" } }
  local label_opts = { virt_text = label_virt, virt_text_pos = "inline" }
  local strong_opts = { hl_group = "@markup.strong", priority = 110 }
  local comment_opts = { hl_group = "Comment", priority = 110 }
  local conceal_line_opts = { end_col = 0, conceal_lines = "" }
  local h1_virt_opts, h2_virt_opts

  local function inline(lnum, line, first, last)
    local sub = (first == 1 and last == #line) and line or str_sub(line, first, last)
    local toks = tokens(sub, treesitter, modern)
    if not toks then
      return
    end
    local from -- start of a stretch of hidden bytes
    local row = lnum - 1
    for i = 1, #toks do
      local tok = toks[i]
      local t = tok.text
      local s, e = first + tok.s - 1, first + tok.e - 1
      if t == "" then
        from = from or s
      end
      if from and (t ~= "" or e == last) then
        conceal(lnum, from, t ~= "" and s - 1 or e)
        from = nil
      end
      if t ~= "" and not (s + #t - 1 == e and str_find(line, t, s, true) == s) then
        conceal(lnum, s, e, t)
      end
      if tok.label and lnum ~= match then
        label_virt[1][1] = tok.label
        set_extmark(buf, ns, row, s - 1, label_opts)
      end
      local thl = tok.hl
      local nhl = #thl
      if nhl > 0 then
        if thl[2] == "DocviewInlineCode" or (thl[1] == "DocviewInlineCode" and t ~= "") then
          inline_hl_opts.end_col, inline_hl_opts.hl_group = e, "DocviewInlineCode"
          set_extmark(buf, ns, row, s - 1, inline_hl_opts)
        end
        for g = 1, nhl do
          if thl[g] == "DocviewWikiLink" then
            inline_hl_opts.end_col, inline_hl_opts.hl_group = e, "DocviewWikiLink"
            set_extmark(buf, ns, row, s - 1, inline_hl_opts)
          end
        end
      end
    end
  end
  -- Hides the markup of a cell without moving what is after it: what is left takes the place
  -- of the cell's characters one by one. Neovim wraps lines as if nothing was hidden, so
  -- filling the gap with virtual text instead could make them wrap.
  local function draw_cell(lnum, line, cell, align)
    local text = str_sub(line, cell[1], cell[2])
    local toks = tokens(text, treesitter, modern)
    if not toks then
      return
    end
    local ascii = not str_find(text, "[\t\128-\255]")
    if ascii then
      for i = 1, #toks do
        if str_find(toks[i].text, "[\128-\255]") then
          ascii = false
          break
        end
      end
    end
    if not ascii and markdown.width(text) ~= vim.fn.strchars(text) then
      -- Wide characters can't stand in for narrow ones.
      inline(lnum, line, cell[1], cell[2])
      local shown = 0
      for i = 1, #toks do
        shown = shown + markdown.width(toks[i].text)
      end
      fill(lnum, cell[2], markdown.width(text) - shown, " ")
      return
    end
    local pos = cell[1]
    if ascii then
      -- The common case, without a table of characters: the visible text is one string and
      -- the highlight of each token covers a range of it.
      local shown, spans, n, sn = {}, {}, 0, 0
      for i = 1, #toks do
        local tok = toks[i]
        local t = tok.text
        local tl = #t
        if tl > 0 then
          sn = sn + 1
          shown[sn] = t
          spans[sn] = { n + 1, n + tl, tok.hl[1] or "Normal" }
          n = n + tl
        end
      end
      local visible = tbl_concat(shown)
      local gap = #text - n
      local before = align == "right" and gap or align == "center" and math_floor(gap / 2) or 0
      local sp, from, hl = 1, nil, nil
      for i = 1, #text do
        local at = i - before
        local byte = str_byte(text, i)
        local target = at >= 1 and at <= n and str_byte(visible, at) or 32
        local kind = "Normal"
        if at >= 1 and at <= n then
          while sp <= sn and at > spans[sp][2] do
            sp = sp + 1
          end
          if spans[sp] then
            kind = spans[sp][3]
          end
        end
        if target == byte and kind ~= "Normal" then
          if not from or hl ~= kind then
            if from then
              color(lnum, from, pos - 1, hl)
            end
            from, hl = pos, kind
          end
        else
          if from then
            color(lnum, from, pos - 1, hl)
            from = nil
          end
          if target ~= byte or kind ~= "Normal" then
            conceal(lnum, pos, pos, ASCII_CHARS[target] or str_char(target), kind)
          end
        end
        pos = pos + 1
      end
      if from then
        color(lnum, from, pos - 1, hl)
      end
      return
    end
    local raw = chars_of(text)
    local chars, hls, _, before = cell_chars(toks, text, align)
    for i = 1, #raw do
      local char = chars[i - before] or " "
      local kind = hls[i - before] or "Normal"
      if char ~= raw[i] or kind ~= "Normal" then
        conceal(lnum, pos, pos + #raw[i] - 1, char, kind)
      end
      pos = pos + #raw[i]
    end
  end

  local function draw_grid(first, last)
    local grid = markdown.grid(vim.list_slice(lines, first, last))
    for r, row in ipairs(grid) do
      local lnum = first + r - 1
      for pos, char in pairs(row.frame) do
        conceal(lnum, pos, pos, char, BORDER)
      end
      for _, cell in ipairs(row.cells) do
        draw_cell(lnum, lines[lnum], cell, "left")
      end
    end
  end

  -- Neovim doesn't show virtual lines above the first line by itself.
  local function show_above_first()
    local cur_wins = list_wins()
    for i = 1, #cur_wins do
      local win = cur_wins[i]
      if win_get_buf(win) == buf then
        vim.api.nvim_win_call(win, function()
          if vim.fn.line("w0") == 1 then
            vim.fn.winrestview({ topfill = 1 })
          end
        end)
      end
    end
  end

  -- Parses a pipe table with a header starting at `first` in a single pass, keeping its
  -- cells (with width in `cell[3]`) and delimiter positions in 1-based dense arrays.
  local function parse_pipe_table(first)
    local sep_line = lines[first + 1]
    if not sep_line or not is_separator_line(sep_line) then
      return nil
    end
    local h_line = lines[first]
    local h_pipes, h_pn = find_pipes(h_line)
    if h_pn == 0 then
      return nil
    end
    local s_pipes, s_pn = find_pipes(sep_line)
    if s_pn == 0 then
      return nil
    end
    local h_cells, h_cn = pipe_cells_from(h_line, h_pipes, h_pn)
    local s_cells, s_cn = pipe_cells_from(sep_line, s_pipes, s_pn)
    if s_cn ~= h_cn then
      return nil
    end
    local widths = {}
    local cells = { h_cells, s_cells }
    local pipes_map = { h_pipes, s_pipes }
    for c = 1, h_cn do
      local hc, sc = h_cells[c], s_cells[c]
      local w1 = cell_width(h_line, hc[1], hc[2])
      local w2 = cell_width(sep_line, sc[1], sc[2])
      hc[3], sc[3] = w1, w2
      widths[c] = w1 > w2 and w1 or w2
    end
    local last, nrows = first + 1, 2
    while lines[last + 1] do
      local row_line = lines[last + 1]
      if not str_find(row_line, "|", 1, true) then
        break
      end
      local r_pipes, r_pn = find_pipes(row_line)
      if r_pn == 0 then
        break
      end
      last = last + 1
      nrows = nrows + 1
      local r_cells, r_cn = pipe_cells_from(row_line, r_pipes, r_pn)
      cells[nrows], pipes_map[nrows] = r_cells, r_pipes
      for c = 1, r_cn do
        local rc = r_cells[c]
        local w = cell_width(row_line, rc[1], rc[2])
        rc[3] = w
        local prev = widths[c]
        if not prev or w > prev then
          widths[c] = w
        end
      end
    end
    local total = 1
    for c = 1, #widths do
      total = total + widths[c] + 1
    end
    return last, widths, total, cells, pipes_map
  end

  local function draw_pipes(first, last, widths, total, cells, pipes_map)
    local sep_line = lines[first + 1]
    local sep_cells = cells[2]
    local aligns = {}
    for c = 1, #sep_cells do
      aligns[c] = cell_align(sep_line, sep_cells[c][1], sep_cells[c][2])
    end
    -- Lines that wrap can't line up.
    local fits = total <= avail and str_byte(lines[first], 1) == 124
    for r = 1, last - first + 1 do
      local lnum = first + r - 1
      local line, separator = lines[lnum], r == 2
      local pipes = pipes_map[r]
      local npipes = #pipes
      local left_outer = lead_spaces(line) + 1
      local right_outer = #line
      while right_outer > 0 and str_byte(line, right_outer) == 32 do
        right_outer = right_outer - 1
      end
      for i = 1, npipes do
        local pos = pipes[i]
        local char = not separator and "│"
          or (i == 1 and pos == left_outer) and "├"
          or (i == npipes and pos == right_outer) and "┤"
          or "┼"
        conceal(lnum, pos, pos, char, BORDER)
      end
      local row_cells = cells[r]
      for c = 1, #row_cells do
        local cell = row_cells[c]
        if separator then
          for pos = cell[1], cell[2] do
            conceal(lnum, pos, pos, "─", BORDER)
          end
        elseif fits then
          draw_cell(lnum, line, cell, aligns[c])
        else
          inline(lnum, line, cell[1], cell[2])
        end
        -- Cells typed by hand aren't as wide as their column yet.
        local gap = fits and (widths[c] - cell[3]) or 0
        local before = not separator and (aligns[c] == "right" and gap or aligns[c] == "center" and math_floor(gap / 2)) or 0
        fill(lnum, cell[1] - 1, before, " ")
        fill(lnum, cell[2], gap - before, separator and "─" or " ")
      end
    end
    if fits then
      local parts = {}
      for c = 1, #widths do
        parts[c] = str_rep("─", widths[c])
      end
      mark(first, 0, { virt_lines = { { { "╭" .. tbl_concat(parts, "┬") .. "╮", BORDER } } }, virt_lines_above = true })
      mark(last, 0, { virt_lines = { { { "╰" .. tbl_concat(parts, "┴") .. "╯", BORDER } } } })
      if first == 1 then
        show_above_first()
      end
    end
  end

  -- Draws a table in place of its lines, which are `needed` columns wide, if that looks
  -- better and the cursor isn't in it.
  local function replace_table(first, last, needed)
    if not can_replace or (first == 1 and last == nlines) then
      return false
    end
    local drawn = drawn_table(lines, first, last, avail)
    -- Lines only a little wider (by hidden markup) stay where they are: nothing moves then
    -- when the cursor gets to them.
    if needed <= avail and needed <= drawn.width + 4 then
      return false
    end
    edit.tables[#edit.tables + 1] = { first, last }
    if table_at_cursor(buf, { { first, last } }) == first then
      edit.open = first
      return false
    end
    for l = first, last do
      if l ~= match then
        conceal_line_opts.end_row = l - 1
        set_extmark(buf, ns, l - 1, 0, conceal_line_opts)
      end
    end
    if first > 1 then
      mark(first - 1, 0, { virt_lines = drawn.lines })
    else
      mark(last + 1, 0, { virt_lines = drawn.lines, virt_lines_above = true })
      show_above_first()
    end
    return true
  end

  -- Draws a fenced block as a box in place of its fences, with its language in the border, or
  -- a prompt before each command. Returns the closing fence line (or the last line if unclosed).
  local function draw_code(first, fence)
    local fc, flen = str_byte(fence, 1), #fence
    local last = first + 1
    while lines[last] and not is_closing_fence(lines[last], fc, flen) do
      last = last + 1
    end
    if not can_replace then
      local code_opts = { line_hl_group = CODE, priority = 50 }
      local stop_at = math_min(last, nlines)
      for l = first, stop_at do
        set_extmark(buf, ns, l - 1, 0, code_opts)
      end
      return stop_at
    end
    if not lines[last] then
      return nlines
    end
    if last == first + 1 then
      return last
    end
    local indent = lead_spaces(lines[first])
    local language = lines[first]:match("^%s*[`~]+%s*{?%.?([%w_+#-]*)") or ""
    local code = vim.list_slice(lines, first + 1, last - 1)
    local prompts = markdown.prompts(code, language)
    local label = (prompts or plain_languages[language:lower()]) and "" or language

    -- Boxes are as wide as each other unless their text needs more.
    local widths, box = {}, 72
    local before = indent + 2 + (prompts and 2 or 0)
    local base_w = before - indent
    for k = 1, #code do
      local line = code[k]
      local from = math_min(indent, lead_spaces(line))
      local typed = prompts and prompts[k] and prompts[k].typed or 0
      local text = str_sub(line, from + typed + 1)
      local w = base_w + (str_find(text, "\t", 1, true) and strdisplaywidth(text, before) or markdown.width(text))
      widths[k] = w
      if w + 2 > box then
        box = w + 2
      end
    end
    box = math_max(4, math_min(box, avail - indent))

    local indent_str = str_rep(" ", indent)
    local function edge(left, text, right)
      text = text ~= "" and markdown.width(text) + 6 <= box and (" %s "):format(text) or ""
      local dashes = box - 2 - markdown.width(text) - (text ~= "" and 1 or 0)
      return { {
        { indent_str .. left .. (text ~= "" and "─" or ""), BORDER },
        { text, "DocviewCodeLabel" },
        { str_rep("─", dashes) .. right, BORDER },
      } }
    end
    -- The same tables for every line of the block; only their text changes.
    local plain = { { "", BORDER } }
    local prompt = { { "", BORDER }, { "", "DocviewPrompt" } }
    local plain_opts = { virt_text = plain, virt_text_pos = "inline", right_gravity = false }
    local prompt_opts = { virt_text = prompt, virt_text_pos = "inline", right_gravity = false }
    local right_opts = { virt_text = { { "│", BORDER } }, virt_text_win_col = indent + box - 1 }
    for k = 1, #code do
      local line = code[k]
      local l, from = first + k, math_min(indent, lead_spaces(line))
      local pad = indent > from and str_rep(" ", indent - from) or ""
      if prompts then
        prompt[1][1] = pad .. "│ "
        prompt[2][1] = prompts[k] and "❯ " or "  "
        if prompts[k] and prompts[k].typed > 0 then
          conceal(l, from + 1, from + prompts[k].typed)
        end
        set_extmark(buf, ns, l - 1, from, prompt_opts)
      else
        plain[1][1] = pad .. "│ "
        set_extmark(buf, ns, l - 1, from, plain_opts)
      end
      if widths[k] + 2 <= box then
        set_extmark(buf, ns, l - 1, 0, right_opts)
      end
    end
    if first ~= match then
      conceal_line_opts.end_row = first - 1
      set_extmark(buf, ns, first - 1, 0, conceal_line_opts)
    end
    if last ~= match then
      conceal_line_opts.end_row = last - 1
      set_extmark(buf, ns, last - 1, 0, conceal_line_opts)
    end
    mark(first + 1, 0, { virt_lines = edge("╭", label, "╮"), virt_lines_above = true })
    mark(last - 1, 0, { virt_lines = edge("╰", "", "╯") })
    if first == 1 then
      show_above_first()
    end
    return last
  end

  -- Whether a line is nothing but HTML that doesn't show.
  local function only_tags(line)
    if not line:match("^%s*<") then
      return false
    end
    local toks = tokens(line, treesitter, modern)
    if not toks then
      return not str_find(line, "%S")
    end
    for i = 1, #toks do
      local tok = toks[i]
      if tok.label or str_find(tok.text, "%S") then
        return false
      end
    end
    return true
  end

  local lnum, in_list, callout = 1, false, nil
  -- Front matter isn't Markdown.
  local fm_end = markdown.front_matter_end(lines)
  if fm_end then
    lnum = fm_end + 1
  end
  while lnum <= nlines do
    local line = lines[lnum]
    local llen = #line
    local lead = lead_spaces(line)
    local first = str_byte(line, lead + 1)
    if first ~= 62 then
      callout = nil
    end
    local mark_of_fence = (first == 96 or first == 126 or first == 9) and markdown.fence_of(line)
    if mark_of_fence then
      lnum = draw_code(lnum, mark_of_fence)
    elseif not in_list and lead >= 4 and (lnum == 1 or lead_spaces(lines[lnum - 1]) == #lines[lnum - 1]) then
      -- Code, until something less indented.
      while lines[lnum + 1] and (lead_spaces(lines[lnum + 1]) >= 4 or lead_spaces(lines[lnum + 1]) == #lines[lnum + 1]) do
        lnum = lnum + 1
      end
    elseif lead < llen then
      local grid_end = (first == 43) and markdown.grid_table(lines, lnum) or nil
      if grid_end then
        if not replace_table(lnum, grid_end, markdown.width(line)) then
          draw_grid(lnum, grid_end)
        end
        lnum = grid_end
      else
        local pipe_end, widths, total, cells, pipes_map
        if str_find(line, "|", 1, true) then
          pipe_end, widths, total, cells, pipes_map = parse_pipe_table(lnum)
        end
        if pipe_end then
          if not replace_table(lnum, pipe_end, total) then
            draw_pipes(lnum, pipe_end, widths, total, cells, pipes_map)
          end
          lnum = pipe_end
        elseif lead <= 3 and (first == 45 or first == 42 or first == 95) and is_rule_line(line, lead, first) then
          conceal(lnum, 1, llen)
          if lnum ~= match then
            fill(lnum, llen, avail, "─")
          end
        elseif (first == 60 or first == 9) and can_replace and only_tags(line) and not (lines[lnum + 1] or ""):match("^%s*[|+]") then
          if lnum ~= match then
            conceal_line_opts.end_row = lnum - 1
            set_extmark(buf, ns, lnum - 1, 0, conceal_line_opts)
          end
        else
          local from = 1
          local quote_len = 0
          if first == 62 then
            local q = line:match("^[ >]*>")
            if q then
              quote_len = #q
              local kind, fold
              if modern then
                kind, fold = line:match("^%s*%[!([%w_-]+)%]([%+%-]?).*$", quote_len + 1)
              else
                kind = line:match("^%s*%[!(%a+)%]%s*$", quote_len + 1)
              end
              if kind then
                local up = kind:upper()
                callout = modern and (callouts[up] or "DiagnosticInfo") or LEGACY_CALLOUTS[up] or callout
              end
              local qhl = callout or BORDER
              for pos = 1, quote_len do
                if str_byte(line, pos) == 62 then
                  conceal(lnum, pos, pos, "▌", qhl)
                end
              end
              if kind and callout then
                -- [!NOTE] as Note.
                local at = str_find(line, "[!", quote_len, true)
                conceal(lnum, at, at + 1)
                conceal(lnum, at + 2, at + 2, str_sub(kind, 1, 1):upper(), callout)
                for k = 2, #kind do
                  conceal(lnum, at + 1 + k, at + 1 + k, str_sub(kind, k, k):lower(), callout)
                end
                conceal(lnum, at + 2 + #kind, at + 2 + #kind)
                local title_from = at + 3 + #kind
                if fold and fold ~= "" then
                  conceal(lnum, title_from, title_from)
                  title_from = title_from + 1
                end
                if title_from <= llen then
                  inline(lnum, line, title_from, llen)
                end
                lnum = lnum + 1
                goto continue
              end
            end
          end
          -- Heading: ^ ? ? ?#+%s+ (up to 6 hashes)
          local level, hashes_end
          if lead <= 3 and first == 35 then
            local p = lead + 1
            while p <= llen and str_byte(line, p) == 35 do
              p = p + 1
            end
            local lv = p - (lead + 1)
            if lv <= 6 and p <= llen and is_space(str_byte(line, p)) then
              while p <= llen and is_space(str_byte(line, p)) do
                p = p + 1
              end
              level, hashes_end = lv, p - 1
            end
          end
          -- Bullet: ^%s*()[%-*+]%s starting at quote_len + 1
          local bullet, box
          if not level then
            local p = quote_len == 0 and (lead + 1) or (quote_len + 1)
            while p <= llen and is_space(str_byte(line, p)) do
              p = p + 1
            end
            if p < llen then
              local b = str_byte(line, p)
              if (b == 45 or b == 42 or b == 43) and is_space(str_byte(line, p + 1)) then
                bullet = p
                if p + 5 <= llen and str_byte(line, p + 2) == 91 and str_byte(line, p + 4) == 93
                  and is_space(str_byte(line, p + 5)) then
                  local cb = str_byte(line, p + 3)
                  if cb == 32 or cb == 120 or cb == 88 then
                    box = cb
                  end
                end
              end
            end
          end
          if level then
            strong_opts.end_col = llen
            set_extmark(buf, ns, lnum - 1, 0, strong_opts)
            if level <= 2 then
              conceal(lnum, 1, hashes_end)
              if level == 1 then
                h1_virt_opts = h1_virt_opts or { virt_lines = { { { str_rep("━", avail), BORDER } } } }
                set_extmark(buf, ns, lnum - 1, 0, h1_virt_opts)
              else
                h2_virt_opts = h2_virt_opts or { virt_lines = { { { str_rep("─", avail), BORDER } } } }
                set_extmark(buf, ns, lnum - 1, 0, h2_virt_opts)
              end
            else
              local at = lead + 1
              conceal(lnum, at, at + 1)
              for pos = at + 2, at + level - 1 do
                conceal(lnum, pos, pos, "›", BORDER)
              end
            end
            -- Pandoc's attributes: # Title {#id .class}
            if str_find(line, "{", hashes_end + 1, true) then
              local attrs = line:match("()%s*{[#.%-][^}]*}%s*$")
              if attrs and attrs > hashes_end then
                conceal(lnum, attrs, llen)
                line = str_sub(line, 1, attrs - 1)
                llen = #line
              end
            end
            from = hashes_end + 1
          elseif box then
            conceal(lnum, bullet, bullet + 1)
            conceal(lnum, bullet + 2, bullet + 4, box == 32 and "☐" or "☑", box == 32 and BORDER or "DiagnosticOk")
            from = bullet + 5
            if box ~= 32 then
              comment_opts.end_col = llen
              set_extmark(buf, ns, lnum - 1, from - 1, comment_opts)
            end
          elseif bullet then
            local depth = math_floor((bullet - quote_len - 1) / 2)
            conceal(lnum, bullet, bullet, BULLETS[depth % 3 + 1], "@markup.list.markdown")
            from = bullet + 1
          end
          in_list = bullet ~= nil
            or (str_byte(line, 1) == 91 and str_byte(line, 2) == 94)
            or (in_list and (lead > 0 or is_space(str_byte(line, 1))))
            or (not level and is_numbered(line, lead + 1))
          inline(lnum, line, from > quote_len + 1 and from or (quote_len + 1), llen)
        end
      end
    end
    lnum = lnum + 1
    ::continue::
  end
  has_marks[buf] = true
end

--- Whether `buf` is styled while it can be edited.
function M.editing(buf)
  return edits[buf] ~= nil
end

--- Styles the Markdown being edited in `buf`, until `M.stop(buf)`. A `file` keeps the
--- wrapping the user has for Markdown; converted documents have a line per paragraph.
function M.edit(buf, file)
  buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
  if vim.g.markdown_syntax_conceal == 0 then -- The user's own switch for hiding markup.
    stop(buf, false)
    return
  end
  stop(buf, true)
  edits[buf] = { tables = {} }
  -- snacks.nvim would draw its indent guides through nested lists.
  vim.b[buf].snacks_indent = false
  -- The cursor's line shows its markup, to edit it.
  winopts.claim(buf, file and EDIT_FILE_WINOPTS or EDIT_DOC_WINOPTS)
  M.decorate(buf)
  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave", "BufWinEnter" }, {
    group = group,
    buffer = buf,
    callback = function()
      M.decorate(buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinEnter" }, {
    group = group,
    buffer = buf,
    callback = function()
      local edit = edits[buf]
      if edit and table_at_cursor(buf, edit.tables) ~= edit.open then
        edit.open = nil
        M.decorate(buf)
      end
    end,
  })
  local typed = 0
  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChangedP" }, {
    group = group,
    buffer = buf,
    callback = function()
      if vim.api.nvim_buf_line_count(buf) <= 500 then
        return M.decorate(buf)
      end
      -- Long documents take too long to go through on every key: wait for a pause.
      typed = typed + 1
      local now = typed
      vim.defer_fn(function()
        if now == typed and vim.api.nvim_buf_is_loaded(buf) then
          M.decorate(buf)
        end
      end, 200)
    end,
  })
end

-- Whether the Markdown in `buf` is for this to style.
local function ours(buf)
  local config = require("docview").config
  return config.style_markdown
    and config.markdown_files
    and vim.g.markdown_syntax_conceal ~= 0
    and not (package.loaded["render-markdown"] or package.loaded["markview"])
    and vim.api.nvim_buf_line_count(buf) <= 10000
end

--- Styles the Markdown file a picker previews in `buf`; `match` is the line of a search result.
--- Nothing is left behind but extmarks, which the picker clears for its next item. Returns
--- false when the file is to be left alone.
function M.preview_file(buf, match)
  if not ours(buf) then
    return false
  end
  local function draw()
    if edits[buf] then
      -- Open already, and styled for its own window if it has one.
      if edits[buf].width ~= text_width(buf) then
        M.decorate(buf)
      end
      return edits[buf].width
    end
    local edit = { tables = {}, match = match }
    edits[buf] = edit
    local ok, err = pcall(M.decorate, buf)
    edits[buf] = nil
    if not ok then
      error(err, 0)
    end
    return edit.width
  end
  local width, tick = draw(), vim.api.nvim_buf_get_changedtick(buf)
  after_redraw(buf, function()
    if text_width(buf) ~= width and vim.api.nvim_buf_get_changedtick(buf) == tick then
      draw()
    end
  end)
  return true
end

--- Styles the Markdown file in `buf`, unless another plugin does.
function M.file(buf)
  -- After the other handlers of 'filetype', which start its highlighting.
  vim.schedule(function()
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "markdown" and vim.bo[buf].buftype == "" and ours(buf) then
      M.edit(buf, true)
    end
  end)
end

stop = function(buf, keep_winopts)
  buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
  if not (texts[buf] or edits[buf]) then
    return
  end
  if texts[buf] then
    for key in pairs(heading_keys) do
      pcall(vim.keymap.del, "n", key, { buffer = buf })
    end
  end
  if edits[buf] then
    vim.b[buf].snacks_indent = nil
  end
  texts[buf], edits[buf] = nil, nil
  vim.api.nvim_clear_autocmds({ group = group, buffer = buf })
  if has_marks[buf] then
    vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
    has_marks[buf] = false
  end
  if not keep_winopts then
    winopts.release(buf)
  end
end

--- Takes the styling off `buf`; its lines stay as they are.
function M.stop(buf)
  stop(buf, false)
end

vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
  group = group,
  callback = function(ev)
    texts[ev.buf], edits[ev.buf], has_marks[ev.buf] = nil, nil, nil
  end,
})

return M
