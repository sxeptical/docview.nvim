-- Edit mode: turns a document buffer into Markdown (Word, ODT, RTF) or CSV (Excel) and
-- rebuilds the original file on :w. Word and ODT files are rebuilt with the original as
-- pandoc's style template, so fonts, heading styles, margins, headers and footers survive.
-- Before a save overwrites a document, the version on disk goes to its history
-- (docview.history): on every save, or only the first of a session (config.edit.backup).
local M = {}

M.formats = {
  docx = { kind = "pandoc", from = "docx", to = "docx", reference = true, ft = "markdown" },
  odt = { kind = "pandoc", from = "odt", to = "odt", reference = true, ft = "markdown" },
  rtf = { kind = "pandoc", from = "rtf", to = "rtf", standalone = true, ft = "markdown" },
  xlsx = { kind = "csv", ft = "csv" },
}

---@class docview.EditSession
---@field source string
---@field ext string
---@field fmt table
---@field dir string working directory (extracted images, style reference)
---@field backup? string
---@field preview? number preview buffer

---@type table<number, docview.EditSession>
M.sessions = {}

local group = vim.api.nvim_create_augroup("docview.edit", { clear = true })
local sheet_marker = "^### Sheet: (.*)$"

local function notify(msg, level)
  vim.notify("docview: " .. msg, level or vim.log.levels.INFO)
end

local function exec(cmd, cwd)
  local ok, obj = pcall(vim.system, cmd, { text = true, cwd = cwd })
  if not ok then
    return nil, obj
  end
  local r = obj:wait(require("docview").config.timeout)
  if r.code ~= 0 then
    return nil, vim.trim(r.stderr or "") ~= "" and vim.trim(r.stderr) or ("exited with code " .. r.code)
  end
  return r.stdout
end

--- A cell as a CSV field, quoted when it would otherwise read back differently (also a
--- value that looks like a sheet header).
function M.csv_field(v)
  if v:find('[,"\n\r]') or v:match("^%s") or v:match("%s$") or v:match(sheet_marker) then
    return '"' .. v:gsub('"', '""') .. '"'
  end
  return v
end
local csv_field = M.csv_field

local function xlsx_to_csv(path)
  local sheets, err = require("docview.ooxml").xlsx_sheets(path, { formulas = true })
  if not sheets then
    return nil, err
  end
  local lines = {}
  for i, sheet in ipairs(sheets) do
    if i > 1 then
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = "### Sheet: " .. sheet.name
    for r = 1, sheet.max_row do
      local cells, last = sheet.rows[r] or {}, 0
      for c in pairs(cells) do
        last = math.max(last, c)
      end
      local fields = {}
      for c = 1, last do
        fields[c] = csv_field(cells[c] or "")
      end
      vim.list_extend(lines, vim.split(table.concat(fields, ","), "\n", { plain = true }))
    end
  end
  return lines
end

--- Parses the edit buffer back into sheets ({ name, rows = { { values... } } }); quoted
--- fields may span lines. As in RFC 4180, a quote only starts a quoted field at the
--- beginning of a field, so `5" pipe` stays as typed.
function M.csv_to_sheets(lines)
  local sheets, sheet = {}, nil
  local row, field, in_quotes = {}, {}, false
  local function finish_field()
    row[#row + 1] = table.concat(field)
    field = {}
  end
  local function finish_row()
    finish_field()
    sheet.rows[#sheet.rows + 1] = row
    row = {}
  end
  for _, line in ipairs(lines) do
    local name = not in_quotes and line:match(sheet_marker)
    if name then
      sheet = { name = name, rows = {} }
      sheets[#sheets + 1] = sheet
    else
      if not sheet then
        sheet = { name = "Sheet1", rows = {} }
        sheets[#sheets + 1] = sheet
      end
      if in_quotes then
        field[#field + 1] = "\n"
      end
      if not in_quotes and not line:find('"', 1, true) then
        -- No quote, so the line is plain comma-separated fields.
        local start = 1
        while true do
          local comma = line:find(",", start, true)
          if not comma then
            field = { line:sub(start) }
            break
          end
          row[#row + 1] = line:sub(start, comma - 1)
          start = comma + 1
        end
      else
        -- Quotes are only special at the start of a field and inside it; copy the text
        -- between them in runs rather than one character at a time.
        local i = 1
        while i <= #line do
          if in_quotes then
            local q = line:find('"', i, true)
            if not q then
              field[#field + 1] = line:sub(i)
              break
            end
            if q > i then
              field[#field + 1] = line:sub(i, q - 1)
            end
            if line:sub(q + 1, q + 1) == '"' then
              field[#field + 1] = '"'
              i = q + 2
            else
              in_quotes = false
              i = q + 1
            end
          else
            local special = line:find('[",]', i)
            if not special then
              field[#field + 1] = line:sub(i)
              break
            end
            if special > i then
              field[#field + 1] = line:sub(i, special - 1)
            end
            local ch = line:sub(special, special)
            if ch == '"' and #field == 0 then
              in_quotes = true
            elseif ch == "," then
              finish_field()
            else
              field[#field + 1] = ch
            end
            i = special + 1
          end
        end
      end
      if not in_quotes then
        finish_row()
      end
    end
  end
  if in_quotes then
    finish_row()
  end

  local used = {}
  for _, s in ipairs(sheets) do
    while #s.rows > 0 and table.concat(s.rows[#s.rows]) == "" do
      s.rows[#s.rows] = nil
    end
    -- Excel rejects names over 31 characters, with []:*?/\ or used twice.
    local base = vim.trim(s.name):gsub("[%[%]:*?/\\]", "_")
    base = vim.fn.strcharpart(base, 0, 31)
    base = base ~= "" and base or "Sheet"
    local name, n = base, 2
    while used[name:lower()] do
      local suffix = (" (%d)"):format(n)
      name, n = vim.fn.strcharpart(base, 0, 31 - #suffix) .. suffix, n + 1
    end
    used[name:lower()] = true
    s.name = name
  end
  return sheets
end
local csv_to_sheets = M.csv_to_sheets

-- One per document and Neovim instance, so two instances editing it don't share files.
local function workdir(path)
  local dir = ("%s/edit/%s-%d"):format(require("docview.cache").root(), vim.fn.sha256(path):sub(1, 16), vim.uv.os_getpid())
  vim.fn.delete(dir, "rf")
  vim.fn.mkdir(dir, "p")
  return dir
end

local function to_text(s)
  if s.fmt.kind == "csv" then
    return xlsx_to_csv(s.source)
  end
  -- Run inside the working directory so images are referenced as media/… rather than by
  -- long cache paths. Pipe tables are the easiest to edit; grid tables remain for
  -- tables pipes can't express (several paragraphs in a cell).
  local out, err = exec({
    "pandoc",
    "--from=" .. s.fmt.from,
    "--to=markdown-multiline_tables-simple_tables",
    "--wrap=none",
    -- `#` headings; pandoc before 2.11.2 (e.g. Ubuntu 22.04's 2.9) spells it --atx-headers.
    require("docview.install").pandoc_at_least(2, 11, 2) and "--markdown-headings=atx" or "--atx-headers",
    "--extract-media=.",
    s.source,
  }, s.dir)
  if not out then
    return nil, err
  end
  local lines = vim.split(out, "\n", { plain = true })
  while #lines > 1 and lines[#lines] == "" do
    lines[#lines] = nil
  end
  return lines
end

-- Writes the buffer as `ext` to `out`.
local function build(s, lines, ext, out)
  local fmt = M.formats[ext]
  if fmt.kind == "csv" then
    return require("docview.ooxml").write_xlsx(out, csv_to_sheets(lines))
  end
  local md = s.dir .. "/document.md"
  vim.fn.writefile(lines, md)
  local cmd = { "pandoc", "--from=markdown", "--to=" .. fmt.to, "--resource-path=" .. s.dir, "--output=" .. out }
  if fmt.standalone then
    cmd[#cmd + 1] = "--standalone"
  end
  if fmt.reference and ext == s.ext then
    cmd[#cmd + 1] = "--reference-doc=" .. s.dir .. "/reference." .. ext
  end
  cmd[#cmd + 1] = md
  local ok, err = exec(cmd, s.dir)
  return ok ~= nil, err
end

-- pandoc copies every image in the style template into the new file, so a template that
-- still holds the document's own images would duplicate them on each save. Keep only the
-- images headers and footers use. Returns nil and an error when the copy fails.
local function make_reference(s)
  local ref = s.dir .. "/reference." .. s.ext
  local copied, err = vim.uv.fs_copyfile(s.source, ref)
  if not copied then
    return nil, err
  end
  if s.ext ~= "docx" then
    return true
  end
  if vim.fn.executable("unzip") == 0 or vim.fn.executable("zip") == 0 then
    -- The copy still keeps the styles; only its images can't be taken out.
    notify("zip and unzip are not installed, so images may be duplicated on each save ("
      .. require("docview.install").hint("zip") .. ")", vim.log.levels.WARN)
    return true
  end
  local function read(member)
    return exec({ "unzip", "-p", ref, member }) or ""
  end
  local listing = exec({ "unzip", "-Z1", ref }) or ""
  local keep = {}
  for member in listing:gmatch("[^\n]+") do
    if member:match("^word/_rels/header%d*%.xml%.rels$") or member:match("^word/_rels/footer%d*%.xml%.rels$") then
      for target in read(member):gmatch('Target="media/([^"]+)"') do
        keep[target] = true
      end
    end
  end
  local drop = {}
  for target in read("word/_rels/document.xml.rels"):gmatch('Target="media/([^"]+)"') do
    if not keep[target] then
      drop[#drop + 1] = "word/media/" .. target
    end
  end
  if #drop > 0 then
    exec(vim.list_extend({ "zip", "-q", "-d", ref }, drop))
  end
  return true
end

--- A spreadsheet as the CSV text edit mode shows (used to compare versions).
function M.csv_lines(path)
  return xlsx_to_csv(path)
end

local page_header = "── Page (%d+) of (%d+) ──"

-- The page `lnum` of a viewer buffer is on, from the header above it (both views have
-- them, the text view only for PDFs): the page, the page count, and how far down the page
-- `lnum` is (0–1).
local function page_at(buf, lnum)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for i = math.min(lnum, #lines), 1, -1 do
    local page, count = lines[i]:match(page_header)
    if page then
      local next_header = #lines + 1
      for j = lnum + 1, #lines do
        if lines[j]:match(page_header) then
          next_header = j
          break
        end
      end
      return tonumber(page), tonumber(count), (lnum - i) / math.max(1, next_header - i)
    end
  end
end

-- What the viewer shows at its cursor, to find it again in the text being edited: lines of
-- its text from there on, then the few before, and how far through the document it is
-- (0–1). The page view's text comes from the PDF its pages are drawn from.
local function reading_position(buf)
  local win = vim.fn.bufwinid(buf)
  if win == -1 then
    return
  end
  local lnum = vim.api.nvim_win_get_cursor(win)[1]
  local page, count, frac = page_at(buf, lnum)
  local st = require("docview.pages").state[buf]
  local text, at, ratio
  if st then
    if not (page and st.pdf) then
      return
    end
    text = require("docview.pages").page_text(st.pdf, page) or {}
    at = math.floor(frac * #text) + 1
    ratio = (page - 1 + frac) / count
  else
    text = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    at = lnum
    ratio = (lnum - 1) / math.max(1, #text)
  end
  local anchors = {}
  for i = at, math.min(#text, at + 40) do
    anchors[#anchors + 1] = text[i]
  end
  for i = at - 1, math.max(1, at - 20), -1 do
    anchors[#anchors + 1] = text[i]
  end
  return { anchors = anchors, ratio = ratio, page = page }
end

-- Letters and digits only, lowercased, single spaces: the PDF's text, the viewer's and the
-- Markdown then compare equal despite markup, punctuation and line breaks.
local function normalize(s)
  -- Typographic punctuation (U+2000–U+203F) and no-break spaces first; pandoc writes
  -- curly quotes and dashes as plain ones. Also the frames of tables (U+2500–U+257F).
  s = s:gsub("\226\128[\128-\191]", " "):gsub("\194\160", " "):gsub("\226[\148\149][\128-\191]", " ")
  return vim.trim((s:lower():gsub("[^%w\128-\255]+", " ")))
end

--- The line of `lines` where the text read in the viewer is (`where` from
--- reading_position): the first anchor found exactly once, else the first found anywhere,
--- at its occurrence nearest `where.ratio` of the way through; with none found, the line
--- `where.ratio` of the way through.
function M.locate(lines, where)
  local parts, line_at, starts, pos = {}, {}, {}, 1
  for i, line in ipairs(lines) do
    local n = normalize(line)
    if n ~= "" then
      parts[#parts + 1], line_at[#parts + 1], starts[#parts + 1] = n, i, pos
      pos = pos + #n + 1
    end
  end
  local doc = table.concat(parts, " ")
  local function line_of(offset)
    local lo, hi = 1, #starts
    while lo < hi do
      local mid = math.floor((lo + hi + 1) / 2)
      if starts[mid] <= offset then
        lo = mid
      else
        hi = mid - 1
      end
    end
    return line_at[lo]
  end

  local guess, nearest = where.ratio * #doc, nil
  for _, anchor in ipairs(where.anchors) do
    local needle = normalize(anchor)
    -- Short lines ("Introduction", a page number) turn up anywhere.
    if #needle >= 12 and not anchor:match(page_header) then
      local found, from = {}, 1
      while #found < 20 do
        local s = doc:find(needle, from, true)
        if not s then
          break
        end
        found[#found + 1], from = s, s + 1
      end
      if #found == 1 then
        return line_of(found[1])
      end
      if #found > 1 and not nearest then
        table.sort(found, function(a, b)
          return math.abs(a - guess) < math.abs(b - guess)
        end)
        nearest = found[1]
      end
    end
  end
  if nearest then
    return line_of(nearest)
  end
  return math.max(1, math.min(#lines, math.floor(where.ratio * #lines) + 1))
end

-- Shows the pages again from `page`, by default the one at the top of the preview.
local function refresh_preview(s, page)
  local pbuf = s.preview
  if not pbuf or not vim.api.nvim_buf_is_valid(pbuf) then
    return
  end
  if not page then
    local win = vim.fn.bufwinid(pbuf)
    page = win ~= -1 and page_at(pbuf, vim.fn.line("w0", win)) or nil
  end
  local pages = require("docview.pages")
  local old = pages.state[pbuf] and pages.state[pbuf].dir
  pages.show(pbuf, s.source, function(err)
    if vim.api.nvim_buf_is_valid(pbuf) then
      vim.bo[pbuf].modifiable = true
      vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "  Preview unavailable: " .. err })
      vim.bo[pbuf].modifiable = false
    end
  end, page)
  -- Each save makes a new cache entry; drop the one the preview no longer shows (unless
  -- another window still shows that version).
  if old and pages.state[pbuf] and pages.state[pbuf].dir ~= old and not pages.in_use(old) then
    vim.fn.delete(old, "rf")
  end
end

local function open_preview(s, buf, page)
  local pages = require("docview.pages")
  if not require("docview").config.edit.preview or not pages.available(s.source) then
    return
  end
  local pbuf = vim.api.nvim_create_buf(false, true)
  -- The name is only a label; another buffer may already have it.
  pcall(vim.api.nvim_buf_set_name, pbuf, "docview-preview://" .. s.source)
  vim.bo[pbuf].bufhidden = "wipe"
  vim.bo[pbuf].filetype = "docview"
  vim.b[pbuf].docview = { source = s.source, view = "preview" }
  local edit_win = vim.fn.bufwinid(buf)
  vim.api.nvim_open_win(pbuf, false, { split = "right", win = edit_win ~= -1 and edit_win or 0 })
  require("docview").set_keymaps(pbuf, { "toggle_view", "edit" })
  s.preview = pbuf
  refresh_preview(s, page or 1)
end

function M.save(buf, target)
  local s = M.sessions[buf]
  if not s then
    return
  end
  target = vim.fn.fnamemodify(target ~= "" and target or s.source, ":p")
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ext = vim.fn.fnamemodify(target, ":e"):lower()

  if target == s.source and not vim.bo[buf].modified then
    return notify("no changes to save")
  end

  local fmt = M.formats[ext]
  if target ~= s.source and not fmt then
    -- `:w notes.md` or `:w data.csv`: write the buffer as it is.
    local ok, err = pcall(vim.fn.writefile, lines, target)
    if not ok then
      return notify("not written: " .. tostring(err), vim.log.levels.ERROR)
    end
    return notify("wrote " .. vim.fn.fnamemodify(target, ":~:."))
  end
  if fmt.kind ~= s.fmt.kind then
    -- Markdown can't become a spreadsheet, nor CSV a document.
    local text, into, own = "Markdown", "a spreadsheet", "md"
    if s.fmt.kind == "csv" then
      text, into, own = "CSV", "a document", "csv"
    end
    return notify(("not saved: %s can't become %s (.%s); :w name.%s writes the %s as it is"):format(text, into, ext, own, text), vim.log.levels.ERROR)
  end

  -- Build next to the target so the final rename is atomic. The temporary name is short
  -- and hashed: the target's own name plus a suffix can exceed the file name limit.
  local tmp = ("%s/.docview-save-%d-%s.%s"):format(
    vim.fn.fnamemodify(target, ":h"),
    vim.uv.os_getpid(),
    vim.fn.sha256(target):sub(1, 12),
    ext
  )
  local built, ok, err = pcall(build, s, lines, ext, tmp)
  if not built then
    ok, err = false, ok
  end
  if not ok then
    vim.fn.delete(tmp)
    return notify("not saved: " .. tostring(err or "conversion failed"), vim.log.levels.ERROR)
  end

  -- Keep the version about to be overwritten (also when `:w other.docx` replaces a file).
  local every = require("docview").config.edit.backup ~= "session"
  if vim.uv.fs_stat(target) and (target ~= s.source or every or not s.backup) then
    local saved, berr = require("docview.history").backup(target)
    if not saved then
      vim.fn.delete(tmp)
      return notify("not saved: could not keep the previous version: " .. berr, vim.log.levels.ERROR)
    end
    if target == s.source then
      if not s.backup then
        notify("previous version kept in its history (:DocviewHistory)")
      end
      s.backup = saved
    end
  end

  local renamed, rerr = vim.uv.fs_rename(tmp, target)
  if not renamed then
    vim.fn.delete(tmp)
    return notify("not saved: " .. rerr, vim.log.levels.ERROR)
  end
  if target == s.source then
    vim.bo[buf].modified = false
    refresh_preview(s)
  end
  notify("saved " .. vim.fn.fnamemodify(target, ":~:."))
end

--- Leaves edit mode bookkeeping (the caller re-renders the buffer).
function M.stop(buf)
  local s = M.sessions[buf]
  if not s then
    return
  end
  M.sessions[buf] = nil
  vim.api.nvim_clear_autocmds({ group = group, buffer = buf })
  if s.preview and vim.api.nvim_buf_is_valid(s.preview) then
    require("docview.pages").stop(s.preview)
    vim.api.nvim_buf_delete(s.preview, { force = true })
  end
end

function M.start(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  local state = vim.b[buf].docview
  if not state or state.view == "preview" then
    return notify("not a document buffer", vim.log.levels.WARN)
  end
  if M.sessions[buf] then
    return
  end
  local path = state.source
  if vim.startswith(path, require("docview.history").root() .. "/") then
    return notify("this is an earlier version; restore it from :DocviewHistory to edit it", vim.log.levels.WARN)
  end
  local ext = vim.fn.fnamemodify(path, ":e"):lower()
  local fmt = M.formats[ext]
  if not fmt then
    local list = vim.tbl_keys(M.formats)
    table.sort(list)
    return notify(("can't edit .%s files (editable: .%s)"):format(ext, table.concat(list, ", .")), vim.log.levels.WARN)
  end
  if fmt.kind == "pandoc" and vim.fn.executable("pandoc") == 0 then
    return notify("editing needs pandoc (" .. require("docview.install").hint("pandoc") .. ")", vim.log.levels.WARN)
  end
  if fmt.kind == "csv" and (vim.fn.executable("unzip") == 0 or vim.fn.executable("zip") == 0) then
    return notify("editing spreadsheets needs zip and unzip", vim.log.levels.WARN)
  end

  local s = { source = path, ext = ext, fmt = fmt, dir = workdir(path) }
  if fmt.reference then
    local ok, rerr = make_reference(s)
    if not ok then
      return notify("could not open for editing: could not copy the document: " .. tostring(rerr), vim.log.levels.ERROR)
    end
  end
  local lines, err = to_text(s)
  if not lines then
    err = require("docview.install").pandoc_too_old(err) or err
    return notify("could not open for editing: " .. err, vim.log.levels.ERROR)
  end
  -- Read before the viewer's lines and page images go.
  local where = reading_position(buf)

  require("docview.pages").stop(buf)
  require("docview.style").stop(buf)
  for _, lhs in pairs(require("docview").config.keymaps) do
    if lhs then
      pcall(vim.keymap.del, "n", lhs, { buffer = buf })
    end
  end

  -- Start with an empty undo history so `u` can't bring back the viewer's text.
  local undolevels = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1
  vim.bo[buf].modifiable = true
  vim.bo[buf].buftype = "acwrite"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].undolevels = undolevels
  vim.bo[buf].modified = false
  vim.bo[buf].filetype = fmt.ft
  vim.b[buf].docview = { source = path, view = "edit", converter = fmt.kind == "csv" and "CSV" or "pandoc (Markdown)" }
  M.sessions[buf] = s

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = group,
    buffer = buf,
    callback = function(ev)
      M.save(buf, ev.file)
    end,
  })
  vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
    group = group,
    buffer = buf,
    callback = function()
      M.stop(buf)
    end,
  })

  if fmt.ft == "markdown" and require("docview.style").enabled() then
    require("docview.style").edit(buf)
  end

  -- Start where the viewer was, in the text and in the preview.
  local win = vim.fn.bufwinid(buf)
  if where and win ~= -1 then
    vim.api.nvim_win_set_cursor(win, { M.locate(lines, where), 0 })
    vim.api.nvim_win_call(win, function()
      vim.cmd("normal! zz")
    end)
  end
  open_preview(s, buf, where and where.page)
  notify(("editing %s as %s. :w saves it (earlier versions: :DocviewHistory), :e returns to the viewer"):format(
    vim.fn.fnamemodify(path, ":t"),
    fmt.kind == "csv" and "CSV" or "Markdown"
  ))
end

return M
