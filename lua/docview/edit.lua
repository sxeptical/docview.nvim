-- Edit mode: turns a document buffer into Markdown (Word, ODT, RTF) or CSV (Excel) and
-- rebuilds the original file on :w. Word and ODT files are rebuilt with the original as
-- pandoc's style template, so fonts, heading styles, margins, headers and footers survive.
-- Before a save overwrites a document, the version on disk goes to its history
-- (docview.history): on every save, or only the first of a session (config.edit.backup).
local M = {}

local byte = string.byte
local find = string.find
local gsub = string.gsub
local lower = string.lower
local sub = string.sub
local concat = table.concat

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
  local len = #v
  if len == 0 then
    return v
  end
  local b1, b2 = byte(v, 1), byte(v, len)
  if
    b1 == 32 or (b1 >= 9 and b1 <= 13)
    or b2 == 32 or (b2 >= 9 and b2 <= 13)
    or find(v, '[,"\n\r]')
    or (b1 == 35 and sub(v, 1, 11) == "### Sheet: ")
  then
    return '"' .. gsub(v, '"', '""') .. '"'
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
        if c > last then
          last = c
        end
      end
      local fields = {}
      for c = 1, last do
        fields[c] = csv_field(cells[c] or "")
      end
      local row_str = concat(fields, ",")
      if find(row_str, "\n", 1, true) then
        vim.list_extend(lines, vim.split(row_str, "\n", { plain = true }))
      else
        lines[#lines + 1] = row_str
      end
    end
  end
  return lines
end

local function row_empty(r)
  for i = 1, #r do
    if r[i] ~= "" then
      return false
    end
  end
  return true
end

--- Parses the edit buffer back into sheets ({ name, rows = { { values... } } }); quoted
--- fields may span lines. As in RFC 4180, a quote only starts a quoted field at the
--- beginning of a field, so `5" pipe` stays as typed.
function M.csv_to_sheets(lines)
  local sheets, ns = {}, 0
  local sheet, rows, nrows = nil, nil, 0
  local row, rn = {}, 0
  local field, fn = {}, 0
  local in_quotes = false

  local function take_field()
    if fn == 0 then
      return ""
    elseif fn == 1 then
      local v = field[1]
      field[1] = nil
      fn = 0
      return v
    end
    local v = concat(field, "", 1, fn)
    for k = 1, fn do
      field[k] = nil
    end
    fn = 0
    return v
  end

  for li = 1, #lines do
    local line = lines[li]
    if not in_quotes and byte(line, 1) == 35 and sub(line, 1, 11) == "### Sheet: " then
      rows = {}
      nrows = 0
      sheet = { name = sub(line, 12), rows = rows }
      ns = ns + 1
      sheets[ns] = sheet
    else
      if not sheet then
        rows = {}
        nrows = 0
        sheet = { name = "Sheet1", rows = rows }
        ns = ns + 1
        sheets[ns] = sheet
      end
      if not in_quotes and not find(line, '"', 1, true) then
        -- No quote, so the line is plain comma-separated fields.
        local start, n = 1, 0
        while true do
          local comma = find(line, ",", start, true)
          n = n + 1
          if not comma then
            row[n] = sub(line, start)
            break
          end
          row[n] = sub(line, start, comma - 1)
          start = comma + 1
        end
        nrows = nrows + 1
        rows[nrows] = row
        row = {}
      else
        if in_quotes then
          fn = fn + 1
          field[fn] = "\n"
        end
        local i, len = 1, #line
        while true do
          if in_quotes then
            local q = find(line, '"', i, true)
            if not q then
              if i <= len then
                fn = fn + 1
                field[fn] = sub(line, i)
              end
              break
            end
            if byte(line, q + 1) == 34 then
              fn = fn + 1
              field[fn] = sub(line, i, q)
              i = q + 2
            else
              if q > i then
                fn = fn + 1
                field[fn] = sub(line, i, q - 1)
              end
              in_quotes = false
              i = q + 1
              if i > len then
                rn = rn + 1
                row[rn] = take_field()
                break
              elseif byte(line, i) == 44 then
                rn = rn + 1
                row[rn] = take_field()
                i = i + 1
                if i > len then
                  rn = rn + 1
                  row[rn] = ""
                  break
                end
              else
                local comma = find(line, ",", i, true)
                if not comma then
                  fn = fn + 1
                  field[fn] = sub(line, i)
                  rn = rn + 1
                  row[rn] = take_field()
                  break
                end
                fn = fn + 1
                field[fn] = sub(line, i, comma - 1)
                rn = rn + 1
                row[rn] = take_field()
                i = comma + 1
                if i > len then
                  rn = rn + 1
                  row[rn] = ""
                  break
                end
              end
            end
          else
            if i > len then
              rn = rn + 1
              row[rn] = ""
              break
            end
            if byte(line, i) == 34 then
              i = i + 1
              local q = find(line, '"', i, true)
              if q and byte(line, q + 1) ~= 34 then
                local next_b = byte(line, q + 1)
                if not next_b then
                  rn = rn + 1
                  row[rn] = sub(line, i, q - 1)
                  break
                elseif next_b == 44 then
                  rn = rn + 1
                  row[rn] = sub(line, i, q - 1)
                  i = q + 2
                  if i > len then
                    rn = rn + 1
                    row[rn] = ""
                    break
                  end
                else
                  local prefix = sub(line, i, q - 1)
                  local comma = find(line, ",", q + 1, true)
                  if not comma then
                    rn = rn + 1
                    row[rn] = prefix .. sub(line, q + 1)
                    break
                  end
                  rn = rn + 1
                  row[rn] = prefix .. sub(line, q + 1, comma - 1)
                  i = comma + 1
                  if i > len then
                    rn = rn + 1
                    row[rn] = ""
                    break
                  end
                end
              else
                in_quotes = true
              end
            else
              local comma = find(line, ",", i, true)
              if not comma then
                rn = rn + 1
                row[rn] = sub(line, i)
                break
              end
              rn = rn + 1
              row[rn] = sub(line, i, comma - 1)
              i = comma + 1
              if i > len then
                rn = rn + 1
                row[rn] = ""
                break
              end
            end
          end
        end
        if not in_quotes then
          nrows = nrows + 1
          rows[nrows] = row
          row = {}
          rn = 0
        end
      end
    end
  end
  if in_quotes then
    rn = rn + 1
    row[rn] = take_field()
    nrows = nrows + 1
    rows[nrows] = row
  end

  local used = {}
  for _, s in ipairs(sheets) do
    local srows = s.rows
    while #srows > 0 and row_empty(srows[#srows]) do
      srows[#srows] = nil
    end
    -- Excel rejects names over 31 characters, with []:*?/\ or used twice.
    local base = gsub(vim.trim(s.name), "[%[%]:*?/\\]", "_")
    base = vim.fn.strcharpart(base, 0, 31)
    base = base ~= "" and base or "Sheet"
    local name, n = base, 2
    while used[lower(name)] do
      local suffix = (" (%d)"):format(n)
      name, n = vim.fn.strcharpart(base, 0, 31 - #suffix) .. suffix, n + 1
    end
    used[lower(name)] = true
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
  local zip_globs = { ["["] = "[[]", ["*"] = "[*]", ["?"] = "[?]" }
  local function read(member)
    return exec({ "unzip", "-p", ref, (member:gsub("[%[%*%?]", zip_globs)) }) or ""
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
      drop[#drop + 1] = ("word/media/" .. target):gsub("[%[%*%?]", zip_globs)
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
  if find(s, "[\128-\255]") then
    s = gsub(gsub(gsub(s, "\226\128[\128-\191]", " "), "\194\160", " "), "\226[\148\149][\128-\191]", " ")
  end
  return vim.trim((gsub(lower(s), "[^%w\128-\255]+", " ")))
end

--- The line of `lines` where the text read in the viewer is (`where` from
--- reading_position): the first anchor found exactly once, else the first found anywhere,
--- at its occurrence nearest `where.ratio` of the way through; with none found, the line
--- `where.ratio` of the way through.
function M.locate(lines, where)
  local parts, line_at, starts, pn, pos = {}, {}, {}, 0, 1
  for i = 1, #lines do
    local n = normalize(lines[i])
    if n ~= "" then
      pn = pn + 1
      parts[pn], line_at[pn], starts[pn] = n, i, pos
      pos = pos + #n + 1
    end
  end
  local doc = concat(parts, " ")
  local function line_of(offset)
    local lo, hi = 1, pn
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
      local first = find(doc, needle, 1, true)
      if first then
        local second = find(doc, needle, first + 1, true)
        if not second then
          return line_of(first)
        end
        if not nearest then
          local best, best_dist = first, math.abs(first - guess)
          local cur, count = second, 2
          while cur do
            local d = math.abs(cur - guess)
            if d < best_dist then
              best, best_dist = cur, d
            end
            if count >= 20 then
              break
            end
            cur = find(doc, needle, cur + 1, true)
            count = count + 1
          end
          nearest = best
        end
      end
    end
  end
  if nearest then
    return line_of(nearest)
  end
  return math.max(1, math.min(#lines, math.floor(where.ratio * #lines) + 1))
end

-- Shows the pages of `source` again in the preview buffer `pbuf` from `page`, by default
-- the one at the top of the preview.
local function refresh_preview(source, pbuf, page)
  if not pbuf or not vim.api.nvim_buf_is_valid(pbuf) then
    return
  end
  if not page then
    local win = vim.fn.bufwinid(pbuf)
    page = win ~= -1 and page_at(pbuf, vim.fn.line("w0", win)) or nil
  end
  local pages = require("docview.pages")
  local old = pages.state[pbuf] and pages.state[pbuf].dir
  pages.show(pbuf, source, function(err)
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

--- Refreshes the page preview of `source` in `pbuf` (form mode and edit mode share it).
function M.refresh_preview(source, pbuf, page)
  return refresh_preview(source, pbuf, page)
end

--- Opens a page preview of `source` in a split to the right of `buf`, from `page`.
--- Returns the preview buffer, or nil when previews are off or pages can't be shown.
function M.open_preview(source, buf, page)
  local pages = require("docview.pages")
  if not require("docview").config.edit.preview or not pages.available(source) then
    return
  end
  local pbuf = vim.api.nvim_create_buf(false, true)
  -- The name is only a label; another buffer may already have it.
  pcall(vim.api.nvim_buf_set_name, pbuf, "docview-preview://" .. source)
  vim.bo[pbuf].bufhidden = "wipe"
  vim.bo[pbuf].filetype = "docview"
  vim.b[pbuf].docview = { source = source, view = "preview" }
  local edit_win = vim.fn.bufwinid(buf)
  vim.api.nvim_open_win(pbuf, false, { split = "right", win = edit_win ~= -1 and edit_win or 0 })
  require("docview").set_keymaps(pbuf, { "toggle_view", "edit", "form" })
  refresh_preview(source, pbuf, page or 1)
  return pbuf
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
    refresh_preview(s.source, s.preview)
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
  if s.dir and vim.startswith(s.dir, require("docview.cache").root() .. "/edit/") then
    vim.fn.delete(s.dir, "rf")
  end
end

function M.start(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  local state = vim.b[buf].docview
  if not state or state.view == "preview" then
    return notify("not a document buffer", vim.log.levels.WARN)
  end
  if state.view == "form" then
    return notify("can't edit while filling a form; :w saves it, :e returns to the viewer (:e! drops unsaved changes)", vim.log.levels.WARN)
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
      vim.fn.delete(s.dir, "rf")
      return notify("could not open for editing: could not copy the document: " .. tostring(rerr), vim.log.levels.ERROR)
    end
  end
  local lines, err = to_text(s)
  if not lines then
    vim.fn.delete(s.dir, "rf")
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
  s.preview = M.open_preview(s.source, buf, where and where.page)
  notify(("editing %s as %s. :w saves it (earlier versions: :DocviewHistory), :e returns to the viewer"):format(
    vim.fn.fnamemodify(path, ":t"),
    fmt.kind == "csv" and "CSV" or "Markdown"
  ))
end

return M
