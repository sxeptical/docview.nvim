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

for _, action in ipairs({ "toggle", "reload" }) do
  test(("%s leaves edit buffers alone"):format(action), function()
    local buf = editing_buffer("edit")
    local seen = notifications(docview[action])
    eq({ "# my unsaved edit" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    eq("edit", vim.b[buf].docview.view)
    eq(vim.log.levels.WARN, seen[1].level)
  end)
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
      DocviewForm = { nargs = "0", desc = "Fill PDF form fields (needs darkline)" },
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
      -- Lua callbacks expose their description as the definition (:command, palettes);
      -- Neovim 0.13 reports it in `desc` and leaves the definition empty.
      local desc = cmds[name].desc
      eq(spec.desc, desc ~= nil and desc ~= "" and desc or cmds[name].definition, name)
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

test("show_pages maps form keymap on an unnamed PDF buffer and render stops form sessions", function()
  local dir = tempdir()
  local pdf = dir .. "/sample.pdf"
  vim.fn.writefile({ "%PDF-1.4" }, pdf)
  local pages = require("docview.pages")
  local form = require("docview.form")
  local old_available, old_show = pages.available, pages.show
  pages.available = function()
    return true
  end
  pages.show = function() end
  local buf = vim.api.nvim_create_buf(false, true)
  local ok, err = pcall(function()
    docview.render(buf, pdf, "pages")
    local keys = {}
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
      keys[m.lhs] = true
    end
    truthy(keys["gf"], "gf was not mapped in show_pages on an unnamed PDF buffer")

    -- docview.render stops any active form session on the target buffer.
    local stopped = false
    local old_stop = form.stop
    form.stop = function(b)
      if b == buf then
        stopped = true
      end
      return old_stop(b)
    end
    local rok, rerr = pcall(docview.render, buf, pdf, "pages")
    form.stop = old_stop
    assert(rok, rerr)
    truthy(stopped, "docview.render did not call form.stop")
  end)
  pages.available, pages.show = old_available, old_show
  if vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  if not ok then
    error(err, 0)
  end
end)

