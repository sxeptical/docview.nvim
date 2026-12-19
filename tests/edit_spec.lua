local edit = require("docview.edit")

test("csv_field quotes only what needs it", function()
  eq("plain", edit.csv_field("plain"))
  eq('"a,b"', edit.csv_field("a,b"))
  eq('"say ""hi"""', edit.csv_field('say "hi"'))
  eq('" padded "', edit.csv_field(" padded "))
  eq('"two\nlines"', edit.csv_field("two\nlines"))
  -- Would read back as the start of a new sheet.
  eq('"### Sheet: x"', edit.csv_field("### Sheet: x"))
end)

test("csv fields with commas, quotes, newlines and empty values round-trip", function()
  local rows = {
    { "a,b", 'say "hi"', "" },
    { "multi\nline", "", "end" },
  }
  local lines = { "### Sheet: S" }
  for _, row in ipairs(rows) do
    local fields = {}
    for c, v in ipairs(row) do
      fields[c] = edit.csv_field(v)
    end
    vim.list_extend(lines, vim.split(table.concat(fields, ","), "\n", { plain = true }))
  end
  local sheets = edit.csv_to_sheets(lines)
  eq(rows[1], sheets[1].rows[1])
  eq(rows[2], sheets[1].rows[2])
end)

test("csv_to_sheets splits sheets and cleans up their names", function()
  local sheets = edit.csv_to_sheets({
    "### Sheet: a/b",
    "1",
    "",
    "### Sheet: A/B",
    '"### Sheet: not a sheet"',
    "",
    "### Sheet: " .. string.rep("x", 40),
  })
  eq({ "a_b", "A_B (2)", string.rep("x", 31) }, { sheets[1].name, sheets[2].name, sheets[3].name })
  eq({ { "1" } }, sheets[1].rows)
  eq({ { "### Sheet: not a sheet" } }, sheets[2].rows)
end)

test("a spreadsheet survives editing as CSV", function()
  skip_unless("zip", "unzip")
  local ooxml = require("docview.ooxml")
  local out = tempdir() .. "/book.xlsx"
  local sheets = {
    { name = "One", rows = { { "a,b", 'q"', "### Sheet: x" }, { "", "2", "=B2*2" } } },
    { name = "Two", rows = { { "multi\nline" } } },
  }
  truthy(ooxml.write_xlsx(out, sheets))
  local again = tempdir() .. "/again.xlsx"
  truthy(ooxml.write_xlsx(again, edit.csv_to_sheets(edit.csv_lines(out))))
  eq(edit.csv_lines(out), edit.csv_lines(again))
  local read = ooxml.xlsx_sheets(again, { formulas = true })
  eq("### Sheet: x", read[1].rows[1][3])
  eq("=B2*2", read[1].rows[2][3])
  eq("multi\nline", read[2].rows[1][1])
end)

-- An edit session as edit.start would make it, without converting anything.
local function session(ext)
  local dir = tempdir()
  local buf = vim.api.nvim_create_buf(true, false)
  local source = dir .. "/doc." .. ext
  vim.fn.writefile({ "original" }, source)
  edit.sessions[buf] = { source = source, ext = ext, fmt = edit.formats[ext], dir = dir }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# Heading", "", "text" })
  vim.bo[buf].modified = true
  return buf, dir
end

test("a document can't be saved as a spreadsheet", function()
  local buf, dir = session("docx")
  local seen = notifications(function()
    edit.save(buf, dir .. "/out.xlsx")
  end)
  edit.sessions[buf] = nil
  eq(0, vim.fn.filereadable(dir .. "/out.xlsx"))
  truthy(seen[1].msg:find("Markdown can't become a spreadsheet", 1, true), seen[1].msg)
  eq(vim.log.levels.ERROR, seen[1].level)
end)

test(":w name.md writes the text as it is", function()
  local buf, dir = session("docx")
  notifications(function()
    edit.save(buf, dir .. "/notes.md")
  end)
  edit.sessions[buf] = nil
  eq({ "# Heading", "", "text" }, vim.fn.readfile(dir .. "/notes.md"))
end)

test("editing a .docx without zip keeps the styles and warns", function()
  skip_unless("pandoc")
  local dir = tempdir()
  local docx = dir .. "/doc.docx"
  vim.system({ "pandoc", "--from=markdown", "--output=" .. docx }, { stdin = "# Title\n\ntext\n" }):wait()
  truthy(vim.fn.filereadable(docx) == 1, "pandoc made no docx")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.b[buf].docview = { source = docx, view = "text" }
  require("docview").config.edit.preview = false
  -- Hide zip and unzip.
  local executable = vim.fn.executable
  vim.fn.executable = function(bin)
    if bin == "zip" or bin == "unzip" then
      return 0
    end
    return executable(bin)
  end
  local ok, seen = pcall(notifications, function()
    edit.start(buf)
  end)
  vim.fn.executable = executable
  truthy(ok, seen)
  local s = truthy(edit.sessions[buf], "not editing: " .. vim.inspect(seen))
  eq(1, vim.fn.filereadable(s.dir .. "/reference.docx"))
  truthy(seen[1].msg:find("zip and unzip are not installed", 1, true), vim.inspect(seen))
  truthy(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]:find("Title", 1, true))
  edit.stop(buf)
end)

test("locate finds the viewer's text despite markup, wrapping and curly quotes", function()
  local md = {
    "# Intro",
    "",
    "Some **opening** words that say very little.",
    "",
    "| Name | Value |",
    "|------|-------|",
    "| Alpha widget | 42 |",
    "",
    "It's the paragraph we were reading on page eight, which runs on for a while.",
  }
  -- As pdftotext gives it: wrapped, curly apostrophe, table cells spaced out.
  local where = { anchors = { "It’s the paragraph we were reading on", "page eight, which runs on" }, ratio = 0 }
  eq(9, edit.locate(md, where))
  eq(7, edit.locate(md, { anchors = { "Alpha widget   42" }, ratio = 0 }))
end)

test("edit mode keeps its preview split, skips viewer keys there, and refreshes it on save", function()
  skip_unless("pandoc")
  local dir = tempdir()
  local docx = dir .. "/doc.docx"
  local r = vim.system({ "pandoc", "--from=markdown", "--output=" .. docx }, { stdin = "# Title\n\ntext\n" }):wait()
  assert(r.code == 0, r.stderr)
  local docview = require("docview")
  local pages = require("docview.pages")
  local old_available, old_show, old_stop = pages.available, pages.show, pages.stop
  local old_preview = docview.config.edit.preview
  local shown, stopped = {}, {}
  pages.available = function()
    return true
  end
  pages.show = function(pbuf, path, _, page)
    shown[#shown + 1] = { buf = pbuf, path = path, page = page }
  end
  pages.stop = function(pbuf)
    stopped[#stopped + 1] = pbuf
  end
  docview.config.edit.preview = true
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  vim.b[buf].docview = { source = docx, view = "text" }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# Title", "", "text" })
  local ok, err = pcall(function()
    edit.start(buf)
    local s = truthy(edit.sessions[buf], "not editing")
    local pbuf = truthy(s.preview, "edit mode did not keep its preview buffer")
    eq(true, vim.api.nvim_buf_is_valid(pbuf))
    eq("docview-preview://" .. docx, vim.api.nvim_buf_get_name(pbuf))
    truthy(#shown >= 1, "preview did not show pages")
    eq(pbuf, shown[1].buf)
    eq(docx, shown[1].path)
    local keys = {}
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(pbuf, "n")) do
      keys[m.lhs] = true
    end
    truthy(not keys["i"], "edit key i should be skipped in the preview")
    truthy(not keys["gf"], "form key gf should be skipped in the preview")
    local before = #shown
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# Title", "", "text", "more" })
    vim.bo[buf].modified = true
    edit.save(buf, "")
    truthy(#shown > before, "edit.save did not refresh the preview")
    eq(pbuf, shown[#shown].buf)
    eq(docx, shown[#shown].path)
    local preview_buf = pbuf
    edit.stop(buf)
    eq(nil, edit.sessions[buf])
    eq(false, vim.api.nvim_buf_is_valid(preview_buf))
    local was_stopped = false
    for _, b in ipairs(stopped) do
      if b == preview_buf then
        was_stopped = true
      end
    end
    truthy(was_stopped, "edit.stop did not stop the preview")
  end)
  pages.available, pages.show, pages.stop = old_available, old_show, old_stop
  docview.config.edit.preview = old_preview
  if not ok then
    if edit.sessions[buf] then
      pcall(edit.stop, buf)
    end
    error(err, 0)
  end
end)

test("locate prefers a unique anchor, then the occurrence nearest the position", function()
  local md = { "repeated heading text", "x", "unique line of text here", "x", "repeated heading text" }
  eq(3, edit.locate(md, { anchors = { "repeated heading text", "unique line of text here" }, ratio = 0 }))
  eq(5, edit.locate(md, { anchors = { "repeated heading text" }, ratio = 0.9 }))
  eq(1, edit.locate(md, { anchors = { "repeated heading text" }, ratio = 0 }))
end)

