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
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local info = vim.fn.getwininfo(win)[1]
    local width = info.width - info.textoff
    if vim.api.nvim_win_get_config(win).relative == "" then
      least = math.min(least or math.huge, width)
    else
      floating = math.min(floating or math.huge, width)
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
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, out)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  -- Neighbouring highlights (and a link's address and label) of the same kind are one mark.
  local opts = {}
  local row, col, last, hl, url, priority, any
  local function emit()
    opts.end_col, opts.hl_group, opts.url, opts.priority = last, hl, url, priority
    set_extmark(buf, M.ns, row, col, opts)
    any = true
  end
  for _, mark in ipairs(marks) do
    if mark.line then
      if row then
        emit()
        row = nil
      end
      set_extmark(buf, M.ns, mark[1], 0, { line_hl_group = mark.line })
    elseif mark[3] > mark[2] then
      if row == mark[1] and col == mark[2] and last == mark[3]
        and (not hl or not mark.hl or hl == mark.hl)
        and (not url or not mark.url or url == mark.url) then
        -- The same range and kind: its highlight and its address can be one mark. Marks of
        -- different groups stay separate: Neovim combines their attributes.
        hl = hl or mark.hl
        priority = math.max(priority or 0, mark.priority or 0)
        url = url or mark.url
      elseif row == mark[1] and last == mark[2] and hl == mark.hl and url == mark.url and priority == mark.priority then
        last = mark[3]
      else
        if row then
          emit()
        end
        row, col, last = mark[1], mark[2], mark[3]
        hl, url, priority = mark.hl, mark.url, mark.priority
      end
    end
  end
  if row then
    emit()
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
    for lnum, src in ipairs(text.src) do
      if src >= p.src then
        local last = lnum
        while text.src[last + 1] == src and last < lnum + p.offset do
          last = last + 1
        end
        return last
      end
    end
    return #text.src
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

--- Shows the Markdown `lines` in the text view `buf`, until `M.stop(buf)`.
function M.show(buf, lines, reflow)
  buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
  M.stop(buf)
  -- Not "markdown": this no longer is, so its highlighting and language servers would be wrong.
  vim.bo[buf].filetype = "docview"
  texts[buf] = { lines = lines, reflow = reflow }
  -- Everything is already wrapped; what is still wider (code, spreadsheets) scrolls sideways.
  winopts.claim(buf, { wrap = false, list = false, spell = false })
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
local token_cache, cached = {}, 0
-- The bytes M.inline() reacts to: a string without them is plain text.
local function needs_inline(s)
  for i = 1, #s do
    local b = s:byte(i)
    if b == 92 or b == 96 or b == 42 or b == 95 or b == 126 or b == 91 or b == 60 or b == 38 then
      return true
    end
  end
  return false
end
local function lead_spaces(s)
  local n = 0
  while s:byte(n + 1) == 32 do
    n = n + 1
  end
  return n
end
local function tokens(text, treesitter)
  if not needs_inline(text) then
    return false
  end
  local key = (treesitter and "t" or "s") .. text
  if token_cache[key] == nil then
    if cached > 5000 then
      token_cache, cached = {}, 0
    end
    local toks, any = markdown.inline(text, { edit = true, treesitter = treesitter, html = true, wiki = obsidian() }), false
    for _, tok in ipairs(toks) do
      any = any or tok.text ~= text:sub(tok.s, tok.e)
    end
    token_cache[key], cached = any and toks, cached + 1
  end
  return token_cache[key]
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
local function drawn_table(lines, max)
  local key = max .. "\n" .. table.concat(lines, "\n")
  if not drawn_cache[key] then
    if drawn_count > 500 then
      drawn_cache, drawn_count = {}, 0
    end
    local rows, width = markdown.table_rows(lines, max)
    drawn_cache[key] = {
      width = width,
      lines = vim.tbl_map(function(row)
        local chunks = {}
        for k, seg in ipairs(row) do
          chunks[k] = { seg[1], seg.hl and #seg.hl > 0 and seg.hl or "Normal" }
        end
        return chunks
      end, rows),
    }
    drawn_count = drawn_count + 1
  end
  return drawn_cache[key]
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
  if not edit then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
  has_marks[buf] = false
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.wo[win].diff then
      -- A comparison has to show every change, also to what would be hidden.
      return
    end
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local treesitter = vim.treesitter.highlighter.active[buf] ~= nil
  local avail = text_width(buf)
  edit.width, edit.tables = avail, {}

  local match = edit.match
  local function mark(lnum, col, opts)
    if lnum == match and (opts.conceal or opts.conceal_lines) then
      return
    end
    set_extmark(buf, M.ns, lnum - 1, col, opts)
  end
  local fill_opts = { virt_text = { { "", BORDER } }, virt_text_pos = "inline" }
  local function fill(lnum, col, n, char)
    if n > 0 then
      fill_opts.virt_text[1][1] = char:rep(n)
      set_extmark(buf, M.ns, lnum - 1, col, fill_opts)
    end
  end
  local conceal_opts = { priority = 200 }
  -- Shows bytes first–last of a line as `char`, or not at all.
  local function conceal(lnum, first, last, char, hl)
    if lnum ~= match then
      conceal_opts.end_col, conceal_opts.conceal, conceal_opts.hl_group = last, char or "", char and hl or nil
      set_extmark(buf, M.ns, lnum - 1, first - 1, conceal_opts)
    end
  end
  -- Colours bytes first–last without hiding them (a whole run of one highlight).
  local hl_opts = { priority = 200 }
  local function color(lnum, first, last, hl)
    if lnum ~= match then
      hl_opts.end_col, hl_opts.hl_group = last, hl
      set_extmark(buf, M.ns, lnum - 1, first - 1, hl_opts)
    end
  end
  local function inline(lnum, line, first, last)
    local from -- start of a stretch of hidden bytes
    for _, tok in ipairs(tokens(line:sub(first, last), treesitter) or {}) do
      local s, e = first + tok.s - 1, first + tok.e - 1
      if tok.text == "" then
        from = from or s
      end
      if from and (tok.text ~= "" or e == last) then
        conceal(lnum, from, tok.text ~= "" and s - 1 or e)
        from = nil
      end
      if tok.text ~= "" and not (s + #tok.text - 1 == e and line:find(tok.text, s, true) == s) then
        conceal(lnum, s, e, tok.text)
      end
      if tok.label then
        mark(lnum, s - 1, { virt_text = { { tok.label, "@markup.link" } }, virt_text_pos = "inline" })
      end
      if tok.hl[2] == "DocviewInlineCode" or (tok.hl[1] == "DocviewInlineCode" and tok.text ~= "") then
        mark(lnum, s - 1, { end_col = e, hl_group = "DocviewInlineCode", priority = 110 })
      end
      for _, group in ipairs(tok.hl) do
        if group == "DocviewWikiLink" then
          mark(lnum, s - 1, { end_col = e, hl_group = group, priority = 110 })
        end
      end
    end
  end
  -- Hides the markup of a cell without moving what is after it: what is left takes the place
  -- of the cell's characters one by one. Neovim wraps lines as if nothing was hidden, so
  -- filling the gap with virtual text instead could make them wrap.
  local function draw_cell(lnum, line, cell, align)
    local text = line:sub(cell[1], cell[2])
    local toks = tokens(text, treesitter)
    if not toks then
      return
    end
    local ascii = not text:find("[\128-\255]")
    if ascii then
      for _, tok in ipairs(toks) do
        if tok.text:find("[\128-\255]") then
          ascii = false
          break
        end
      end
    end
    if not ascii and markdown.width(text) ~= vim.fn.strchars(text) then
      -- Wide characters can't stand in for narrow ones.
      inline(lnum, line, cell[1], cell[2])
      local shown = 0
      for _, tok in ipairs(toks) do
        shown = shown + markdown.width(tok.text)
      end
      fill(lnum, cell[2], markdown.width(text) - shown, " ")
      return
    end
    local pos = cell[1]
    if ascii then
      -- The common case, without a table of characters: the visible text is one string and
      -- the highlight of each token covers a range of it.
      local shown, spans, n = {}, {}, 0
      for _, tok in ipairs(toks) do
        local t = tok.text
        if #t > 0 then
          shown[#shown + 1] = t
          spans[#spans + 1] = { n + 1, n + #t, tok.hl[1] or "Normal" }
          n = n + #t
        end
      end
      local visible = table.concat(shown)
      local gap = #text - n
      local before = align == "right" and gap or align == "center" and math.floor(gap / 2) or 0
      local sp, from, hl = 1, nil, nil
      local function flush()
        if from then
          color(lnum, from, pos - 1, hl)
          from = nil
        end
      end
      for i = 1, #text do
        local at = i - before
        local byte = text:byte(i)
        local target = at >= 1 and at <= n and visible:byte(at) or 32
        local kind = "Normal"
        if at >= 1 and at <= n then
          while sp <= #spans and at > spans[sp][2] do
            sp = sp + 1
          end
          if spans[sp] then
            kind = spans[sp][3]
          end
        end
        if target == byte and kind ~= "Normal" then
          if not from or hl ~= kind then
            flush()
            from, hl = pos, kind
          end
        else
          flush()
          if target ~= byte or kind ~= "Normal" then
            conceal(lnum, pos, pos, string.char(target), kind)
          end
        end
        pos = pos + 1
      end
      flush()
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
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
      vim.api.nvim_win_call(win, function()
        if vim.fn.line("w0") == 1 then
          vim.fn.winrestview({ topfill = 1 })
        end
      end)
    end
  end

  -- How wide the columns of a pipe table are in the source, and all of it. The cells are
  -- kept for drawing, which then doesn't have to find them again.
  local function pipe_widths(first, last)
    local widths, total, cells = {}, 1, {}
    for lnum = first, last do
      local line = lines[lnum]
      cells[lnum] = markdown.pipe_cells(line)
      for c, cell in ipairs(cells[lnum]) do
        widths[c] = math.max(widths[c] or 0, markdown.width(line:sub(cell[1], cell[2])))
      end
    end
    for _, w in ipairs(widths) do
      total = total + w + 1
    end
    return widths, total, cells
  end

  -- The pipes between `cells`, as M.pipes() would find them, from the cells' bounds.
  local function delimiters(line, cells)
    local out = {}
    local function add(pos)
      if pos >= 1 and pos <= #line and line:sub(pos, pos) == "|" and out[#out] ~= pos then
        out[#out + 1] = pos
      end
    end
    for _, cell in ipairs(cells) do
      add(cell[1] - 1)
      add(cell[2] + 1)
    end
    return out
  end

  local function draw_pipes(first, last, widths, total, cells)
    local aligns = markdown.pipe_aligns(lines[first + 1])
    -- Lines that wrap can't line up.
    local fits = total <= avail and lines[first]:match("^|") ~= nil
    for lnum = first, last do
      local line, separator = lines[lnum], lnum == first + 1
      local pipes = delimiters(line, cells[lnum])
      for i, pos in ipairs(pipes) do
        local char = not separator and "│" or i == 1 and "├" or i == #pipes and "┤" or "┼"
        conceal(lnum, pos, pos, char, BORDER)
      end
      for c, cell in ipairs(cells[lnum]) do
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
        local gap = fits and widths[c] - markdown.width(line:sub(cell[1], cell[2])) or 0
        local before = not separator and (aligns[c] == "right" and gap or aligns[c] == "center" and math.floor(gap / 2)) or 0
        fill(lnum, cell[1] - 1, before, " ")
        fill(lnum, cell[2], gap - before, separator and "─" or " ")
      end
    end
    if fits then
      local function border(left, mid, right)
        local parts = vim.tbl_map(function(w)
          return ("─"):rep(w)
        end, widths)
        return { { { left .. table.concat(parts, mid) .. right, BORDER } } }
      end
      mark(first, 0, { virt_lines = border("╭", "┬", "╮"), virt_lines_above = true })
      mark(last, 0, { virt_lines = border("╰", "┴", "╯") })
      if first == 1 then
        show_above_first()
      end
    end
  end

  -- Draws a table in place of its lines, which are `needed` columns wide, if that looks
  -- better and the cursor isn't in it.
  local function replace_table(first, last, needed)
    if not can_replace or (first == 1 and last == #lines) then
      return false
    end
    local drawn = drawn_table(vim.list_slice(lines, first, last), avail)
    -- Lines only a little wider (by hidden markup) stay where they are: nothing moves then
    -- when the cursor gets to them.
    if needed <= avail and needed <= drawn.width + 4 then
      return false
    end
    table.insert(edit.tables, { first, last })
    if table_at_cursor(buf, { { first, last } }) == first then
      edit.open = first
      return false
    end
    for l = first, last do
      mark(l, 0, { end_row = l - 1, end_col = 0, conceal_lines = "" })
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
  -- a prompt before each command.
  local function draw_code(first, fence)
    local last = first + 1
    while lines[last] and not (lines[last]:match("^%s*[`~]+%s*$") and vim.trim(lines[last]):sub(1, #fence) == fence) do
      last = last + 1
    end
    if not can_replace then
      for l = first, math.min(last, #lines) do
        mark(l, 0, { line_hl_group = CODE, priority = 50 })
      end
      return
    end
    if not lines[last] or last == first + 1 then
      return
    end
    local indent = lead_spaces(lines[first])
    local language = lines[first]:match("^%s*[`~]+%s*{?%.?([%w_+#-]*)") or ""
    local code = vim.list_slice(lines, first + 1, last - 1)
    local prompts = markdown.prompts(code, language)
    local label = (prompts or plain_languages[language:lower()]) and "" or language

    -- Boxes are as wide as each other unless their text needs more.
    local widths, box = {}, 72
    for k, line in ipairs(code) do
      local from = math.min(indent, lead_spaces(line))
      local before = indent + 2 + (prompts and 2 or 0)
      local typed = prompts and prompts[k] and prompts[k].typed or 0
      local text = line:sub(from + typed + 1)
      widths[k] = before - indent + (text:find("\t", 1, true) and strdisplaywidth(text, before) or markdown.width(text))
      box = math.max(box, widths[k] + 2)
    end
    box = math.max(4, math.min(box, avail - indent))

    local function edge(left, text, right)
      text = text ~= "" and markdown.width(text) + 6 <= box and (" %s "):format(text) or ""
      local dashes = box - 2 - markdown.width(text) - (text ~= "" and 1 or 0)
      return { {
        { (" "):rep(indent) .. left .. (text ~= "" and "─" or ""), BORDER },
        { text, "DocviewCodeLabel" },
        { ("─"):rep(dashes) .. right, BORDER },
      } }
    end
    -- The same tables for every line of the block; only their text changes.
    local plain = { { "", BORDER } }
    local prompt = { { "", BORDER }, { "", "DocviewPrompt" } }
    local plain_opts = { virt_text = plain, virt_text_pos = "inline", right_gravity = false }
    local prompt_opts = { virt_text = prompt, virt_text_pos = "inline", right_gravity = false }
    local right_opts = { virt_text = { { "│", BORDER } }, virt_text_win_col = indent + box - 1 }
    for k, line in ipairs(code) do
      local l, from = first + k, math.min(indent, lead_spaces(line))
      local left = plain
      if prompts then
        left = prompt
        left[1][1] = (" "):rep(indent - from) .. "│ "
        left[2][1] = prompts[k] and "❯ " or "  "
        if prompts[k] and prompts[k].typed > 0 then
          conceal(l, from + 1, from + prompts[k].typed)
        end
        mark(l, from, prompt_opts)
      else
        left[1][1] = (" "):rep(indent - from) .. "│ "
        mark(l, from, plain_opts)
      end
      if widths[k] + 2 <= box then
        mark(l, 0, right_opts)
      end
    end
    for _, l in ipairs({ first, last }) do
      mark(l, 0, { end_row = l - 1, end_col = 0, conceal_lines = "" })
    end
    mark(first + 1, 0, { virt_lines = edge("╭", label, "╮"), virt_lines_above = true })
    mark(last - 1, 0, { virt_lines = edge("╰", "", "╯") })
    if first == 1 then
      show_above_first()
    end
  end

  -- Whether a line is nothing but HTML that doesn't show.
  local function only_tags(line)
    if not line:match("^%s*<") then
      return false
    end
    for _, tok in ipairs(tokens(line, treesitter) or { { text = line } }) do
      if tok.label or tok.text:find("%S") then
        return false
      end
    end
    return true
  end

  local lnum, fence, in_list, callout = 1, nil, false, nil
  -- Front matter isn't Markdown.
  if lines[1] == "---" then
    for l = 2, #lines do
      if lines[l] == "---" or lines[l] == "..." then
        lnum = l + 1
        break
      end
    end
  end
  while lnum <= #lines do
    local line = lines[lnum]
    local lead = lead_spaces(line)
    local first = line:byte(lead + 1)
    local mark_of_fence = (line:find("`", 1, true) or line:find("~", 1, true)) and markdown.fence_of(line)
    if first ~= 62 then
      callout = nil
    end
    local blank_before = lnum == 1 or lead_spaces(lines[lnum - 1]) == #lines[lnum - 1]
    if fence then
      if line:match("^%s*[`~]+%s*$") and vim.trim(line):sub(1, #fence) == fence then
        fence = nil
      end
    elseif mark_of_fence then
      fence = mark_of_fence
      draw_code(lnum, fence)
    elseif not in_list and lead >= 4 and blank_before then
      -- Code, until something less indented.
      while lines[lnum + 1] and (lead_spaces(lines[lnum + 1]) >= 4 or lead_spaces(lines[lnum + 1]) == #lines[lnum + 1]) do
        lnum = lnum + 1
      end
    elseif lead < #line then
      local grid_end = (first == 43) and markdown.grid_table(lines, lnum) or nil
      local pipe_end, header = nil, nil
      if not grid_end and line:find("|", 1, true) then
        pipe_end, header = markdown.pipe_table(lines, lnum)
      end
      if grid_end then
        if not replace_table(lnum, grid_end, markdown.width(line)) then
          draw_grid(lnum, grid_end)
        end
        lnum = grid_end
      elseif pipe_end and header then
        local widths, total, cells = pipe_widths(lnum, pipe_end)
        if not replace_table(lnum, pipe_end, total) then
          draw_pipes(lnum, pipe_end, widths, total, cells)
        end
        lnum = pipe_end
      elseif lead <= 3 and (first == 45 or first == 42 or first == 95) and markdown.is_rule(line) then
        for pos = 1, #line do
          conceal(lnum, pos, pos, "─", BORDER)
        end
        fill(lnum, #line, avail - #line, "─")
      elseif can_replace and only_tags(line) and not (lines[lnum + 1] or ""):match("^%s*[|+]") then
        mark(lnum, 0, { end_row = lnum - 1, end_col = 0, conceal_lines = "" })
      else
        local from = 1
        local hashes = (lead <= 3 and first == 35) and line:match("^ ? ? ?#+%s+") or nil
        local quote = line:find(">", 1, true) and line:match("^[ >]*>") or ""
        local modern = obsidian()
        local kind, fold
        if modern then
          kind, fold = quote ~= "" and line:match("^%s*%[!([%w_-]+)%]([%+%-]?).*$", #quote + 1)
        else
          kind = quote ~= "" and line:match("^%s*%[!(%a+)%]%s*$", #quote + 1)
        end
        local legacy = {
          NOTE = "DiagnosticInfo", TIP = "DiagnosticOk", IMPORTANT = "DiagnosticHint",
          WARNING = "DiagnosticWarn", CAUTION = "DiagnosticError",
        }
        callout = quote ~= "" and (kind and (modern and (callouts[kind:upper()] or "DiagnosticInfo") or legacy[kind:upper()] or callout) or callout) or nil
        for pos in quote:gmatch("()>") do
          conceal(lnum, pos, pos, "▌", callout or BORDER)
        end
        if kind and callout then
          -- [!NOTE] as Note.
          local at = line:find("[!", #quote, true)
          conceal(lnum, at, at + 1)
          conceal(lnum, at + 2, at + 2, kind:sub(1, 1):upper(), callout)
          for k = 2, #kind do
            conceal(lnum, at + 1 + k, at + 1 + k, kind:sub(k, k):lower(), callout)
          end
          conceal(lnum, at + 2 + #kind, at + 2 + #kind)
          if fold and fold ~= "" then
            conceal(lnum, at + 3 + #kind, at + 3 + #kind)
          end
          lnum = lnum + 1
          goto continue
        end
        local bullet = line:match("^%s*()[%-*+]%s", #quote + 1)
        local numbered = line:match("^%s*%(?%w+[.)]%s")
        local box = bullet and line:match("^%[([ xX])%]%s", bullet + 2)
        if hashes and #vim.trim(hashes) <= 6 then
          local level = #vim.trim(hashes)
          mark(lnum, 0, { end_col = #line, hl_group = "@markup.strong", priority = 110 })
          if level <= 2 then
            conceal(lnum, 1, #hashes)
            mark(lnum, 0, { virt_lines = { { { (level == 1 and "━" or "─"):rep(avail), BORDER } } } })
          else
            local at = line:find("#", 1, true)
            conceal(lnum, at, at + 1)
            for pos = at + 2, at + level - 1 do
              conceal(lnum, pos, pos, "›", BORDER)
            end
          end
          -- Pandoc's attributes: # Title {#id .class}
          local attrs = line:match("()%s*{[#.%-][^}]*}%s*$")
          if attrs and attrs > #hashes then
            conceal(lnum, attrs, #line)
            line = line:sub(1, attrs - 1)
          end
          from = #hashes + 1
        elseif box then
          conceal(lnum, bullet, bullet + 1)
          conceal(lnum, bullet + 2, bullet + 4, box == " " and "☐" or "☑", box == " " and BORDER or "DiagnosticOk")
          from = bullet + 5
          if box ~= " " then
            mark(lnum, from - 1, { end_col = #line, hl_group = "Comment", priority = 110 })
          end
        elseif bullet then
          local depth = math.floor((bullet - #quote - 1) / 2)
          conceal(lnum, bullet, bullet, ({ "•", "◦", "▪" })[depth % 3 + 1], "@markup.list.markdown")
          from = bullet + 1
        end
        in_list = bullet ~= nil or numbered ~= nil or line:match("^%[%^") ~= nil or (in_list and line:match("^%s") ~= nil)
        inline(lnum, line, math.max(from, #quote + 1), #line)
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
  M.stop(buf)
  if vim.g.markdown_syntax_conceal == 0 then -- The user's own switch for hiding markup.
    return
  end
  edits[buf] = { tables = {} }
  -- snacks.nvim would draw its indent guides through nested lists.
  vim.b[buf].snacks_indent = false
  -- The cursor's line shows its markup, to edit it.
  winopts.claim(buf, file and { linebreak = true, breakindent = true, conceallevel = 2, concealcursor = "" }
    or { wrap = true, linebreak = true, breakindent = true, conceallevel = 2, concealcursor = "" })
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
        if now == typed and vim.api.nvim_buf_is_valid(buf) then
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

--- Takes the styling off `buf`; its lines stay as they are.
function M.stop(buf)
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
  vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
  has_marks[buf] = false
  winopts.release(buf)
end

vim.api.nvim_create_autocmd("BufWipeout", {
  group = group,
  callback = function(ev)
    texts[ev.buf], edits[ev.buf], has_marks[ev.buf] = nil, nil, nil
  end,
})

return M
