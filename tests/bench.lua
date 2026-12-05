-- Reproducible, headless benchmarks for docview.
--
--   make bench
--   BENCH_RUNS=10 make bench
--   BENCH_ONLY=markdown,csv make bench
--   DOCVIEW_ROOT=.scratch/base make bench     -- the same benchmarks on another checkout
--   BENCH_PROFILE=markdown make bench         -- run one benchmark under LuaJIT's jit.p
--
-- Inputs are generated from fixed seeds below (no network, no fake randomness), and the
-- cache/history directories are kept under <repo>/.scratch so the real ones are untouched.
-- Every time is milliseconds; each benchmark reports the median and minimum of its runs.
--
-- The benchmarked entry points are the public ones the plugin itself uses:
--   startup    source plugin/docview.lua + require("docview") in a fresh Neovim
--   markdown   docview.markdown.render(large Markdown, width 100)      (style.show)
--   style-*    docview.style.show / .edit on a large buffer            (init.show_text)
--   pages      docview.text_lines()' page splitting for PDF text        (init.show_text)
--   ooxml      docview.ooxml.docx(large .docx): unzip and Lua parse     (init.convert)
--   csv        docview.edit.csv_to_sheets(large CSV)                   (edit.start/save)
--   cache      docview.cache.prune() over a populated cache            (plugin startup)
local uv = vim.uv or vim.loop
local script = debug.getinfo(1, "S").source:sub(2)
local repo = vim.fn.fnamemodify(script, ":p:h:h")

local function absolute(path)
  path = vim.fn.fnamemodify(path, ":p")
  return (path:gsub("/+$", ""))
end

local root = absolute(vim.env.DOCVIEW_ROOT or repo)
vim.opt.rtp:prepend(root)

-- Deterministic layout: style.show lays out for the window width, and tables use it.
vim.o.columns = 100
vim.o.lines = 50

local bench_dir = repo .. "/.scratch/bench"
local input_dir = bench_dir .. "/input"
local xdg = bench_dir .. "/xdg"
for _, dir in ipairs({ bench_dir, input_dir, xdg .. "/cache", xdg .. "/data", xdg .. "/state", xdg .. "/config" }) do
  vim.fn.mkdir(dir, "p")
end
-- Keep every cache and history lookup inside the checkout; stdpath() reads these lazily.
vim.env.XDG_CACHE_HOME = xdg .. "/cache"
vim.env.XDG_DATA_HOME = xdg .. "/data"
vim.env.XDG_STATE_HOME = xdg .. "/state"
vim.env.XDG_CONFIG_HOME = xdg .. "/config"

local function env_int(name, default)
  local n = tonumber(vim.env[name] or "")
  return n and math.max(0, math.floor(n)) or default
end

local RUNS = math.max(1, env_int("BENCH_RUNS", 7))
local WARMUP = env_int("BENCH_WARMUP", 1)

local function write_file(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(text)
  fd:close()
end

local function exists(path)
  return uv.fs_stat(path) ~= nil
end

-- A directory that is guaranteed to be empty, even if a previous run left a file there.
local function fresh_dir(path)
  vim.fn.delete(path, "rf")
  if not pcall(vim.fn.mkdir, path, "p") or vim.fn.isdirectory(path) ~= 1 then
    vim.fn.delete(path, "rf")
    vim.fn.mkdir(path, "p")
  end
end

local function size_mb(path)
  local st = uv.fs_stat(path)
  return st and st.size / (1024 * 1024) or 0
end

-- Fixed-seed Park–Miller generator: the same input on every machine and every run.
local seed = 20251205
local function rnd(n)
  seed = (seed * 48271) % 2147483647
  return seed % n
end

local function pick(list)
  return list[rnd(#list) + 1]
end

local topics = {
  "Opening", "Layout", "Reader", "Pagination", "Converter", "Markdown", "Tables",
  "Headings", "Footnotes", "History", "Preview", "Columns", "Margins", "Typography",
}
local words = {
  "the", "document", "reader", "layout", "markdown", "table", "page", "café", "naïve",
  "Über", "日本語", "東京", "—", "“quoted”", "**bold**", "*italic*", "`code`",
  "[link](https://example.com/x)", "&amp;", "<span>", "５０％", "→", "naïve‑looking",
}

-- ~5k lines of Markdown with every construct markdown.render() has a path for.
local function make_markdown()
  seed = 20251205
  local out = {}
  local function add(line)
    out[#out + 1] = line
  end
  add("# Benchmark document")
  add("")
  for section = 1, 500 do
    local level = section % 4 + 1
    add(("#"):rep(level) .. " Section " .. section .. " — " .. pick(topics))
    add("")
    for _ = 1, 2 do
      local parts = {}
      for _ = 1, 14 + rnd(10) do
        parts[#parts + 1] = pick(words)
      end
      add(table.concat(parts, " "))
      add("")
    end
    if section % 3 == 0 then
      for item = 1, 3 + rnd(3) do
        add(("  "):rep(rnd(3)) .. "- " .. pick(topics) .. " " .. pick(words)
          .. " **" .. pick(topics) .. "** [ref](https://example.com/" .. item .. ")")
      end
      add("")
    end
    if section % 5 == 0 then
      add("| Name | Value | Notes |")
      add("|:-----|------:|:-----:|")
      for row = 1, 5 + rnd(4) do
        add(("| %s %d | %d | %s `x` |"):format(pick(topics), row, rnd(1000), pick(words)))
      end
      add("")
    end
    if section % 6 == 0 then
      add("```lua")
      for line = 1, 12 do
        add(("local v%d = %q -- %s"):format(line, "value" .. line, pick(topics)))
      end
      add("```")
      add("")
    end
    if section % 9 == 0 then
      add("> " .. pick(topics) .. " *quoted* text with `code` and **weight**.")
      add("")
    end
  end
  return out
end

-- Rendered, page-separated text as pdftotext gives it: what init.text_lines() paginates.
local function make_pdf_text(pages)
  seed = 777
  local chunks = {}
  for page = 1, pages do
    local lines = {}
    for line = 1, 55 do
      lines[#lines + 1] = ("Page %d line %d: %s %s %d."):format(page, line, pick(topics), pick(words), rnd(10000))
    end
    chunks[#chunks + 1] = table.concat(lines, "\n")
  end
  return table.concat(chunks, "\f")
end

-- Rows as edit mode shows a spreadsheet, with quoted commas, escaped quotes and fields
-- that span lines.
local function make_csv()
  seed = 4242
  local lines = { "### Sheet: Bench" }
  for row = 1, 3000 do
    local fields = {}
    for col = 1, 8 do
      local kind = rnd(40)
      if kind == 0 then
        fields[#fields + 1] = '"a, quoted field ' .. row .. "," .. col .. '"'
      elseif kind == 1 then
        fields[#fields + 1] = '"say ""hello"" ' .. col .. '"'
      elseif kind == 2 then
        fields[#fields + 1] = '"multi\nline ' .. row .. ' cell"'
      elseif kind == 3 then
        fields[#fields + 1] = ""
      else
        fields[#fields + 1] = pick(topics):lower() .. "-" .. rnd(100000)
      end
    end
    for _, line in ipairs(vim.split(table.concat(fields, ","), "\n", { plain = true })) do
      lines[#lines + 1] = line
    end
    if row % 600 == 0 and row < 3000 then
      lines[#lines + 1] = "### Sheet: Extra " .. row
    end
  end
  return lines
end

local function xml_escape(text)
  return (text:gsub("[&<>]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;" }))
end

-- A Word document body with thousands of paragraphs and runs, a table, headings, lists,
-- tabs, breaks, entities and multibyte text: what ooxml.docx() walks tag by tag.
local function make_docx_xml()
  local parts = {
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>',
    '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>',
  }
  for i = 1, 3000 do
    local style
    if i % 17 == 0 then
      style = ('<w:pPr><w:pStyle w:val="Heading%d"/></w:pPr>'):format(i % 3 + 1)
    elseif i % 11 == 0 then
      style = '<w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr>'
    end
    local body = { "<w:p>" }
    if style then
      body[#body + 1] = style
    end
    for run = 1, 3 do
      body[#body + 1] = '<w:r><w:t xml:space="preserve">'
        .. xml_escape(("Paragraph %d run %d — café 日本語 & <tag>"):format(i, run))
        .. "</w:t></w:r>"
      if run == 2 and i % 13 == 0 then
        body[#body + 1] = "<w:r><w:tab/><w:t>after tab</w:t></w:r>"
      end
    end
    if i % 29 == 0 then
      body[#body + 1] = "<w:r><w:br/><w:t>after break</w:t></w:r>"
    end
    body[#body + 1] = "</w:p>"
    parts[#parts + 1] = table.concat(body)
    if i % 37 == 0 then
      parts[#parts + 1] = "<w:p/>"
    end
  end
  parts[#parts + 1] = "<w:tbl>"
  for row = 1, 120 do
    parts[#parts + 1] = "<w:tr>"
    for col = 1, 5 do
      parts[#parts + 1] = ('<w:tc><w:p><w:r><w:t xml:space="preserve">Cell %d,%d</w:t></w:r></w:p></w:tc>')
        :format(row, col)
    end
    parts[#parts + 1] = "</w:tr>"
  end
  parts[#parts + 1] = "</w:tbl>"
  parts[#parts + 1] = "<w:p><w:r><w:t>After the table.</w:t></w:r></w:p>"
  parts[#parts + 1] = "</w:body></w:document>"
  return table.concat(parts)
end

local function build_docx(path, xml)
  local dir = input_dir .. "/docx-build"
  vim.fn.delete(dir, "rf")
  vim.fn.mkdir(dir .. "/_rels", "p")
  vim.fn.mkdir(dir .. "/word", "p")
  write_file(dir .. "/word/document.xml", xml)
  write_file(dir .. "/[Content_Types].xml", table.concat({
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>',
    '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">',
    '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>',
    '<Default Extension="xml" ContentType="application/xml"/>',
    '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>',
    "</Types>",
  }))
  write_file(dir .. "/_rels/.rels", table.concat({
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>',
    '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">',
    '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>',
    "</Relationships>",
  }))
  vim.fn.delete(path)
  local r = vim.system({ "zip", "-q", "-X", "-r", path, "[Content_Types].xml", "_rels", "word" }, { cwd = dir }):wait()
  vim.fn.delete(dir, "rf")
  return r.code == 0, vim.trim(r.stderr or "")
end

-- Cached documents as pages.cache_dir() names them: "<path hash>-<version hash>", with a
-- source file and page renders, plus stale folders a cleanup has to look at and delete.
local function fill_cache(docs, stale)
  local cache = require("docview.cache").root()
  fresh_dir(cache)
  local src = input_dir .. "/cache-src"
  vim.fn.mkdir(src, "p")
  local payload = ("docview cache benchmark payload, page after page.\n"):rep(24)
  for i = 1, docs do
    local file = ("%s/doc-%03d.pdf"):format(src, i)
    if not exists(file) then
      write_file(file, payload .. i)
    end
    local st = assert(uv.fs_stat(file), "missing " .. file)
    -- Name the folder the way the code under test does (the key gained ctime and inode
    -- after 7987b33), so every document counts as current on both sides.
    local cache_mod = require("docview.cache")
    local name = cache_mod.version_name and cache_mod.version_name(file, st)
      or vim.fn.sha256(file):sub(1, 12) .. "-" .. vim.fn.sha256(
        table.concat({ file, st.size, st.mtime.sec, st.mtime.nsec }, ":")
      ):sub(1, 12)
    local dir = cache .. "/" .. name
    vim.fn.mkdir(dir, "p")
    write_file(dir .. "/source", file)
    write_file(dir .. "/document.pdf", ("%PDF-1.4\n"):rep(64))
    for page = 1, 3 do
      write_file(("%s/page-%04d-180.png"):format(dir, page), ("PNG"):rep(300))
    end
  end
  for i = 1, stale do
    local dir = ("%s/%012x-%012x"):format(cache, 0xabc00000 + i, i)
    vim.fn.mkdir(dir, "p")
    write_file(dir .. "/source", "/nowhere/old-" .. i .. ".pdf")
    write_file(dir .. "/page-0001-180.png", ("OLD"):rep(200))
  end
end

-- Inputs ---------------------------------------------------------------------------------

local markdown_lines = make_markdown()
local pdf_text = make_pdf_text(600)
local csv_lines = make_csv()
local docx = input_dir .. "/large.docx"
local have_zip = vim.fn.executable("zip") == 1 and vim.fn.executable("unzip") == 1
local docx_xml_size, docx_error = 0
if have_zip then
  local xml = make_docx_xml()
  docx_xml_size = #xml
  local ok, err = build_docx(docx, xml)
  have_zip, docx_error = ok, err
end

local function count(text, needle)
  local n = 0
  for _ in text:gmatch(needle) do
    n = n + 1
  end
  return n
end

-- Harness --------------------------------------------------------------------------------

local function median(samples)
  table.sort(samples)
  local n = #samples
  if n % 2 == 1 then
    return samples[(n + 1) / 2]
  end
  return (samples[n / 2] + samples[n / 2 + 1]) / 2
end

local function statistics(samples)
  table.sort(samples)
  local n = #samples
  local min = samples[1]
  local total = 0
  for _, v in ipairs(samples) do
    total = total + v
  end
  local mean = total / n
  local variance = 0
  for _, v in ipairs(samples) do
    variance = variance + (v - mean) ^ 2
  end
  return median(samples), min, n > 1 and math.sqrt(variance / (n - 1)) or 0, mean
end

local function ms(v)
  return ("%.2f"):format(v)
end

local benches = {}
local function bench(spec)
  spec.warmup = spec.warmup or WARMUP
  spec.runs = spec.runs or RUNS
  benches[#benches + 1] = spec
end

local docview = require("docview")
local markdown = require("docview.markdown")
local style = require("docview.style")
local ooxml = require("docview.ooxml")
local edit = require("docview.edit")
local cache = require("docview.cache")

local function lines_bench(name, note, lines, run)
  bench({
    name = name,
    note = note,
    setup = function(ctx)
      local buf = vim.api.nvim_create_buf(false, false)
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      ctx.buf = buf
    end,
    fn = function(ctx)
      run(ctx.buf)
    end,
    teardown = function(ctx)
      pcall(style.stop, ctx.buf)
      pcall(vim.api.nvim_buf_delete, ctx.buf, { force = true })
    end,
  })
end

local startup_script = repo .. "/tests/bench/startup.lua"
bench({
  name = "startup plugin+require",
  note = "fresh nvim; source plugin/docview.lua + require('docview')",
  sample = function()
    local r = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n", "-l", startup_script, root }, { text = true }):wait()
    local value = (r.stdout or ""):match("BENCH_STARTUP_MS=([%d%.]+)")
    if r.code ~= 0 or not value then
      error(("startup failed (%d): %s%s"):format(r.code, r.stdout or "", r.stderr or ""))
    end
    return tonumber(value)
  end,
})

bench({
  name = "markdown layout",
  note = ("%d lines, width 100, reflow"):format(#markdown_lines),
  fn = function()
    local out = markdown.render(markdown_lines, { width = 100, reflow = true })
    if #out == 0 then
      error("markdown.render returned nothing")
    end
  end,
})

lines_bench("style.show (text view)", ("%d-line buffer, width %d"):format(#markdown_lines, vim.o.columns),
  markdown_lines, function(buf)
    style.show(buf, markdown_lines, true)
  end)

lines_bench("style.edit (edit mode)", "same buffer; decorate, token cache warm",
  markdown_lines, function(buf)
    style.edit(buf)
  end)

bench({
  name = "pages split",
  note = ("text_lines() on %d PDF pages / %d lines"):format(600, count(pdf_text, "\n") + 600),
  fn = function()
    local lines = docview.text_lines(input_dir .. "/bench.pdf", "pdf", pdf_text,
      { name = "bench", ft = "text" })
    if #lines < 600 then
      error("pages split produced too few lines")
    end
  end,
})

if have_zip then
  bench({
    name = "ooxml docx (unzip+parse)",
    note = ("%0.2f MB .docx, %0.1f MB XML"):format(size_mb(docx), docx_xml_size / (1024 * 1024)),
    fn = function()
      local text, err = ooxml.docx(docx)
      if not text then
        error(err)
      end
    end,
  })
  bench({
    name = "ooxml unzip (external)",
    note = "unzip -p word/document.xml only (external tool)",
    fn = function()
      local r = vim.system({ "unzip", "-p", docx, "word/document.xml" }, { text = true }):wait()
      if r.code ~= 0 then
        error(vim.trim(r.stderr or "unzip failed"))
      end
    end,
  })
else
  for _, name in ipairs({ "ooxml docx (unzip+parse)", "ooxml unzip (external)" }) do
    bench({ name = name, note = "skipped: " .. (docx_error or "zip/unzip not installed"), skip = true })
  end
end

bench({
  name = "csv convert",
  note = ("%d lines, %d rows x 8 cols, csv_to_sheets"):format(#csv_lines, 3000),
  fn = function()
    local sheets = edit.csv_to_sheets(csv_lines)
    if #sheets == 0 then
      error("csv_to_sheets returned nothing")
    end
  end,
})

local CACHE_DOCS, CACHE_STALE = 120, 12
bench({
  name = "cache prune",
  note = ("prune over %d cached docs + %d stale (fs + sha256 lookups)"):format(CACHE_DOCS, CACHE_STALE),
  setup = function()
    fill_cache(CACHE_DOCS, CACHE_STALE)
  end,
  fn = function()
    local done = false
    cache.prune(function()
      done = true
    end)
    vim.wait(60000, function()
      return done
    end, 2)
    if not done then
      error("cache.prune did not finish")
    end
  end,
})

-- Which benchmarks to run ---------------------------------------------------------------

local function matches(name, patterns)
  if #patterns == 0 then
    return true
  end
  local lower = name:lower()
  for _, pattern in ipairs(patterns) do
    if lower:find(pattern:lower(), 1, true) then
      return true
    end
  end
  return false
end

local only = {}
for pattern in (vim.env.BENCH_ONLY or ""):gmatch("[^,]+") do
  only[#only + 1] = vim.trim(pattern)
end

local selected = {}
for _, spec in ipairs(benches) do
  if matches(spec.name, only) then
    selected[#selected + 1] = spec
  end
end
if #selected == 0 then
  io.stderr:write(("no benchmark matches BENCH_ONLY=%q\n"):format(vim.env.BENCH_ONLY or ""))
  os.exit(1)
end

-- Profiling mode: one benchmark, many iterations, under LuaJIT's sampling profiler. ------

local profile = vim.env.BENCH_PROFILE
if profile and profile ~= "" then
  local spec = selected[1]
  for _, candidate in ipairs(selected) do
    if candidate.name:lower():find(profile:lower(), 1, true) then
      spec = candidate
      break
    end
  end
  if spec.name:lower():find(profile:lower(), 1, true) == nil then
    io.stderr:write(("BENCH_PROFILE=%q matches no benchmark (have %s)\n")
      :format(profile, table.concat(vim.tbl_map(function(s) return s.name end, benches), "; ")))
    os.exit(1)
  end
  if spec.sample then
    io.write(("profile: %s starts a subprocess per run; no Lua profile to collect\n"):format(spec.name))
    os.exit(0)
  end
  local ok, profiler = pcall(require, "jit.p")
  if not ok then
    io.stderr:write("jit.p is not available in this Neovim (needs LuaJIT)\n")
    os.exit(1)
  end
  local ctx = {}
  if spec.setup then
    spec.setup(ctx)
  end
  for _ = 1, math.max(1, spec.warmup) do
    spec.fn(ctx)
  end
  local out = bench_dir .. "/profile-" .. spec.name:gsub("[^%w]+", "-") .. ".txt"
  local reps = math.max(1, env_int("BENCH_PROFILE_RUNS", 20))
  profiler.start("fl", out)
  local before = uv.hrtime()
  for _ = 1, reps do
    spec.fn(ctx)
  end
  local elapsed = (uv.hrtime() - before) / 1e6
  profiler.stop()
  if spec.teardown then
    spec.teardown(ctx)
  end
  io.write(("profile: %s, %d runs in %.1f ms, written to %s\n"):format(spec.name, reps, elapsed, out))
  os.exit(0)
end

-- Run ------------------------------------------------------------------------------------

local function run_sample(spec, ctx)
  if spec.setup then
    spec.setup(ctx)
  end
  if spec.sample then
    return spec.sample(ctx)
  end
  collectgarbage("collect")
  local started = uv.hrtime()
  spec.fn(ctx)
  return (uv.hrtime() - started) / 1e6
end

local results = {}
for _, spec in ipairs(selected) do
  if spec.skip then
    results[#results + 1] = { name = spec.name, note = spec.note, skipped = true }
  else
    local ctx = {}
    local samples, failure = {}, nil
    for _ = 1, spec.warmup do
      local ok, err = pcall(run_sample, spec, ctx)
      if not ok then
        failure = err
        break
      end
      if spec.setup then
        -- Warmup setup state is replaced by the next iteration anyway.
      end
    end
    if failure then
      pcall(function()
        if spec.teardown then
          spec.teardown(ctx)
        end
      end)
    end
    for _ = 1, (failure and 0 or spec.runs) do
      local ok, value = pcall(run_sample, spec, ctx)
      if not ok then
        failure = value
        break
      end
      samples[#samples + 1] = value
    end
    pcall(function()
      if spec.teardown then
        spec.teardown(ctx)
      end
    end)
    if failure then
      results[#results + 1] = {
        name = spec.name,
        note = "error: " .. tostring(failure):gsub("\n.*", ""),
        skipped = true,
      }
    else
      local med, min, sd, mean = statistics(samples)
      results[#results + 1] = {
        name = spec.name,
        note = spec.note,
        median = med,
        min = min,
        sd = sd,
        mean = mean,
        samples = samples,
      }
    end
  end
end

-- Report ---------------------------------------------------------------------------------

io.write(("docview benchmark\n"))
io.write(("  root:   %s\n"):format(root))
io.write(("  input:  %s\n"):format(input_dir))
io.write(("  runs:   %d (warmup %d); times in ms\n"):format(RUNS, WARMUP))
io.write(("  inputs: markdown %d lines, %d bytes; pdf text %d pages, %0.1f MB; "
  .. "csv %d lines; docx %0.2f MB\n"):format(#markdown_lines, #table.concat(markdown_lines, "\n") + #markdown_lines,
  count(pdf_text, "\f") + 1, #pdf_text / (1024 * 1024), #csv_lines, size_mb(docx)))
io.write("\n")
io.write(("%-34s %10s %10s %8s  %s\n"):format("benchmark", "median", "min", "sd", "note"))
io.write(("%s\n"):format(("-"):rep(96)))
for _, r in ipairs(results) do
  if r.skipped then
    io.write(("%-34s %10s %10s %8s  %s\n"):format(r.name, "-", "-", "-", r.note))
  else
    io.write(("%-34s %10s %10s %8s  %s\n"):format(r.name, ms(r.median), ms(r.min), ms(r.sd), r.note))
  end
end

local function result(name)
  for _, r in ipairs(results) do
    if r.name == name and not r.skipped then
      return r
    end
  end
end
local full, unzip = result("ooxml docx (unzip+parse)"), result("ooxml unzip (external)")
if full and unzip then
  io.write(("\nooxml Lua parse alone (docx median - unzip median) ≈ %s ms; "
    .. "min-based ≈ %s ms\n"):format(ms(math.max(0, full.median - unzip.median)), ms(math.max(0, full.min - unzip.min))))
end
