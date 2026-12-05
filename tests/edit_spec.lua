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

test("csv_to_sheets keeps a quote inside an unquoted field", function()
  local sheets = edit.csv_to_sheets({ '5" pipe,2', "next,row" })
  eq({ { '5" pipe', "2" }, { "next", "row" } }, sheets[1].rows)
end)

test("csv_to_sheets reads quoted fields across lines and escaped quotes", function()
  local sheets = edit.csv_to_sheets({ 'a,"multi', 'line ""q""",b', "c" })
  eq({ { "a", 'multi\nline "q"', "b" }, { "c" } }, sheets[1].rows)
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

test("csv_to_sheets names a sheet without a header", function()
  eq("Sheet1", edit.csv_to_sheets({ "1,2" })[1].name)
end)

test("csv_to_sheets limits sheet names by characters, not bytes", function()
  -- Excel counts characters (31 at most), so a name within the limit stays as it is,
  -- even when it is longer in UTF-8 bytes.
  local name = string.rep("漢", 20)
  eq(name, edit.csv_to_sheets({ "### Sheet: " .. name })[1].name)
  -- A name over the limit is cut to 31 characters, never through a UTF-8 character.
  local cut = edit.csv_to_sheets({ "### Sheet: " .. string.rep("é", 40) })[1].name
  eq(string.rep("é", 31), cut)
  eq(31, vim.fn.strchars(cut))
  eq(#cut, vim.fn.strchars(cut) * 2)
  -- The suffix for a repeated name counts characters too.
  local sheets = edit.csv_to_sheets({
    "### Sheet: " .. string.rep("é", 31),
    "### Sheet: " .. string.rep("é", 31),
  })
  eq(string.rep("é", 27) .. " (2)", sheets[2].name)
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

test("a spreadsheet can't be saved as a document", function()
  local buf, dir = session("xlsx")
  local seen = notifications(function()
    edit.save(buf, dir .. "/out.docx")
  end)
  edit.sessions[buf] = nil
  eq(0, vim.fn.filereadable(dir .. "/out.docx"))
  truthy(seen[1].msg:find("CSV can't become a document", 1, true), seen[1].msg)
end)

test(":w name.md writes the text as it is", function()
  local buf, dir = session("docx")
  notifications(function()
    edit.save(buf, dir .. "/notes.md")
  end)
  edit.sessions[buf] = nil
  eq({ "# Heading", "", "text" }, vim.fn.readfile(dir .. "/notes.md"))
end)

test(":w to a folder that doesn't exist reports the error", function()
  local buf, dir = session("docx")
  local seen = notifications(function()
    edit.save(buf, dir .. "/missing/notes.md")
  end)
  edit.sessions[buf] = nil
  truthy(seen[1].msg:find("not written", 1, true), seen[1].msg)
end)

test("saving a document whose name is near the file name limit works", function()
  skip_unless("zip", "unzip")
  local ooxml = require("docview.ooxml")
  local dir = tempdir()
  -- The name fits on disk, but a temporary name made from it plus a suffix would not.
  local source = dir .. "/" .. string.rep("a", 245) .. ".xlsx"
  vim.fn.writefile({ "original" }, source)
  local buf = vim.api.nvim_create_buf(true, false)
  edit.sessions[buf] = { source = source, ext = "xlsx", fmt = edit.formats.xlsx, dir = dir }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "### Sheet: S", "a,1" })
  vim.bo[buf].modified = true
  local seen = notifications(function()
    edit.save(buf, "")
  end)
  local sheets = ooxml.xlsx_sheets(source)
  edit.stop(buf)
  truthy(sheets, "the saved document can be read back")
  eq({ "a", "1" }, sheets[1].rows[1])
  local saved
  for _, msg in ipairs(seen) do
    if msg.msg:find("saved", 1, true) then
      saved = msg
    end
  end
  truthy(saved, vim.inspect(seen))
  eq(vim.log.levels.INFO, saved.level)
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

test("locate prefers a unique anchor, then the occurrence nearest the position", function()
  local md = { "repeated heading text", "x", "unique line of text here", "x", "repeated heading text" }
  eq(3, edit.locate(md, { anchors = { "repeated heading text", "unique line of text here" }, ratio = 0 }))
  eq(5, edit.locate(md, { anchors = { "repeated heading text" }, ratio = 0.9 }))
  eq(1, edit.locate(md, { anchors = { "repeated heading text" }, ratio = 0 }))
end)

test("locate falls back to the same share of the document", function()
  local md = {}
  for i = 1, 100 do
    md[i] = "line " .. i
  end
  eq(41, edit.locate(md, { anchors = { "nothing like this anywhere" }, ratio = 0.4 }))
  eq(100, edit.locate(md, { anchors = {}, ratio = 1 }))
end)
