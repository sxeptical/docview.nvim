local docview = require("docview")

-- A buffer as edit mode leaves it, with unsaved changes.
local function editing_buffer(view)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# my unsaved edit" })
  vim.bo[buf].modified = true
  vim.b[buf].docview = { source = "/tmp/doc.docx", view = view }
  return buf
end

for _, view in ipairs({ "edit", "preview" }) do
  for _, action in ipairs({ "toggle", "reload" }) do
    test(("%s leaves %s buffers alone"):format(action, view), function()
      local buf = editing_buffer(view)
      local seen = notifications(docview[action])
      eq({ "# my unsaved edit" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      eq(view, vim.b[buf].docview.view)
      eq(vim.log.levels.WARN, seen[1].level)
    end)
  end
end

test("toggle keeps the view and the position when pages can't be shown", function()
  local dir = tempdir()
  local file = dir .. "/book.epub"
  vim.fn.writefile({ "not really an epub" }, file)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local lines = {}
  for i = 1, 100 do
    lines[i] = "line " .. i
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.b[buf].docview = { source = file, view = "text" }
  vim.api.nvim_win_set_cursor(0, { 50, 0 })
  local seen = notifications(docview.toggle)
  eq(50, vim.api.nvim_win_get_cursor(0)[1])
  eq("text", vim.b[buf].docview.view)
  eq(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  truthy(seen[1].msg:find("page view unavailable", 1, true), seen[1].msg)
end)

test("toggle leaves Markdown files alone when Markdown styling is off", function()
  local old_markdown, old_style = docview.config.markdown_files, docview.config.style_markdown
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# Title", "", "text" })
  vim.bo[buf].filetype = "markdown"
  local style = require("docview.style")
  local ok, err = pcall(function()
    for _, config in ipairs({ "markdown_files", "style_markdown" }) do
      docview.config.markdown_files, docview.config.style_markdown = old_markdown, old_style
      docview.config[config] = false
      docview.toggle()
      eq(false, style.editing(buf), config .. " = false")
    end
  end)
  docview.config.markdown_files, docview.config.style_markdown = old_markdown, old_style
  if not ok then
    error(err, 0)
  end
end)

test("renders documents whose extension is in mixed case", function()
  local dir = tempdir()
  local file = dir .. "/Report.DocX"
  vim.fn.writefile({ "not a real document" }, file)
  local old_ignore, old_converters = vim.o.fileignorecase, docview.converters.docx
  -- As on a case-sensitive file system: the packaged upper- and lower-case patterns miss this.
  vim.o.fileignorecase = false
  docview.converters.docx = {
    { name = "test", ft = "text", available = function() return true end, run = function() return "Hello docview" end },
  }
  local ok, err = pcall(function()
    docview.register()
    vim.cmd("edit " .. vim.fn.fnameescape(file))
    eq("text", vim.b.docview and vim.b.docview.view)
    eq({ "Hello docview" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  end)
  vim.o.fileignorecase = old_ignore
  docview.converters.docx = old_converters
  if not ok then
    error(err, 0)
  end
end)

test("replacing the whole converters table affects conversion", function()
  local old = docview.converters
  local ok, err = pcall(function()
    docview.converters = {
      tst = {
        { name = "whole", ft = "text", available = function() return true end, run = function() return "whole table" end },
      },
    }
    local text, conv = docview.convert("/x/a.tst", "tst")
    eq("whole table", text)
    eq("whole", conv.name)
    -- Assigning one extension still works too.
    docview.converters.tst = {
      { name = "field", ft = "text", available = function() return true end, run = function() return "field" end },
    }
    text, conv = docview.convert("/x/a.tst", "tst")
    eq("field", text)
    eq("field", conv.name)
  end)
  docview.converters = old
  if not ok then
    error(err, 0)
  end
end)

test("a converter killed by a signal is a failure, not partial text", function()
  local old = docview.converters.tst
  local killed = {
    name = "killed",
    available = function() return true end,
    argv = function() return { "sh", "-c", "printf partial; kill -TERM $$" } end,
  }
  local good = {
    name = "good",
    ft = "text",
    available = function() return true end,
    run = function() return "good text" end,
  }
  docview.converters.tst = { killed, good }
  local ok, err = pcall(function()
    local text, conv = docview.convert("/tmp/x.tst", "tst")
    eq("good text", text)
    eq("good", conv.name)
    local done, got, got_conv = false, nil, nil
    docview.convert_async("/tmp/x.tst", "tst", function(t, c)
      got, got_conv, done = t, c, true
    end)
    truthy(vim.wait(5000, function() return done end), "convert_async did not finish")
    eq("good text", got)
    eq("good", got_conv.name)
  end)
  docview.converters.tst = old
  if not ok then
    error(err, 0)
  end
end)

test("a late conversion does not replace an unreadable document's message", function()
  local dir = tempdir()
  local file = dir .. "/gone.pdf"
  vim.fn.writefile({ "x" }, file)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local pending, old = nil, docview.convert_async
  docview.convert_async = function(_, _, cb)
    pending = cb
  end
  local ok, err = pcall(function()
    docview.render(buf, file, "text")
    vim.fn.delete(file)
    docview.render(buf, file, "text")
    local wanted = { "docview: cannot read " .. file }
    eq(wanted, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    -- The conversion started before the file was deleted finishes late.
    pending("TEXT OF THE OLD DOCUMENT", { name = "stub", ft = "text" })
    eq(wanted, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  end)
  docview.convert_async = old
  if not ok then
    error(err, 0)
  end
end)

test("a converter that runs too long is reported as timed out", function()
  local old_timeout, old = docview.config.timeout, docview.converters.tst
  docview.config.timeout = 100
  docview.converters.tst = {
    { name = "slow", available = function() return true end, argv = function() return { "sleep", "5" } end },
  }
  local ok, err = pcall(function()
    local text, errors = docview.convert("/tmp/x.tst", "tst")
    eq(nil, text)
    truthy(errors[1]:find("timed out", 1, true), errors[1])
    local done, got, async_errors = false, nil, nil
    docview.convert_async("/tmp/x.tst", "tst", function(t, e)
      got, async_errors, done = t, e, true
    end)
    truthy(vim.wait(5000, function() return done end), "convert_async did not finish")
    eq(nil, got)
    truthy(async_errors[1]:find("timed out", 1, true), async_errors[1])
  end)
  docview.config.timeout, docview.converters.tst = old_timeout, old
  if not ok then
    error(err, 0)
  end
end)

test("text_lines trims pages without changing their text", function()
  local page1 = "\239\187\191\r\n\r\n  first line with trailing spaces   \r\n\tsecond line\r\n"
  local page2 = "\r\n\r\n"
  local page3 = "\r\nthird page\r\n"
  local text = page1 .. "\f" .. page2 .. "\f" .. page3 .. "\f"
  eq({
    "── Page 1 of 3 ──",
    "  first line with trailing spaces   ",
    "\tsecond line",
    "",
    "── Page 2 of 3 ──",
    "",
    "",
    "── Page 3 of 3 ──",
    "third page",
  }, docview.text_lines("/x/a.pdf", "pdf", text, { ft = "text" }))
  eq({ "Hello", "World" }, docview.text_lines("/x/a.docx", "docx", "\239\187\191Hello\r\nWorld\r\n\r\n", { ft = "text" }))
end)

test("text_lines turns a failure into advice", function()
  local lines, ft = docview.text_lines("/x/doc.pptx", "pptx", nil, { "built-in: failed" })
  eq("text", ft)
  truthy(vim.tbl_contains(lines, "built-in: failed"))
end)

test("text_lines splits PDF pages", function()
  local lines = docview.text_lines("/x/doc.pdf", "pdf", "one\ftwo\f", { ft = "text" })
  eq({ "── Page 1 of 2 ──", "one", "", "── Page 2 of 2 ──", "two" }, lines)
end)

-- A buffer with the page headers of a three-page document; the cursor is on line 1.
local function pages_buffer()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local lines = {}
  for i = 1, 3 do
    lines[#lines + 1] = ("── Page %d of 3 ──"):format(i)
    lines[#lines + 1] = "text of page " .. i
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

test("goto_page lands on a page's header, in either direction", function()
  pages_buffer()
  docview.goto_page(3)
  eq(5, vim.api.nvim_win_get_cursor(0)[1])
  -- The page already on screen: its header, without moving away.
  docview.goto_page(3)
  eq(5, vim.api.nvim_win_get_cursor(0)[1])
  -- Backwards from there wraps around to the first page.
  docview.goto_page(1)
  eq(1, vim.api.nvim_win_get_cursor(0)[1])
  -- A string, as :DocviewPage passes it, works the same.
  docview.goto_page("2")
  eq(3, vim.api.nvim_win_get_cursor(0)[1])
end)

test("goto_page names a page too large to be represented as the user typed it", function()
  pages_buffer()
  for _, given in ipairs({ "99999999999999999999", "1e20" }) do
    local seen = notifications(function()
      docview.goto_page(given)
    end)
    eq(vim.log.levels.WARN, seen[1].level)
    truthy(seen[1].msg:find(given, 1, true), seen[1].msg)
  end
  -- Ordinary out-of-range numbers keep their existing message.
  local seen = notifications(function()
    docview.goto_page(9)
  end)
  eq("docview: no page 9; the document has 3 pages", seen[1].msg)
end)

test("goto_page 1 on a single-page PDF goes to the top", function()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line 1", "line 2", "line 3" })
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.b[buf].docview = { source = "/x/one.pdf", view = "text" }
  local seen = notifications(function()
    docview.goto_page(1)
  end)
  eq({}, seen)
  eq(1, vim.api.nvim_win_get_cursor(0)[1])
  -- The only other page number is out of range, with the usual message.
  seen = notifications(function()
    docview.goto_page(2)
  end)
  eq(vim.log.levels.WARN, seen[1].level)
  eq("docview: no page 2; the document has 1 page", seen[1].msg)
  -- A document that is not paged keeps the no-headers message.
  vim.b[buf].docview = { source = "/x/notes.docx", view = "text" }
  seen = notifications(function()
    docview.goto_page(1)
  end)
  eq(vim.log.levels.WARN, seen[1].level)
  truthy(seen[1].msg:find("no page headers", 1, true), seen[1].msg)
end)

test("goto_page says what went wrong", function()
  pages_buffer()
  docview.goto_page(2)
  -- A page the document doesn't have: how many there are, and no move.
  local seen = notifications(function()
    docview.goto_page(9)
  end)
  eq(vim.log.levels.WARN, seen[1].level)
  truthy(seen[1].msg:find("3 pages", 1, true), seen[1].msg)
  eq(3, vim.api.nvim_win_get_cursor(0)[1])
  -- Not a page number at all.
  seen = notifications(function()
    docview.goto_page("many")
  end)
  eq(vim.log.levels.WARN, seen[1].level)
  truthy(seen[1].msg:find("not a page number", 1, true), seen[1].msg)
  -- A buffer with no headers (the text view of a document that isn't a PDF).
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# Title", "", "no page headers here" })
  seen = notifications(function()
    docview.goto_page(2)
  end)
  eq(vim.log.levels.WARN, seen[1].level)
  truthy(seen[1].msg:find("no page headers", 1, true), seen[1].msg)
end)

test("a handler added after docview does not also read a document", function()
  local dir = tempdir()
  local file = dir .. "/late.docx"
  vim.fn.writefile({ "x" }, file)
  local old = docview.converters.docx
  docview.converters.docx = {
    { name = "test", ft = "text", available = function() return true end, run = function() return "DOC" end },
  }
  local ok, err = pcall(function()
    docview.register()
    -- Like zipPlugin, sourced after docview, for the same documents.
    local late = vim.api.nvim_create_autocmd("BufReadCmd", {
      pattern = "*.docx",
      callback = function()
        vim.api.nvim_buf_set_lines(0, -1, -1, false, { "ZIP" })
      end,
    })
    local edited, edit_err = pcall(vim.cmd, "edit " .. vim.fn.fnameescape(file))
    pcall(vim.api.nvim_del_autocmd, late)
    if not edited then
      error(edit_err, 0)
    end
    eq({ "DOC" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  end)
  docview.converters.docx = old
  if not ok then
    error(err, 0)
  end
end)

test("the plugin defines its commands and DocviewPage passes a page", function()
  local root = vim.env.DOCVIEW_ROOT
  if not root or root == "" then
    root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
  end
  local old = vim.g.loaded_docview
  vim.g.loaded_docview = nil
  local ok, err = pcall(function()
    dofile(root .. "/plugin/docview.lua")
    local cmds = vim.api.nvim_get_commands({})
    local want = {
      DocviewOpen = { nargs = "0", desc = "Open the current document in its default application" },
      DocviewReload = { nargs = "0", desc = "Re-convert the current document" },
      DocviewInfo = { nargs = "0", desc = "Show which converter rendered the current document" },
      DocviewEdit = { nargs = "0", desc = "Edit the current document as Markdown (Word, ODT, RTF) or CSV (Excel)" },
      DocviewHistory = { nargs = "?", complete = "file", desc = "Earlier versions of a document: open, compare or restore them" },
      DocviewToggle = { nargs = "0", desc = "Switch between page images and text" },
      DocviewPage = { nargs = "?", desc = "Go to a page of the current document; without a number, it asks for one" },
      DocviewClearCache = { nargs = "0", bang = true, desc = "Clean up old cached pages and backups now; with ! delete all cached pages not in use" },
      DocviewCleanCache = { nargs = "0", desc = "Deprecated: use :DocviewClearCache" },
    }
    for name, spec in pairs(want) do
      truthy(cmds[name], name .. " is defined")
      eq(spec.nargs, cmds[name].nargs, name)
      eq(spec.complete, cmds[name].complete, name)
      eq(spec.bang or false, cmds[name].bang, name)
      -- Lua callbacks expose their description as the definition (:command, palettes).
      eq(spec.desc, cmds[name].definition, name)
    end
    pages_buffer()
    vim.cmd("DocviewPage 3")
    eq(5, vim.api.nvim_win_get_cursor(0)[1])
  end)
  vim.g.loaded_docview = old
  if not ok then
    error(err, 0)
  end
end)

test("a command argument with a newline reaches the function intact", function()
  local history = require("docview.history")
  local old_pick = history.pick
  local got
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local name = "/tmp/docview-a\nb.txt"
  pcall(vim.api.nvim_buf_set_name, buf, name)
  local ok, err = pcall(function()
    history.pick = function(args)
      got = args
    end
    vim.cmd("DocviewHistory %")
    eq(name, got)
  end)
  history.pick = old_pick
  if not ok then
    error(err, 0)
  end
end)

test("a document left out of extensions is left to the zip plugin", function()
  skip_unless("unzip", "zip")
  local dir = tempdir()
  local file = dir .. "/late.docx"
  make_zip(file, { ["marker.txt"] = "UNIQUE-CONTENT" })
  local defaults = { "pdf", "docx", "doc", "odt", "rtf", "epub", "pptx", "xlsx" }
  local old = vim.deepcopy(docview.config.extensions)
  local ok, err = pcall(function()
    docview.setup({ extensions = defaults })
    -- zipPlugin sourced after docview, then documents are dropped from extensions.
    local zip = vim.env.VIMRUNTIME .. "/plugin/zipPlugin.vim"
    truthy(vim.fn.filereadable(zip) == 1, zip)
    vim.cmd("source " .. vim.fn.fnameescape(zip))
    docview.setup({ extensions = { "pdf" } })
    vim.cmd("edit " .. vim.fn.fnameescape(file))
    local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    truthy(text:find("UNIQUE-CONTENT", 1, true), "the document was listed as a zip instead of read raw")
  end)
  docview.setup({ extensions = old })
  if not ok then
    error(err, 0)
  end
end)
