local ooxml = require("docview.ooxml")

local function docx(body)
  local out = tempdir() .. "/test.docx"
  local xml = '<?xml version="1.0"?><w:document xmlns:w="w"><w:body>' .. body .. "</w:body></w:document>"
  return make_zip(out, { ["word/document.xml"] = xml })
end

test("unescape handles named and numeric entities", function()
  eq([[a & b < c > "d" 'e']], ooxml.unescape("a &amp; b &lt; c &gt; &quot;d&quot; &apos;e&apos;"))
  eq("é€", ooxml.unescape("&#233;&#x20AC;"))
  eq("&unknown;", ooxml.unescape("&unknown;"))
end)

test("unescape decodes each entity once", function()
  eq("&#65;", ooxml.unescape("&amp;#65;"))
  eq("&amp;", ooxml.unescape("&amp;amp;"))
end)

test("unescape keeps invalid character references as text", function()
  -- Out of range, a surrogate and zero are not characters XML can hold; leave the
  -- reference as plain text instead of dropping it or throwing.
  eq("&#999999999999999999999;", ooxml.unescape("&#999999999999999999999;"))
  eq("&#0;", ooxml.unescape("&#0;"))
  eq("&#xD800;", ooxml.unescape("&#xD800;"))
  eq("&#xDFFF;", ooxml.unescape("&#xDFFF;"))
  eq("&#x110000;", ooxml.unescape("&#x110000;"))
  eq("&#xZZ;", ooxml.unescape("&#xZZ;"))
  -- Valid references still decode.
  eq("A😀", ooxml.unescape("&#65;&#x1F600;"))
end)

test("is_number types numbers and keeps the rest text", function()
  for _, v in ipairs({ "0", "42", "-7", "3.14", ".5", "-0.5", "1e5", "1.5E-3", "123456789012345" }) do
    eq(true, ooxml.is_number(v), v)
  end
  for _, v in ipairs({ "1.", "007", "-01", "1234567890123456", "abc", "-", "", "1.e5", "e5", "1,000" }) do
    eq(false, ooxml.is_number(v), v)
  end
end)

test("docx reads tabs in every form, but not tab stops", function()
  skip_unless("zip", "unzip")
  local text = ooxml.docx(docx(table.concat({
    '<w:p><w:pPr><w:tabs><w:tab w:val="left" w:pos="720"/></w:tabs></w:pPr>',
    "<w:r><w:t>a</w:t><w:tab/><w:t>b</w:t><w:tab /><w:t>c</w:t></w:r></w:p>",
  })))
  eq("a\tb\tc\n", text)
end)

test("docx keeps table rows apart after an empty self-closing cell", function()
  skip_unless("zip", "unzip")
  local text = ooxml.docx(docx(table.concat({
    "<w:tbl><w:tr><w:tc><w:p><w:r><w:t>x</w:t></w:r></w:p></w:tc><w:tc/></w:tr></w:tbl>",
    "<w:p><w:r><w:t>after</w:t><w:br/><w:t>line</w:t></w:r></w:p>",
  })))
  eq("| x |  |\n\nafter\nline\n", text)
end)

test("docx reads entities, tabs, breaks, tables and blank paragraphs", function()
  skip_unless("zip", "unzip")
  local text = ooxml.docx(docx(table.concat({
    "<w:p><w:r><w:t>a &amp; b &lt; c</w:t></w:r></w:p>",
    "<w:p/>",
    "<w:p><w:r><w:t>tab</w:t><w:tab/><w:t>here</w:t><w:br/><w:t>next</w:t></w:r></w:p>",
    "<w:tbl><w:tr><w:tc><w:p><w:r><w:t>x</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>y</w:t></w:r></w:p></w:tc></w:tr></w:tbl>",
    "<w:p><w:r><w:t>after</w:t></w:r></w:p>",
  })))
  eq("a & b < c\n\ntab\there\nnext\n\n| x | y |\n\nafter\n", text)
end)

test("docx reads CDATA verbatim without decoding entities in it", function()
  skip_unless("zip", "unzip")
  local text = ooxml.docx(docx(table.concat({
    "<w:p><w:r><w:t><![CDATA[a & b < c]]></w:t></w:r></w:p>",
    "<w:p><w:r><w:t><![CDATA[keep &amp; as is]]></w:t></w:r></w:p>",
  })))
  eq("a & b < c\n\nkeep &amp; as is\n", text)
end)

test("xlsx_sheets reads a shared string in CDATA", function()
  skip_unless("zip", "unzip")
  local out = tempdir() .. "/cdata.xlsx"
  make_zip(out, {
    ["xl/workbook.xml"] = '<workbook><sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>',
    ["xl/_rels/workbook.xml.rels"] = '<Relationships><Relationship Id="rId1" Type="ws" Target="worksheets/sheet1.xml"/></Relationships>',
    ["xl/sharedStrings.xml"] = "<sst><si><t><![CDATA[a & b]]></t></si></sst>",
    ["xl/worksheets/sheet1.xml"] = '<worksheet><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c></row></sheetData></worksheet>',
  })
  local sheets = assert(ooxml.xlsx_sheets(out))
  eq("a & b", sheets[1].rows[1][1])
end)

test("pptx reads one line break for <a:br></a:br>", function()
  skip_unless("zip", "unzip")
  local out = tempdir() .. "/test.pptx"
  make_zip(out, {
    ["ppt/slides/slide1.xml"] = "<p:sld><a:p><a:r><a:t>one</a:t></a:r><a:br></a:br><a:r><a:t>two</a:t></a:r></a:p></p:sld>",
  })
  eq("## Slide 1\n\none\ntwo\n", ooxml.pptx(out))
end)

test("write_xlsx round-trips values, types and formulas", function()
  skip_unless("zip", "unzip")
  local out = tempdir() .. "/book.xlsx"
  truthy(ooxml.write_xlsx(out, {
    { name = "Data & more", rows = { { "name", "n", "id" }, { "a <b>", "1.5", "1234567890123456789" }, { "TRUE", "007", "=SUM(B2:B2)" } } },
    { name = "Two", rows = { {}, { "", "x" } } },
  }))
  local sheets = assert(ooxml.xlsx_sheets(out, { formulas = true }))
  eq("Data & more", sheets[1].name)
  eq({ "name", "n", "id" }, { sheets[1].rows[1][1], sheets[1].rows[1][2], sheets[1].rows[1][3] })
  eq("a <b>", sheets[1].rows[2][1])
  eq("1.5", sheets[1].rows[2][2])
  eq("1234567890123456789", sheets[1].rows[2][3])
  eq("TRUE", sheets[1].rows[3][1])
  eq("007", sheets[1].rows[3][2])
  eq("=SUM(B2:B2)", sheets[1].rows[3][3])
  eq("x", sheets[2].rows[2][2])
  -- The long number and the leading zero are text cells, the decimal a number.
  local xml = vim.system({ "unzip", "-p", out, "xl/worksheets/sheet1.xml" }, { text = true }):wait().stdout
  truthy(xml:find('<c r="B2"><v>1.5</v></c>', 1, true), xml)
  truthy(xml:find('<c r="C2" t="inlineStr">', 1, true), xml)
  truthy(xml:find('<c r="B3" t="inlineStr">', 1, true), xml)
end)

test("write_xlsx writes to a relative path from the current directory", function()
  skip_unless("zip", "unzip")
  local dir, cwd = tempdir(), vim.fn.getcwd()
  vim.cmd.cd(dir)
  local ok, err = pcall(ooxml.write_xlsx, "relative.xlsx", { { name = "S", rows = { { "1" } } } })
  vim.cmd.cd(cwd)
  truthy(ok, err)
  eq(1, vim.fn.filereadable(dir .. "/relative.xlsx"))
end)
