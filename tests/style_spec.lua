local docview = require("docview")
local style = require("docview.style")
local fixture_dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/fixtures"
-- 0.10 cannot hide whole lines (conceal_lines), so its edit view draws tables and fences in
-- place instead. Both renderings are pinned by their own golden.
local nvim_010 = vim.fn.has("nvim-0.11") == 0
local golden = dofile(fixture_dir .. (nvim_010 and "/style_golden_010.lua" or "/style_golden.lua"))
local legacy_golden = dofile(fixture_dir .. (nvim_010 and "/style_golden_7987_010.lua" or "/style_golden_7987.lua"))
local canonical = dofile(fixture_dir .. "/style_canonical.lua")

local function buffer(lines)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines or {})
  return buf
end

local function text(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function marks(buf)
  return vim.api.nvim_buf_get_extmarks(buf, style.ns, 0, -1, { details = true })
end

test("the text view is laid out again when its window gets narrower", function()
  local buf = buffer()
  local words = ("word "):rep(40)
  style.show(buf, { "# Title", "", words, "", "# Next" }, true)
  eq("docview", vim.bo[buf].filetype)
  eq(false, vim.bo[buf].modifiable)
  local before = #text(buf)
  vim.api.nvim_win_set_cursor(0, { before - 1, 0 })
  eq("Next", vim.api.nvim_get_current_line())
  vim.cmd("vsplit | enew | wincmd p")
  vim.api.nvim_exec_autocmds("WinResized", {})
  vim.wait(200, function()
    return #text(buf) > before
  end)
  truthy(#text(buf) > before, "expected more, shorter lines")
  for _, line in ipairs(text(buf)) do
    truthy(vim.fn.strdisplaywidth(line) <= vim.api.nvim_win_get_width(0), line)
  end
  eq("Next", vim.api.nvim_get_current_line())
end)

test("]] and [[ go from heading to heading, only in the text view", function()
  local buf = buffer()
  style.show(buf, { "# One", "", "text", "", "## Two", "", "text" }, true)
  vim.cmd.normal("]]")
  eq("Two", vim.api.nvim_get_current_line())
  vim.cmd.normal("]]")
  eq("Two", vim.api.nvim_get_current_line())
  vim.cmd.normal("[[")
  eq("One", vim.api.nvim_get_current_line())
  style.stop(buf)
  eq("", vim.fn.maparg("]]", "n"))
end)

test("links keep their address", function()
  local buf = buffer()
  style.show(buf, { "a [link](https://example.com/x)" }, true)
  eq({ "a link" }, text(buf))
  local urls = vim.tbl_filter(function(mark)
    return mark[4].url ~= nil
  end, marks(buf))
  eq("https://example.com/x", urls[1][4].url)
end)

test("windows get their options back, also from one view to the other", function()
  local buf = buffer()
  vim.wo.wrap, vim.wo.conceallevel, vim.wo.list = true, 1, true
  style.show(buf, { "text" }, true)
  eq({ false, 1, false }, { vim.wo.wrap, vim.wo.conceallevel, vim.wo.list })
  style.edit(buf)
  eq({ true, 2, true }, { vim.wo.wrap, vim.wo.conceallevel, vim.wo.list })
  vim.cmd("enew")
  eq(1, vim.wo.conceallevel)
  vim.api.nvim_set_current_buf(buf)
  eq(2, vim.wo.conceallevel)
  style.stop(buf)
  eq({ true, 1, true }, { vim.wo.wrap, vim.wo.conceallevel, vim.wo.list })
  eq({}, marks(buf))
  vim.wo.conceallevel, vim.wo.list = 0, false
end)

test("a window leaving a document that another one still shows gets its options back", function()
  local buf = buffer()
  vim.cmd("split")
  style.edit(buf)
  eq(2, vim.wo.conceallevel)
  vim.cmd("enew")
  eq(0, vim.wo.conceallevel)
end)

-- Runs `fn(nvim)` with another Neovim that is editing `lines`: this one, running a script,
-- draws no screen before 0.11. `nvim.screen(lnum)` is a line as it is on screen.
local function editing(lines, fn, file)
  local chan = vim.fn.jobstart({ vim.v.progpath, "--headless", "--embed", "-u", "NONE", "-i", "NONE", "-n" }, { rpc = true })
  local nvim = {}
  function nvim.lua(code, ...)
    return vim.rpcrequest(chan, "nvim_exec_lua", code, { ... })
  end
  function nvim.set(first, new)
    nvim.lua([[
      local first, new = ...
      vim.api.nvim_buf_set_lines(0, first, -1, false, new)
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
    ]], first, new)
  end
  function nvim.screen(lnum)
    return nvim.lua([[
      vim.cmd.redraw()
      local row, chars = vim.fn.screenpos(0, ..., 1).row, {}
      for col = 1, vim.o.columns do
        chars[col] = vim.fn.screenstring(row, col)
      end
      return (table.concat(chars):gsub("%s+$", ""))
    ]], lnum)
  end
  -- The screen from its first row, `n` rows of it.
  function nvim.rows(n)
    return nvim.lua([[
      vim.cmd.redraw()
      local rows = {}
      for row = 1, ... do
        local chars = {}
        for col = 1, vim.o.columns do
          chars[col] = vim.fn.screenstring(row, col)
        end
        rows[row] = table.concat(chars):gsub("%s+$", "")
      end
      return rows
    ]], n)
  end
  local ok, err = pcall(function()
    -- Under `make test-dist` DOCVIEW_ROOT names the tree to test (relative to here).
    local root = vim.env.DOCVIEW_ROOT
    if root == "" then
      root = nil
    end
    root = root and vim.fn.fnamemodify(root, ":p") or vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
    nvim.lua("vim.g.as_file, vim.o.columns = ...", file or false, 60)
    nvim.lua([[
      vim.opt.rtp:prepend((...))
      vim.api.nvim_buf_set_lines(0, 0, -1, false, select(2, ...))
      require("docview.style").edit(0, vim.g.as_file)
    ]], root, lines)
    fn(nvim)
  end)
  vim.fn.jobstop(chan)
  if not ok then
    error(err, 0)
  end
end

local grid = {
  "",
  "+-----------+----------+",
  "| Item name | Notes on |",
  "+===========+==========+",
  "| **Kiwi**  | *shop*   |",
  "+-----------+----------+",
}

test("editing: a table lines up on screen while its markup is hidden", function()
  editing(grid, function(nvim)
    eq("╭───────────┬──────────╮", nvim.screen(2))
    eq("╞═══════════╪══════════╡", nvim.screen(4))
    eq("│ Kiwi      │ shop     │", nvim.screen(5))
    -- The line being edited shows what is there.
    nvim.lua("vim.api.nvim_win_set_cursor(0, { 5, 0 })")
    eq(grid[5], nvim.screen(5))
    eq(grid, nvim.lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"), "the Markdown itself stays")
  end)
end)

test("editing: a table typed by hand is drawn, with its columns filled up", function()
  editing({ "" }, function(nvim)
    nvim.set(1, { "| a | `long one` |", "|--|--:|", "| x y z | 1 |", "", "" })
    eq("│ a     │   long one │", nvim.screen(2))
    eq("├───────┼────────────┤", nvim.screen(3))
    eq("│ x y z │          1 │", nvim.screen(4))
  end)
end)

test("editing: redraws after the text view was shown first", function()
  editing({ "" }, function(nvim)
    nvim.lua([[
      local style = require("docview.style")
      style.show(0, { "text" }, true)
      style.stop(0)
      vim.bo.modifiable = true
      style.edit(0)
    ]])
    nvim.set(0, { "", "**b**" })
    eq("b", nvim.screen(2))
  end)
end)

test("editing: code keeps its characters, headings and bullets lose their markers", function()
  local lines = { "", "```", "**a** | b", "```", "", "    *code*", "", "## Head {#id}", "", "- *one*", "", "![](a.png)" }
  editing(lines, function(nvim)
    truthy(nvim.screen(3):find("**a** | b", 1, true), nvim.screen(3))
    eq("    *code*", nvim.screen(6))
    eq("Head", nvim.screen(8))
    eq("• one", nvim.screen(10))
    eq("[image]", nvim.screen(12))
  end)
end)

local long = {
  "intro",
  "",
  "| Badge | Meaning |",
  "| --- | --- |",
  "| `LARP` | Identity performance: persona over substance, vague wisdom, bait |",
  "| `REAL` | Receipts |",
  "",
  "end",
}

test("files: a table too long for the window is drawn in place of its lines", function()
  if vim.fn.has("nvim-0.11") == 0 then
    return
  end
  editing(long, function(nvim)
    eq({
      "intro",
      "",
      "╭───────┬───────────────────────────────────────────────╮",
      "│ Badge │ Meaning                                       │",
      "╞═══════╪═══════════════════════════════════════════════╡",
      "│ LARP  │ Identity performance: persona over substance, │",
      "│       │ vague wisdom, bait                            │",
      "├───────┼───────────────────────────────────────────────┤",
      "│ REAL  │ Receipts                                      │",
      "╰───────┴───────────────────────────────────────────────╯",
      "",
      "end",
    }, nvim.rows(12))
    -- Its source is there once the cursor is, and goes again after it.
    nvim.lua([[
      vim.api.nvim_win_set_cursor(0, { 6, 0 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
    ]])
    eq(long[6], nvim.screen(6))
    nvim.lua([[
      vim.api.nvim_win_set_cursor(0, { 8, 0 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
    ]])
    eq("╭───────┬───────────────────────────────────────────────╮", nvim.rows(3)[3])
  end, true)
end)

test("files: headings, code, callouts, checkboxes and HTML", function()
  if vim.fn.has("nvim-0.11") == 0 then
    return
  end
  local lines = {
    "---", "title: *x*", "---", '<p align="center">', "", "# One", "```sh", "ls *a* *b*", "```", "> [!NOTE]", "> **read**", "",
    "> quote", "- [x] done", "- [ ] to do", "  - sub", "### Three", "press <kbd>Esc</kbd> if a < b",
  }
  editing(lines, function(nvim)
    nvim.lua("vim.api.nvim_win_set_cursor(0, { 12, 0 })")
    eq({
      "---", "title: *x*", "---", "", "One", ("━"):rep(60),
      "╭" .. ("─"):rep(58) .. "╮", "│ ❯ ls *a* *b*" .. (" "):rep(45) .. "│", "╰" .. ("─"):rep(58) .. "╯", "▌ Note", "▌ read", "",
      "▌ quote", "☑ done", "☐ to do", "  ◦ sub", "› Three", "press Esc if a < b",
    }, nvim.rows(18))
  end, true)
end)

test("files: code in a list is boxed there, with its language unless it is commands", function()
  if vim.fn.has("nvim-0.11") == 0 then
    return
  end
  editing({ "1. one", "", "   ```lua", "   x = 1", "", "   ```", "```console", "$ ls", "a.txt", "```", "end" }, function(nvim)
    eq({
      "1. one", "",
      "   ╭─ lua " .. ("─"):rep(49) .. "╮", "   │ x = 1" .. (" "):rep(49) .. "│",
      "   │" .. (" "):rep(55) .. "│", "   ╰" .. ("─"):rep(55) .. "╯",
      "╭" .. ("─"):rep(58) .. "╮", "│ ❯ ls" .. (" "):rep(53) .. "│", "│   a.txt" .. (" "):rep(50) .. "│",
      "╰" .. ("─"):rep(58) .. "╯", "end",
    }, nvim.rows(11))
  end, true)
end)

test("files: Markdown files are styled when opened, and :DocviewToggle shows the source", function()
  local file = tempdir() .. "/a.md"
  vim.fn.writefile({ "# A" }, file)
  docview.register()
  vim.cmd.edit(file)
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].filetype = "markdown"
  vim.wait(1000, function()
    return style.editing(buf)
  end)
  truthy(#marks(buf) > 0)
  docview.toggle()
  eq({}, marks(buf))
  docview.toggle()
  truthy(#marks(buf) > 0)
  vim.bo[buf].filetype = "text"
  eq(false, style.editing(buf))
  eq({ "# A" }, text(buf))
  eq(false, vim.bo[buf].modified)
end)

test("picker previews are styled, except for the line of a search result", function()
  local lines = { "# Title", "", "a **word**", "", "- item" }
  local buf = buffer(lines)
  eq(true, style.preview_file(buf))
  local function rows()
    local found = {}
    for _, mark in ipairs(marks(buf)) do
      if mark[4].conceal then
        found[mark[2] + 1] = true
      end
    end
    return found
  end
  eq({ [1] = true, [3] = true, [5] = true }, rows())
  eq(lines, text(buf))
  -- The preview is drawn once; nothing follows the buffer, which the picker uses again.
  eq(false, style.editing(buf))
  style.preview_file(buf, 3)
  eq({ [1] = true, [5] = true }, rows())
  docview.config.markdown_files = false
  eq(false, style.preview_file(buf))
  docview.config.markdown_files = true
end)

test("picker previews: the options Markdown needs don't stay for the next file", function()
  local dir = tempdir()
  vim.fn.writefile({ "# Title" }, dir .. "/a.md")
  vim.fn.writefile({ "x = 1" }, dir .. "/b.lua")
  -- What the hook uses of snacks.nvim.
  local previewers = {
    file = function(ctx)
      vim.api.nvim_buf_set_lines(ctx.buf, 0, -1, false, vim.fn.readfile(ctx.item.file))
      return "shown"
    end,
  }
  local snacks = { picker = { util = { path = function(item) return item.file end } }, image = { supports = function() end, config = {} } }
  local before = { package.loaded["snacks"], package.loaded["snacks.picker.preview"] }
  package.loaded["snacks"], package.loaded["snacks.picker.preview"] = snacks, previewers
  require("docview.preview").hook()
  local buf = buffer()
  vim.wo.wrap = false
  local function show(name)
    return previewers.file({ item = { file = dir .. "/" .. name }, buf = buf, win = vim.api.nvim_get_current_win() })
  end
  local ok, err = pcall(function()
    eq("shown", show("a.md"))
    truthy(#marks(buf) > 0)
    eq({ true, 2 }, { vim.wo.wrap, vim.wo.conceallevel })
    show("b.lua")
    eq({ false, 0 }, { vim.wo.wrap, vim.wo.conceallevel })
  end)
  vim.wo.wrap = true
  package.loaded["snacks"], package.loaded["snacks.picker.preview"] = before[1], before[2]
  if not ok then
    error(err, 0)
  end
end)

test("a comparison shows the source", function()
  local buf = buffer({ "", "# A" })
  style.edit(buf, true)
  vim.wo.diff = true
  style.decorate(buf)
  eq({}, marks(buf))
  vim.wo.diff = false
end)

test("text in complex Word tables is read, and laid out in the text view", function()
  skip_unless("pandoc")
  local dir = tempdir()
  vim.fn.writefile(vim.split(table.concat({
    "+-------+---------+",
    "| Name  | Steps   |",
    "+=======+=========+",
    "| Multi | First.  |",
    "|       |         |",
    "|       | Second. |",
    "+-------+---------+",
  }, "\n"), "\n"), dir .. "/in.md")
  local made = vim.system({ "pandoc", dir .. "/in.md", "--output=" .. dir .. "/t.docx" }):wait()
  eq(0, made.code, made.stderr)
  local buf = buffer()
  local done = false
  docview.render(buf, dir .. "/t.docx", "text", function()
    done = true
  end)
  vim.wait(10000, function()
    return done
  end)
  eq("│ Multi │ First.  │", text(buf)[4])
  eq("│       │ Second. │", text(buf)[6])
end)

test("style_markdown = false leaves the Markdown as it is", function()
  skip_unless("pandoc")
  local dir = tempdir()
  vim.fn.writefile({ "# A *title*" }, dir .. "/in.md")
  vim.system({ "pandoc", dir .. "/in.md", "--output=" .. dir .. "/t.docx" }):wait()
  local buf = buffer()
  docview.config.style_markdown = false
  local done = false
  docview.render(buf, dir .. "/t.docx", "text", function()
    done = true
  end)
  vim.wait(10000, function()
    return done
  end)
  docview.config.style_markdown = true
  eq({ "# A *title*" }, text(buf))
  eq("markdown", vim.bo[buf].filetype)
  eq({}, marks(buf))
end)

test("default styling matches the reviewed golden (H1/H2 differ from 7987b33)", function()
  local lines = canonical.input()
  for _, mode in ipairs({ "show", "edit" }) do
    local got = canonical.capture(style, mode, lines)
    for _, field in ipairs({ "lines", "cells", "line_hl", "virt_text", "virt_lines", "signs" }) do
      eq(golden[mode][field], got[field], mode .. " " .. field)
    end
  end
end)

test("Obsidian reading view: bulbs, tags, callout backgrounds and wiki links", function()
  local note = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/fixtures/obsidian_note.lua")
  local buf = buffer(note.note)
  style.show(buf, note.note, true)
  eq("Properties", text(buf)[1])
  local line_hl, tags, wiki, headings = {}, 0, 0, 0
  for _, mark in ipairs(marks(buf)) do
    local d = mark[4]
    if d.line_hl_group then
      line_hl[mark[2] + 1] = d.line_hl_group
    end
    tags = tags + (d.hl_group == "DocviewTag" and 1 or 0)
    wiki = wiki + (d.hl_group == "DocviewWikiLink" and 1 or 0)
    headings = headings + (d.hl_group == "DocviewHeadingBold" and 1 or 0)
  end
  eq("DocviewCalloutTipBg", line_hl[9])
  eq("DocviewCalloutNoteBg", line_hl[15])
  truthy(tags > 0 and wiki > 0 and headings > 0)
  for _, name in ipairs({ "DocviewProperty", "DocviewPropertyKey", "DocviewPropertyValue", "DocviewTag",
    "DocviewWikiLink", "DocviewHeadingBold", "DocviewCalloutTip", "DocviewCalloutTipBg", "DocviewCalloutNote" }) do
    truthy(next(vim.api.nvim_get_hl(0, { name = name, link = false })), name)
  end
end)

test("editing: new callout types and wiki links keep their conceal", function()
  local buf = buffer({ "> [!bug]", "> [[Note|Alias]]" })
  style.edit(buf)
  local callout, alias = false, false
  for _, mark in ipairs(marks(buf)) do
    local d = mark[4]
    if d.conceal == "B" then
      callout = true
    end
    if d.hl_group == "DocviewWikiLink" then
      alias = true
    end
  end
  truthy(callout, "bug callout marker")
  truthy(alias, "wiki link colour")
end)

test("Obsidian off: styling is byte-for-byte the 7987b33 golden", function()
  local legacy = legacy_golden
  for _, mode in ipairs({ "show", "edit" }) do
    local got = canonical.capture(style, mode, canonical.input(), { obsidian = false })
    for _, field in ipairs({ "lines", "cells", "line_hl", "virt_text", "virt_lines", "signs" }) do
      eq(legacy[mode][field], got[field], mode .. " " .. field)
    end
  end
end)

test("GitHub callout colours match 7987b33, wiki links have fg + underline", function()
  local links = { Note = "DiagnosticInfo", Tip = "DiagnosticOk", Important = "DiagnosticHint", Warning = "DiagnosticWarn", Caution = "DiagnosticError" }
  for name, link in pairs(links) do
    local a = vim.api.nvim_get_hl(0, { name = "DocviewCallout" .. name, link = false })
    local b = vim.api.nvim_get_hl(0, { name = link, link = false })
    eq(b.fg, a.fg, name)
  end
  local wiki = vim.api.nvim_get_hl(0, { name = "DocviewWikiLink", link = false })
  truthy(wiki.fg, "wiki link fg")
  truthy(wiki.underline, "wiki link underline")
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  vim.api.nvim_set_hl(0, "Normal", { fg = 0x101010, bg = 0xf0f0f0 })
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  wiki = vim.api.nvim_get_hl(0, { name = "DocviewWikiLink", link = false })
  truthy(wiki.fg and wiki.underline, "wiki link on a light background")
  vim.api.nvim_set_hl(0, "Normal", { fg = normal.fg, bg = normal.bg })
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  eq("Normal", vim.api.nvim_get_hl(0, { name = "DocviewPropertyValue" }).link)
end)

test("each tag pill is its own mark, with an untinted space between", function()
  local note = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/fixtures/obsidian_note.lua")
  local buf = buffer(note.note)
  style.show(buf, note.note, true)
  local tags = 0
  for _, mark in ipairs(marks(buf)) do
    tags = tags + (mark[4].hl_group == "DocviewTag" and 1 or 0)
  end
  eq(4, tags) -- terminal, projects, and two inline #tag pills
  truthy(text(buf)[3]:find("\194\160 \194\160", 1, true), text(buf)[3])
end)

test("editing: # stays literal, and obsidian=false turns the new syntax off", function()
  local buf = buffer({ "**bold** see #todo in C# code" })
  style.edit(buf)
  local line = text(buf)[1]
  for at in line:gmatch("()#") do
    for _, mark in ipairs(marks(buf)) do
      local d = mark[4]
      if d.conceal ~= nil and d.end_col and mark[3] < at and at <= d.end_col then
        error("conceal covers # at " .. at)
      end
    end
  end
  style.stop(buf)

  local docview = require("docview")
  docview.config.markdown.obsidian = false
  buf = buffer({ "> [!bug]", "> [[A|B]]" })
  style.edit(buf)
  local new_syntax = false
  for _, mark in ipairs(marks(buf)) do
    if mark[4].hl_group == "DocviewWikiLink" or mark[4].conceal == "B" then
      new_syntax = true
    end
  end
  docview.config.markdown.obsidian = true
  truthy(not new_syntax, "no Obsidian styling with obsidian = false")
end)

test("editing: a single [ is not concealed as a wiki link", function()
  local line = "see [a](b) and ]]"
  local buf = buffer({ line })
  style.edit(buf)
  local concealed = {}
  for _, mark in ipairs(marks(buf)) do
    local d = mark[4]
    if d.conceal ~= nil then
      concealed[#concealed + 1] = { mark[3], d.end_col or mark[3] + 1, d.conceal }
    end
  end
  -- The old bracket/link conceal is there; no pair of brackets is hidden as ]] .
  truthy(#concealed > 0)
  for _, c in ipairs(concealed) do
    truthy(not (c[3] == "" and c[2] - c[1] == 2), vim.inspect(c))
  end
end)

test("editing: callout names may contain digits and hyphens only in the Obsidian view", function()
  local buf = buffer({ "> [!my-type]", "> [!tldr2]" })
  style.edit(buf)
  local seen = {}
  for _, mark in ipairs(marks(buf)) do
    local c = mark[4].conceal
    if c then
      seen[c] = true
    end
  end
  truthy(seen["M"], "my-type callout")
  truthy(seen["T"], "tldr2 callout")
  style.stop(buf)

  local docview = require("docview")
  docview.config.markdown.obsidian = false
  buf = buffer({ "> [!my-type]", "> [!tldr2]", "> [!bug]" })
  style.edit(buf)
  for _, mark in ipairs(marks(buf)) do
    local c = mark[4].conceal
    truthy(c ~= "M" and c ~= "T" and c ~= "B", "no new callout names with obsidian = false")
  end
  docview.config.markdown.obsidian = true
end)
