local history = require("docview.history")

local function write(file, content)
  local fd = assert(io.open(file, "wb"))
  fd:write(content)
  fd:close()
  return file
end

test("time_of reads the time from a version's name", function()
  eq(os.time({ year = 2026, month = 3, day = 4, hour = 5, min = 6, sec = 7 }), history.time_of("20260304-050607.docx"))
  eq(history.time_of("20260304-050607.docx"), history.time_of("20260304-050607-2.docx"))
  eq(nil, history.time_of("source"))
end)

test("versions_in lists the newest first, numbered saves of one second in order", function()
  local dir = tempdir()
  for _, name in ipairs({ "20260101-000000.docx", "20260102-000000.docx", "20260102-000000-2.docx", "20260102-000000-10.docx", "source" }) do
    write(dir .. "/" .. name, name)
  end
  local names = vim.tbl_map(function(v)
    return vim.fs.basename(v.file)
  end, history.versions_in(dir))
  eq({ "20260102-000000-10.docx", "20260102-000000-2.docx", "20260102-000000.docx", "20260101-000000.docx" }, names)
end)

test("same_content compares files piece by piece", function()
  local dir = tempdir()
  local big = string.rep("x", 200000)
  local a = write(dir .. "/a", big .. "1")
  eq(true, history.same_content(a, write(dir .. "/b", big .. "1")))
  eq(false, history.same_content(a, write(dir .. "/c", big .. "2")))
  eq(false, history.same_content(a, write(dir .. "/d", big)))
  eq(false, history.same_content(a, dir .. "/missing"))
  eq(true, history.same_content(write(dir .. "/e", ""), write(dir .. "/f", "")))
end)

test("label says one day, not one days", function()
  eq("1 day ago", (select(2, history.label(os.time() - 90000))))
  eq("2 days ago", (select(2, history.label(os.time() - 172800 - 60))))
end)

test("backup keeps a version once and adds one after a change", function()
  local doc = write(tempdir() .. "/report.docx", "one")
  local first = truthy(history.backup(doc))
  eq(first, history.backup(doc))
  write(doc, "two")
  local second = truthy(history.backup(doc))
  truthy(second ~= first, "a changed document gets a new version")
  eq(2, #history.versions(doc))
  eq({ doc }, vim.fn.readfile(history.dir(doc) .. "/source"))
end)
