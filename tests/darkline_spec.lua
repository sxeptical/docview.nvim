local docview = require("docview")
local pages = require("docview.pages")
local darkline = require("docview.darkline")
local install = require("docview.install")

local function upvalue(fn, name)
  for i = 1, 200 do
    local n, v = debug.getupvalue(fn, i)
    if not n then
      break
    end
    if n == name then
      return v
    end
  end
  error("no upvalue " .. name)
end

local page_count = upvalue(pages.show, "page_count")

local DARKLINE_HINT = "curl -fsSL https://anoma.ly/release/darkline/cli/stable/install-sh | sh"

local function wait_for(pred)
  truthy(vim.wait(5000, pred), "timed out")
end

local function read(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local data = fd:read("*a")
  fd:close()
  return data
end

local function write(path, data)
  local fd = assert(io.open(path, "wb"))
  fd:write(data)
  fd:close()
end

local function flag(cmd, name)
  for i, v in ipairs(cmd) do
    if v == name then
      return cmd[i + 1]
    end
  end
end

-- Runs `fn()` with options and stubbed vim.fn.executable / vim.system / vim.fn.has, restoring
-- all of them afterwards. `bins` maps program names to 0/1 (nil passes through to the real
-- check). `system(cmd, opts)` returns a result table to fake that command, or nil to run it
-- for real; faked commands get a process object whose wait() returns the result.
local function with(opts, fn)
  local cfg = docview.config
  local old = {
    backend = cfg.pdf_backend,
    ocr = cfg.pdf_ocr,
    layout = cfg.pdf_layout,
    timeout = cfg.timeout,
    threads = cfg.pages.threads,
    executable = vim.fn.executable,
    system = vim.system,
    has = vim.fn.has,
  }
  if opts.backend ~= nil then
    cfg.pdf_backend = opts.backend
  end
  if opts.ocr ~= nil then
    cfg.pdf_ocr = opts.ocr
  end
  if opts.layout ~= nil then
    cfg.pdf_layout = opts.layout
  end
  if opts.timeout ~= nil then
    cfg.timeout = opts.timeout
  end
  if opts.threads ~= nil then
    cfg.pages.threads = opts.threads
  end
  if opts.mac ~= nil then
    vim.fn.has = function(feature)
      if feature == "mac" then
        return opts.mac and 1 or 0
      end
      return old.has(feature)
    end
  end
  if opts.bins then
    vim.fn.executable = function(bin)
      local v = opts.bins[bin]
      if v == nil then
        return old.executable(bin)
      end
      return (v == 1 or v == true) and 1 or 0
    end
  end
  if opts.system then
    vim.system = function(cmd, sys_opts, on_exit)
      local result = opts.system(cmd, sys_opts, on_exit)
      if result ~= nil then
        -- A stub returns `{ defer = true }` to keep `on_exit` for the test to call itself.
        if not result.defer and on_exit then
          on_exit(result)
        end
        return {
          wait = function()
            return result
          end,
          kill = function() end,
        }
      end
      return old.system(cmd, sys_opts, on_exit)
    end
  end
  local ok, err = pcall(fn)
  cfg.pdf_backend, cfg.pdf_ocr, cfg.pdf_layout = old.backend, old.ocr, old.layout
  cfg.timeout, cfg.pages.threads = old.timeout, old.threads
  vim.fn.executable, vim.system, vim.fn.has = old.executable, old.system, old.has
  if not ok then
    error(err, 0)
  end
end

local function with_snacks(fn)
  local old = package.loaded["snacks"]
  package.loaded["snacks"] = {
    image = {
      supports_terminal = function()
        return true
      end,
      terminal = {
        env = function()
          return { placeholders = true, name = "kitty" }
        end,
      },
    },
  }
  local ok, err = pcall(fn)
  package.loaded["snacks"] = old
  if not ok then
    error(err, 0)
  end
end

local function blank_pdf(n)
  local out = tempdir() .. "/blank.pdf"
  local r = vim.system({ "gs", "-q", "-dSAFER", "-sDEVICE=pdfwrite", "-o", out, "-c", string.rep("showpage ", n) }):wait()
  assert(r.code == 0, r.stderr)
  return out
end

local function fake_pdf()
  local file = tempdir() .. "/doc.pdf"
  write(file, "not really a PDF")
  return file
end

-- Runs `fn(buf)` with snacks.nvim's image support faked, so pages.show() can lay out and
-- draw pages in a headless Neovim. Stops showing `buf` afterwards.
local function with_pages(fn, opts)
  local old = package.loaded["snacks"]
  local dim = (opts and opts.dim) or { width = 1530, height = 1980 }
  package.loaded["snacks"] = {
    image = {
      supports_terminal = function()
        return true
      end,
      terminal = {
        env = function()
          return { placeholders = true, name = "kitty" }
        end,
        size = function()
          return { scale = 1, cell_width = 8, cell_height = 16 }
        end,
        request = function() end,
      },
      util = {
        dim = function()
          return dim
        end,
      },
      image = {
        new = function(png)
          return { src = png }
        end,
      },
      placement = {
        new = function(buf, png, opts)
          return { opts = opts, img = { id = 1, sent = true, placements = {} }, close = function() end, update = function() end }
        end,
      },
    },
  }
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(buf)
  local ok, err = pcall(fn, buf)
  pcall(pages.stop, buf)
  package.loaded["snacks"] = old
  if not ok then
    error(err, 0)
  end
end

-- Shows `pdf` as pages and waits until `done(st)` holds with no render job left.
local function show_until(buf, pdf, done)
  local failed
  pages.show(buf, pdf, function(err)
    failed = err
  end)
  wait_for(function()
    if failed then
      return true
    end
    local st = pages.state[buf]
    return st ~= nil and next(st.jobs or {}) == nil and done(st)
  end)
  truthy(not failed, "show failed: " .. tostring(failed))
  return pages.state[buf]
end

-- Shows `pdf` and waits until pages `want` are rendered.
local function show_pages(buf, pdf, want)
  return show_until(buf, pdf, function(st)
    for _, i in ipairs(want) do
      if not st.rendered[i] then
        return false
      end
    end
    return true
  end)
end

local function info(overrides)
  local t = { schema = "reader.info/1", page_count = 3, pages = {} }
  for k, v in pairs(overrides or {}) do
    t[k] = v
  end
  return vim.json.encode(t)
end

test("pdf_backend picks darkline only when it is installed and not disabled", function()
  eq("auto", docview.config.pdf_backend)
  eq(true, docview.config.pdf_ocr)
  eq(2, docview.config.pages.threads)
  for _, case in ipairs({
    { "auto", true, true },
    { "auto", false, false },
    { "darkline", true, true },
    { "darkline", false, false },
    { "ghostscript", true, false },
    { "ghostscript", false, false },
  }) do
    local backend, present, want = case[1], case[2], case[3]
    with({ backend = backend, bins = { darkline = present, gs = 1 } }, function()
      local seen = notifications(function()
        eq(want, darkline.usable(), backend)
        eq(want, docview.converters.pdf[1].available(), backend)
      end)
      eq(0, #seen, backend .. " does not warn")
    end)
  end
end)

test("an unknown pdf_backend warns once and acts as auto", function()
  local old_warned = darkline._warned
  darkline._warned = nil
  local ok, err = pcall(function()
    with({ backend = "whatever", bins = { darkline = 1, gs = 1 } }, function()
      local seen = notifications(function()
        eq(true, darkline.usable())
        eq(true, darkline.usable())
        eq(true, docview.converters.pdf[1].available())
      end)
      eq(1, #seen)
      eq(vim.log.levels.WARN, seen[1].level)
      truthy(seen[1].msg:find('"whatever"', 1, true), seen[1].msg)
      truthy(seen[1].msg:find("pdf_backend", 1, true), seen[1].msg)
    end)
    with({ backend = "whatever", bins = { darkline = 0, gs = 1 } }, function()
      local seen = notifications(function()
        eq(false, darkline.usable())
        eq("auto", darkline.backend())
      end)
      eq(0, #seen, "the warning is once per session")
    end)
  end)
  darkline._warned = old_warned
  if not ok then
    error(err, 0)
  end
end)

test("available needs Ghostscript only when darkline is not used", function()
  with_snacks(function()
    with({ backend = "auto", bins = { gs = 0, darkline = 0 } }, function()
      local ok, why = pages.available("/tmp/x.pdf")
      eq(false, ok)
      truthy(why:find("Ghostscript is not installed", 1, true), why)
    end)
    with({ backend = "auto", bins = { gs = 0, darkline = 1 } }, function()
      eq(true, (pages.available("/tmp/x.pdf")))
    end)
    with({ backend = "darkline", bins = { gs = 0, darkline = 0 } }, function()
      eq(false, (pages.available("/tmp/x.pdf")))
    end)
    with({ backend = "ghostscript", bins = { gs = 0, darkline = 1 } }, function()
      local ok, why = pages.available("/tmp/x.pdf")
      eq(false, ok)
      truthy(why:find("Ghostscript is not installed", 1, true), why)
    end)
    with({ backend = "auto", bins = { gs = 1, darkline = 1 } }, function()
      eq(true, (pages.available("/tmp/x.pdf")))
    end)
  end)
end)

test("page_count reads darkline's info JSON first", function()
  local calls, got = {}, nil
  with({
    backend = "auto",
    bins = { darkline = 1, pdfinfo = 1, gs = 1 },
    system = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "darkline" then
        return { code = 0, signal = 0, stdout = info({ page_count = 4 }), stderr = "" }
      end
    end,
  }, function()
    page_count("/x.pdf", function(n, backend)
      got = { n, backend }
    end)
    wait_for(function()
      return got ~= nil
    end)
  end)
  eq({ 4, "darkline" }, got)
  eq({ { "darkline", "info", "/x.pdf", "--json", "--no-analysis", "--no-structure", "-q" } }, calls)
end)

test("failed or invalid darkline info falls back to pdfinfo", function()
  local bad = {
    { code = 4, signal = 0, stdout = '{"schema":"reader.error/1"}', stderr = "bad pdf" },
    { code = 0, signal = 0, stdout = "not json", stderr = "" },
    { code = 0, signal = 0, stdout = info({ schema = "reader.info/2" }), stderr = "" },
    { code = 0, signal = 0, stdout = info({ page_count = 0 }), stderr = "" },
    { code = 0, signal = 0, stdout = info({ page_count = 1.5 }), stderr = "" },
    { code = 0, signal = 0, stdout = info({ page_count = "3" }), stderr = "" },
    { code = 0, signal = 9, stdout = info(), stderr = "" },
    { code = 124, signal = 0, stdout = "", stderr = "" },
  }
  for i, result in ipairs(bad) do
    local calls, got = {}, nil
    with({
      backend = "auto",
      bins = { darkline = 1, pdfinfo = 1, gs = 1 },
      system = function(cmd)
        calls[#calls + 1] = cmd[1]
        if cmd[1] == "darkline" then
          return result
        end
        if cmd[1] == "pdfinfo" then
          return { code = 0, signal = 0, stdout = "Pages:       3\n", stderr = "" }
        end
      end,
    }, function()
      page_count("/x.pdf", function(n, backend)
        got = { n, backend }
      end)
      wait_for(function()
        return got ~= nil
      end)
    end)
    eq({ 3, "gs" }, got, "case " .. i)
    eq({ "darkline", "pdfinfo" }, calls, "case " .. i)
  end
end)

test("page_count falls back to Ghostscript when darkline and pdfinfo fail", function()
  local calls, got = {}, nil
  with({
    backend = "auto",
    bins = { darkline = 1, pdfinfo = 0, gs = 1 },
    system = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "darkline" then
        return { code = 4, signal = 0, stdout = "", stderr = "bad" }
      end
      if cmd[1] == "gs" then
        return { code = 0, signal = 0, stdout = "5\n", stderr = "" }
      end
    end,
  }, function()
    page_count("/x.pdf", function(n, backend)
      got = { n, backend }
    end)
    wait_for(function()
      return got ~= nil
    end)
  end)
  eq({ 5, "gs" }, got)
  eq(2, #calls)
  eq("darkline", calls[1][1])
  eq("gs", calls[2][1])
  truthy(vim.tbl_contains(calls[2], "-dNODISPLAY"), "ghostscript counts the pages")
end)

test("page_count skips darkline when it is absent or disabled", function()
  for _, case in ipairs({
    { backend = "auto", bins = { darkline = 0, pdfinfo = 1, gs = 1 } },
    { backend = "ghostscript", bins = { darkline = 1, pdfinfo = 1, gs = 1 } },
  }) do
    local calls, got = {}, nil
    with({
      backend = case.backend,
      bins = case.bins,
      system = function(cmd)
        calls[#calls + 1] = cmd[1]
        if cmd[1] == "pdfinfo" then
          return { code = 0, signal = 0, stdout = "Pages: 2\n", stderr = "" }
        end
      end,
    }, function()
      page_count("/x.pdf", function(n, backend)
        got = { n, backend }
      end)
      wait_for(function()
        return got ~= nil
      end)
    end)
    eq({ 2, "gs" }, got, case.backend)
    eq({ "pdfinfo" }, calls, case.backend)
  end
end)

test("pages render with darkline and are cached under the -dl names", function()
  skip_unless("gs")
  local pdf = blank_pdf(2)
  local calls = {}
  with_pages(function(buf)
    with({
      backend = "auto",
      threads = 3,
      bins = { darkline = 1 },
      system = function(cmd)
        calls[#calls + 1] = cmd
        if cmd[1] == "darkline" and cmd[2] == "info" then
          return { code = 0, signal = 0, stdout = info({ page_count = 2 }), stderr = "" }
        end
        if cmd[1] == "darkline" and cmd[2] == "render" then
          local first, last = flag(cmd, "--pages"):match("^(%d+)%-(%d+)$")
          local out = flag(cmd, "-o")
          local dir = vim.fn.fnamemodify(out, ":h")
          for p = tonumber(first), tonumber(last) do
            local chunk = vim.fn.fnamemodify(out, ":t"):gsub("{page}", tostring(p))
            write(dir .. "/" .. chunk, "darkline page " .. p)
            -- A temporary file darkline left behind when it was killed earlier, and one of
            -- another render's, which must stay.
            write(dir .. "/." .. chunk .. ".w-77-tok.tmp", "partial")
            write(dir .. "/.chunk-999-9-9-9-1.png.w-1-other.tmp", "other")
          end
          return { code = 0, signal = 0, stdout = "", stderr = "" }
        end
      end,
    }, function()
      local st = show_pages(buf, pdf, { 1, 2 })
      eq("darkline", st.backend)
      eq(2, st.count)
      eq({ "info", "render" }, { calls[1][2], calls[2][2] })
      local ranges = {}
      for _, cmd in ipairs(calls) do
        if cmd[2] == "render" then
          ranges[#ranges + 1] = flag(cmd, "--pages")
          eq({ "darkline", "render", pdf }, { cmd[1], cmd[2], cmd[3] })
          eq("180", flag(cmd, "--dpi"))
          eq("3", flag(cmd, "--threads"))
          eq("1", flag(cmd, "--raster-threads"))
          truthy(vim.tbl_contains(cmd, "-q"), "quiet")
          truthy(
            flag(cmd, "-o"):match("^" .. vim.pesc(st.dir) .. "/chunk%-%d+%-%d+%-%d+%-%d+%-{page}%.png$"),
            flag(cmd, "-o")
          )
        end
      end
      table.sort(ranges)
      eq({ "1-1", "2-2" }, ranges)
      eq("darkline page 1", read(st.dir .. "/page-0001-180-dl.png"))
      eq("darkline page 2", read(st.dir .. "/page-0002-180-dl.png"))
      eq(0, vim.fn.filereadable(st.dir .. "/page-0001-180.png"))
      eq(0, vim.fn.filereadable(st.dir .. "/page-0002-180.png"))
      eq({}, vim.fn.glob(st.dir .. "/chunk-*", false, true))
      -- This render's leftover temp files are gone; another render's temp file is left alone.
      eq({ st.dir .. "/.chunk-999-9-9-9-1.png.w-1-other.tmp" }, vim.fn.glob(st.dir .. "/.chunk-*", false, true))
      -- :DocviewInfo names the backend that rendered the pages.
      vim.b[buf].docview = { source = pdf, view = "pages", converter = "Ghostscript (page images)" }
      local seen = notifications(docview.info)
      truthy(seen[1].msg:find("rendered by darkline (page images)", 1, true), seen[1].msg)
    end)
  end)
end)

test("a failed darkline render keeps its pages and Ghostscript fills in only the rest", function()
  skip_unless("gs")
  local pdf = blank_pdf(4)
  local calls = {}
  with_pages(function(buf)
    with({
      backend = "auto",
      bins = { darkline = 1 },
      system = function(cmd)
        calls[#calls + 1] = cmd
        if cmd[1] == "darkline" and cmd[2] == "info" then
          return { code = 0, signal = 0, stdout = info({ page_count = 4 }), stderr = "" }
        end
        if cmd[1] == "darkline" and cmd[2] == "render" then
          local range = flag(cmd, "--pages")
          if range == "3-4" then
            -- Page 3 was written before darkline failed on page 4.
            write((flag(cmd, "-o"):gsub("{page}", "3")), "darkline page 3")
            return { code = 6, signal = 0, stdout = "", stderr = "darkline broke" }
          end
          local first, last = range:match("^(%d+)%-(%d+)$")
          for p = tonumber(first), tonumber(last) do
            write((flag(cmd, "-o"):gsub("{page}", tostring(p))), "darkline page " .. p)
          end
          return { code = 0, signal = 0, stdout = "", stderr = "" }
        end
      end,
    }, function()
      local st = show_pages(buf, pdf, { 1, 2, 3, 4 })
      local ranges, gs, gs_calls = {}, nil, 0
      for _, cmd in ipairs(calls) do
        if cmd[2] == "render" then
          ranges[#ranges + 1] = flag(cmd, "--pages")
        elseif cmd[1] == "gs" and vim.tbl_contains(cmd, "-sDEVICE=png16m") then
          gs, gs_calls = cmd, gs_calls + 1
        end
      end
      table.sort(ranges)
      eq({ "1-1", "2-2", "3-4" }, ranges)
      eq(1, gs_calls)
      truthy(gs, "Ghostscript rendered the missing page")
      truthy(vim.tbl_contains(gs, "-dFirstPage=4"), "Ghostscript only renders from the first missing page")
      truthy(vim.tbl_contains(gs, "-dLastPage=4"), "Ghostscript only renders through the last missing page")
      eq("darkline page 1", read(st.dir .. "/page-0001-180-dl.png"))
      eq("darkline page 2", read(st.dir .. "/page-0002-180-dl.png"))
      eq("darkline page 3", read(st.dir .. "/page-0003-180-dl.png"))
      eq("\137PNG\r\n\26\n", read(st.dir .. "/page-0004-180-dl.png"):sub(1, 8))
      eq(0, vim.fn.filereadable(st.dir .. "/page-0004-180.png"))
      eq({}, vim.fn.glob(st.dir .. "/chunk-*", false, true))
    end)
  end)
end)

test("a darkline render that leaves a page out is completed by Ghostscript", function()
  skip_unless("gs")
  local pdf = blank_pdf(2)
  with_pages(function(buf)
    local info_calls, render_calls, gs_calls = 0, 0, 0
    with({
      backend = "auto",
      bins = { darkline = 1 },
      system = function(cmd)
        if cmd[1] == "darkline" and cmd[2] == "info" then
          info_calls = info_calls + 1
          return { code = 0, signal = 0, stdout = info({ page_count = 2 }), stderr = "" }
        end
        if cmd[1] == "darkline" and cmd[2] == "render" then
          render_calls = render_calls + 1
          if flag(cmd, "--pages") == "2-2" then
            write((flag(cmd, "-o"):gsub("{page}", "2")), "darkline page 2")
          end
          -- Page 1 is missing although darkline exited 0.
          return { code = 0, signal = 0, stdout = "", stderr = "" }
        end
        if cmd[1] == "gs" and vim.tbl_contains(cmd, "-sDEVICE=png16m") then
          gs_calls = gs_calls + 1
        end
      end,
    }, function()
      local st = show_pages(buf, pdf, { 1, 2 })
      eq(1, info_calls)
      eq(2, render_calls)
      eq(1, gs_calls)
      eq("\137PNG\r\n\26\n", read(st.dir .. "/page-0001-180-dl.png"):sub(1, 8))
      eq("darkline page 2", read(st.dir .. "/page-0002-180-dl.png"))
    end)
  end)
end)

test("a failed darkline render and its Ghostscript fallback warn naming both", function()
  local pdf = fake_pdf()
  with_pages(function(buf)
    local seen, notify = {}, vim.notify
    vim.notify = function(msg, level)
      seen[#seen + 1] = { msg = msg, level = level }
    end
    local ok, err = pcall(function()
      with({
        backend = "auto",
        bins = { darkline = 1, gs = 1 },
        system = function(cmd)
          if cmd[1] == "darkline" and cmd[2] == "info" then
            return { code = 0, signal = 0, stdout = info({ page_count = 1 }), stderr = "" }
          end
          if cmd[1] == "darkline" then
            return { code = 6, signal = 0, stdout = "", stderr = "darkline broke" }
          end
          if cmd[1] == "gs" then
            return { code = 1, signal = 0, stdout = "", stderr = "gs broke" }
          end
        end,
      }, function()
        local st = show_until(buf, pdf, function(s)
          return s.rendered[1] ~= nil
        end)
        eq(false, st.rendered[1])
      end)
    end)
    vim.notify = notify
    if not ok then
      error(err, 0)
    end
    eq(1, #seen)
    eq("docview: Ghostscript failed: gs broke (darkline: darkline broke)", seen[1].msg)
    eq(vim.log.levels.WARN, seen[1].level)
  end)
end)

test("a failed Ghostscript render warns exactly as before", function()
  local pdf = fake_pdf()
  with_pages(function(buf)
    local seen, notify = {}, vim.notify
    vim.notify = function(msg, level)
      seen[#seen + 1] = { msg = msg, level = level }
    end
    local ok, err = pcall(function()
      with({
        backend = "ghostscript",
        bins = { darkline = 1, pdfinfo = 1, gs = 1 },
        system = function(cmd)
          if cmd[1] == "pdfinfo" then
            return { code = 0, signal = 0, stdout = "Pages: 1\n", stderr = "" }
          end
          if cmd[1] == "gs" then
            return { code = 1, signal = 0, stdout = "", stderr = "boom" }
          end
        end,
      }, function()
        local st = show_until(buf, pdf, function(s)
          return s.rendered[1] ~= nil
        end)
        eq(false, st.rendered[1])
      end)
    end)
    vim.notify = notify
    if not ok then
      error(err, 0)
    end
    eq({ { msg = "docview: Ghostscript failed: boom", level = vim.log.levels.WARN } }, seen)
  end)
end)

test("without darkline pages keep Ghostscript's file names", function()
  skip_unless("gs")
  local pdf = blank_pdf(2)
  with_pages(function(buf)
    with({ backend = "ghostscript" }, function()
      local st = show_pages(buf, pdf, { 1, 2 })
      eq("gs", st.backend)
      eq("\137PNG\r\n\26\n", read(st.dir .. "/page-0001-180.png"):sub(1, 8))
      eq("\137PNG\r\n\26\n", read(st.dir .. "/page-0002-180.png"):sub(1, 8))
      eq(0, vim.fn.filereadable(st.dir .. "/page-0001-180-dl.png"))
    end)
  end)
end)

test("pages darkline wrote all count as success even on a non-zero exit", function()
  skip_unless("gs")
  local pdf = blank_pdf(2)
  local gs_calls = 0
  with_pages(function(buf)
    local seen, notify = {}, vim.notify
    vim.notify = function(msg, level)
      seen[#seen + 1] = { msg = msg, level = level }
    end
    local ok, err = pcall(function()
      with({
        backend = "auto",
        bins = { darkline = 1, gs = 1 },
        system = function(cmd)
          if cmd[1] == "darkline" and cmd[2] == "info" then
            return { code = 0, signal = 0, stdout = info({ page_count = 2 }), stderr = "" }
          end
          if cmd[1] == "darkline" and cmd[2] == "render" then
            local first, last = flag(cmd, "--pages"):match("^(%d+)%-(%d+)$")
            for p = tonumber(first), tonumber(last) do
              write((flag(cmd, "-o"):gsub("{page}", tostring(p))), "darkline page " .. p)
            end
            -- Every page was written before darkline exited non-zero.
            return { code = 6, signal = 0, stdout = "", stderr = "late failure" }
          end
          if cmd[1] == "gs" then
            gs_calls = gs_calls + 1
            return { code = 1, signal = 0, stdout = "", stderr = "gs should not run" }
          end
        end,
      }, function()
        local st = show_pages(buf, pdf, { 1, 2 })
        eq("darkline page 1", read(st.dir .. "/page-0001-180-dl.png"))
        eq("darkline page 2", read(st.dir .. "/page-0002-180-dl.png"))
      end)
    end)
    vim.notify = notify
    if not ok then
      error(err, 0)
    end
    eq(0, gs_calls)
    eq(0, #seen)
  end)
end)

test("a timed-out darkline render falls back to Ghostscript", function()
  skip_unless("gs")
  local pdf = blank_pdf(1)
  local gs_calls = 0
  with_pages(function(buf)
    with({
      backend = "auto",
      bins = { darkline = 1 },
      system = function(cmd)
        if cmd[1] == "darkline" and cmd[2] == "info" then
          return { code = 0, signal = 0, stdout = info({ page_count = 1 }), stderr = "" }
        end
        if cmd[1] == "darkline" and cmd[2] == "render" then
          -- As vim.system reports a process killed for its timeout.
          return { code = 124, signal = 15, stdout = "", stderr = "" }
        end
        if cmd[1] == "gs" and vim.tbl_contains(cmd, "-sDEVICE=png16m") then
          gs_calls = gs_calls + 1
        end
      end,
    }, function()
      local st = show_pages(buf, pdf, { 1 })
      eq("darkline", st.backend)
      eq(1, gs_calls)
      eq("\137PNG\r\n\26\n", read(st.dir .. "/page-0001-180-dl.png"):sub(1, 8))
    end)
  end)
end)

test("stopping during a darkline render runs no Ghostscript fallback", function()
  local pdf = fake_pdf()
  with_pages(function(buf)
    local seen, notify = {}, vim.notify
    vim.notify = function(msg, level)
      seen[#seen + 1] = { msg = msg, level = level }
    end
    local gs_calls = 0
    local pending = {}
    local ok, err = pcall(function()
      with({
        backend = "auto",
        bins = { darkline = 1, gs = 1 },
        system = function(cmd, _, on_exit)
          if cmd[1] == "darkline" and cmd[2] == "info" then
            return { code = 0, signal = 0, stdout = info({ page_count = 2 }), stderr = "" }
          end
          if cmd[1] == "darkline" and cmd[2] == "render" then
            pending[#pending + 1] = on_exit
            return { defer = true }
          end
          if cmd[1] == "gs" then
            gs_calls = gs_calls + 1
            return { code = 1, signal = 0, stdout = "", stderr = "gs should not run" }
          end
        end,
      }, function()
        pages.show(buf, pdf, function() end)
        wait_for(function()
          local st = pages.state[buf]
          return st ~= nil and st.jobs ~= nil and next(st.jobs) ~= nil and pending and #pending > 0
        end)
        local st = pages.state[buf]
        pages.stop(buf)
        eq(nil, pages.state[buf])
        eq(true, st.closed)
        for _, on_exit in ipairs(pending) do
          on_exit({ code = 0, signal = 15, stderr = "" })
        end
        vim.wait(100, function()
          return false
        end)
        eq(0, gs_calls)
        eq(nil, st.rendered[1])
        eq(nil, st.rendered[2])
      end)
    end)
    vim.notify = notify
    if not ok then
      error(err, 0)
    end
    eq(0, #seen)
  end)
end)

test("a spawn error from vim.system falls back for info, render and page_text", function()
  skip_unless("gs")
  -- info
  local got
  with({
    backend = "auto",
    bins = { darkline = 1, pdfinfo = 1, gs = 1 },
    system = function(cmd)
      if cmd[1] == "darkline" then
        error("spawn failed")
      end
      if cmd[1] == "pdfinfo" then
        return { code = 0, signal = 0, stdout = "Pages: 2\n", stderr = "" }
      end
    end,
  }, function()
    page_count("/x.pdf", function(n, backend)
      got = { n, backend }
    end)
    wait_for(function()
      return got ~= nil
    end)
  end)
  eq({ 2, "gs" }, got)

  -- render (with real Ghostscript for the fallback)
  local pdf = blank_pdf(2)
  local render_errors, gs_calls = 0, 0
  with_pages(function(buf)
    with({
      backend = "auto",
      bins = { darkline = 1 },
      system = function(cmd)
        if cmd[1] == "darkline" and cmd[2] == "info" then
          return { code = 0, signal = 0, stdout = info({ page_count = 2 }), stderr = "" }
        end
        if cmd[1] == "darkline" then
          render_errors = render_errors + 1
          error("spawn failed")
        end
        if cmd[1] == "gs" and vim.tbl_contains(cmd, "-sDEVICE=png16m") then
          gs_calls = gs_calls + 1
        end
      end,
    }, function()
      local st = show_pages(buf, pdf, { 1, 2 })
      eq(2, render_errors)
      eq(2, gs_calls)
      eq("\137PNG\r\n\26\n", read(st.dir .. "/page-0001-180-dl.png"):sub(1, 8))
      eq("\137PNG\r\n\26\n", read(st.dir .. "/page-0002-180-dl.png"):sub(1, 8))
    end)
  end)

  -- page_text
  local calls = {}
  with({
    backend = "auto",
    bins = { darkline = 1, pdftotext = 1 },
    system = function(cmd)
      calls[#calls + 1] = cmd[1]
      if cmd[1] == "darkline" then
        error("spawn failed")
      end
      if cmd[1] == "pdftotext" then
        return { code = 0, signal = 0, stdout = "poppler text\n", stderr = "" }
      end
    end,
  }, function()
    eq({ "poppler text", "" }, pages.page_text("/x.pdf", 1))
  end)
  eq({ "darkline", "pdftotext" }, calls)
end)

test("a sharper darkline render is saved as page-NNNN-dpi-dl.png", function()
  skip_unless("gs")
  local pdf = blank_pdf(1)
  local calls = {}
  with_pages(function(buf)
    with({
      backend = "auto",
      bins = { darkline = 1 },
      system = function(cmd)
        calls[#calls + 1] = cmd
        if cmd[1] == "darkline" and cmd[2] == "info" then
          return { code = 0, signal = 0, stdout = info({ page_count = 1 }), stderr = "" }
        end
        if cmd[1] == "darkline" and cmd[2] == "render" then
          local dpi = flag(cmd, "--dpi")
          local first, last = flag(cmd, "--pages"):match("^(%d+)%-(%d+)$")
          for p = tonumber(first), tonumber(last) do
            write((flag(cmd, "-o"):gsub("{page}", tostring(p))), "rendered at " .. dpi)
          end
          return { code = 0, signal = 0, stdout = "", stderr = "" }
        end
      end,
    }, function()
      local st = show_until(buf, pdf, function(s)
        return s.rendered[1]
          and s.sharpening["1@240"]
          and vim.fn.filereadable(s.dir .. "/page-0001-240-dl.png") == 1
          and next(s.jobs or {}) == nil
      end)
      vim.wait(100, function()
        return false
      end)
      eq("darkline", st.backend)
      eq("rendered at 180", read(st.dir .. "/page-0001-180-dl.png"))
      eq("rendered at 240", read(st.dir .. "/page-0001-240-dl.png"))
      local dpis = {}
      for _, cmd in ipairs(calls) do
        if cmd[2] == "render" then
          dpis[#dpis + 1] = flag(cmd, "--dpi")
        end
      end
      table.sort(dpis)
      eq({ "180", "240" }, dpis)
    end)
  end, { dim = { width = 100, height = 130 } })
end)

test("an unreadable PDF names the tools tried", function()
  local pdf = fake_pdf()
  for _, case in ipairs({
    { backend = "auto", bins = { darkline = 1, pdfinfo = 0, gs = 1 }, want = "could not read the PDF (darkline, Ghostscript)" },
    { backend = "ghostscript", bins = { darkline = 1, pdfinfo = 0, gs = 1 }, want = "Ghostscript could not read the PDF" },
    { backend = "auto", bins = { darkline = 0, pdfinfo = 0, gs = 1 }, want = "Ghostscript could not read the PDF" },
  }) do
    local failed
    with_pages(function(buf)
      with({
        backend = case.backend,
        bins = case.bins,
        system = function(cmd)
          if cmd[1] == "darkline" then
            return { code = 4, signal = 0, stdout = "", stderr = "bad pdf" }
          end
          if cmd[1] == "gs" then
            return { code = 1, signal = 0, stdout = "", stderr = "" }
          end
        end,
      }, function()
        pages.show(buf, pdf, function(err)
          failed = err
        end)
        wait_for(function()
          return failed ~= nil
        end)
      end)
    end)
    eq(case.want, failed, case.backend)
  end
end)

test("page_text tries darkline first with --ocr off, without --layout even when both are on", function()
  local calls = {}
  with({
    backend = "auto",
    layout = true,
    ocr = true,
    bins = { darkline = 1, pdftotext = 1, gs = 1 },
    system = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "darkline" then
        return { code = 0, signal = 0, stdout = "darkline page two\nsecond line\n", stderr = "" }
      end
    end,
  }, function()
    eq({ "darkline page two", "second line", "" }, pages.page_text("/x.pdf", 2))
  end)
  eq({ { "darkline", "text", "/x.pdf", "-p", "2", "-q", "--ocr", "off" } }, calls)
end)

test("page_text ignores the partial output of a darkline killed by a signal", function()
  local calls = {}
  with({
    backend = "auto",
    bins = { darkline = 1, pdftotext = 1 },
    system = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "darkline" then
        return { code = 0, signal = 15, stdout = "half a line", stderr = "" }
      end
      if cmd[1] == "pdftotext" then
        return { code = 0, signal = 0, stdout = "poppler text\n", stderr = "" }
      end
    end,
  }, function()
    eq({ "poppler text", "" }, pages.page_text("/x.pdf", 1))
  end)
  eq({ "darkline", "pdftotext" }, { calls[1][1], calls[2][1] })
end)

test("page_text falls back to pdftotext then Ghostscript when darkline fails or is empty", function()
  local calls = {}
  with({
    backend = "auto",
    bins = { darkline = 1, pdftotext = 1, gs = 0 },
    system = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "darkline" then
        return { code = 3, signal = 0, stdout = "", stderr = "bad" }
      end
      if cmd[1] == "pdftotext" then
        return { code = 0, signal = 0, stdout = "poppler text\n", stderr = "" }
      end
    end,
  }, function()
    eq({ "poppler text", "" }, pages.page_text("/x.pdf", 3))
  end)
  eq({
    { "darkline", "text", "/x.pdf", "-p", "3", "-q", "--ocr", "off" },
    { "pdftotext", "-enc", "UTF-8", "-f", "3", "-l", "3", "/x.pdf", "-" },
  }, calls)

  calls = {}
  with({
    backend = "auto",
    layout = false,
    bins = { darkline = 1, pdftotext = 0, gs = 1 },
    system = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "darkline" then
        return { code = 0, signal = 0, stdout = "\n", stderr = "" }
      end
      if cmd[1] == "gs" then
        return { code = 0, signal = 0, stdout = "gs text\n", stderr = "" }
      end
    end,
  }, function()
    eq({ "gs text", "" }, pages.page_text("/x.pdf", 1))
  end)
  eq({ "darkline", "gs" }, { calls[1][1], calls[2][1] })
  eq({
    "gs", "-q", "-dSAFER", "-dBATCH", "-dNOPAUSE", "-sDEVICE=txtwrite",
    "-dFirstPage=1", "-dLastPage=1", "-o", "-", "/x.pdf",
  }, calls[2])

  calls = {}
  with({
    backend = "auto",
    bins = { darkline = 0, pdftotext = 1, gs = 1 },
    system = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "pdftotext" then
        return { code = 0, signal = 0, stdout = "poppler\n", stderr = "" }
      end
    end,
  }, function()
    eq({ "poppler", "" }, pages.page_text("/x.pdf", 1))
  end)
  eq({ { "pdftotext", "-enc", "UTF-8", "-f", "1", "-l", "1", "/x.pdf", "-" } }, calls)
end)

test("the PDF text converter runs darkline with the configured flags", function()
  local conv = docview.converters.pdf[1]
  eq("darkline", conv.name)
  eq("text", conv.ft)
  eq(true, conv.optional)
  with({ backend = "auto", layout = true, ocr = true, bins = { darkline = 1 } }, function()
    eq(true, conv.available())
    eq({ "darkline", "text", "/x.pdf", "-q", "--layout", "--ocr", "auto" }, conv.argv("/x.pdf"))
  end)
  with({ backend = "auto", layout = false, ocr = false, bins = { darkline = 1 } }, function()
    eq({ "darkline", "text", "/x.pdf", "-q", "--ocr", "off" }, conv.argv("/x.pdf"))
  end)
  with({ backend = "auto", bins = { darkline = 0 } }, function()
    eq(false, conv.available())
  end)
  with({ backend = "ghostscript", bins = { darkline = 1 } }, function()
    eq(false, conv.available())
  end)
end)

test("the PDF text converter uses darkline's text and falls through to pdftotext", function()
  local calls = {}
  with({
    backend = "auto",
    layout = false,
    ocr = false,
    bins = { darkline = 1, pdftotext = 1 },
    system = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "darkline" then
        return { code = 4, signal = 0, stdout = "", stderr = "cannot read" }
      end
      if cmd[1] == "pdftotext" then
        return { code = 0, signal = 0, stdout = "poppler text\fpage two\n", stderr = "" }
      end
    end,
  }, function()
    local text, conv = docview.convert("/x.pdf", "pdf")
    eq("poppler text\fpage two\n", text)
    eq("pdftotext", conv.name)
    local lines, ft = docview.text_lines("/x.pdf", "pdf", text, conv)
    eq("text", ft)
    eq({ "── Page 1 of 2 ──", "poppler text", "", "── Page 2 of 2 ──", "page two" }, lines)
  end)
  eq(2, #calls)
  eq({ "darkline", "text", "/x.pdf", "-q", "--ocr", "off" }, calls[1])
  eq("pdftotext", calls[2][1])

  calls = {}
  with({
    backend = "auto",
    layout = true,
    ocr = true,
    bins = { darkline = 1, pdftotext = 1 },
    system = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "darkline" then
        return { code = 0, signal = 0, stdout = "page one\fpage two\n", stderr = "" }
      end
    end,
  }, function()
    local text, conv = docview.convert("/x.pdf", "pdf")
    eq("darkline", conv.name)
    eq("page one\fpage two\n", text)
    local lines = docview.text_lines("/x.pdf", "pdf", text, conv)
    eq({ "── Page 1 of 2 ──", "page one", "", "── Page 2 of 2 ──", "page two" }, lines)
  end)
  eq(1, #calls)
  eq({ "darkline", "text", "/x.pdf", "-q", "--layout", "--ocr", "auto" }, calls[1])

  calls = {}
  with({
    backend = "auto",
    layout = false,
    bins = { darkline = 0, pdftotext = 1 },
    system = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "pdftotext" then
        return { code = 0, signal = 0, stdout = "poppler only\n", stderr = "" }
      end
    end,
  }, function()
    local text, conv = docview.convert("/x.pdf", "pdf")
    eq("poppler only\n", text)
    eq("pdftotext", conv.name)
  end)
  eq({ { "pdftotext", "-enc", "UTF-8", "/x.pdf", "-" } }, calls)
end)

test("whitespace-only darkline output counts as failure in convert and convert_async", function()
  local function blank_darkline(calls)
    return function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "darkline" then
        return { code = 0, signal = 0, stdout = " \n\t\n", stderr = "" }
      end
      if cmd[1] == "pdftotext" then
        return { code = 0, signal = 0, stdout = "poppler text\n", stderr = "" }
      end
    end
  end
  local calls = {}
  with({
    backend = "auto",
    layout = false,
    ocr = false,
    bins = { darkline = 1, pdftotext = 1 },
    system = blank_darkline(calls),
  }, function()
    local text, conv = docview.convert("/x.pdf", "pdf")
    eq("poppler text\n", text)
    eq("pdftotext", conv.name)
  end)
  eq({ "darkline", "pdftotext" }, { calls[1][1], calls[2][1] })

  calls = {}
  local got, got_conv, done = nil, nil, false
  with({
    backend = "auto",
    layout = false,
    ocr = false,
    bins = { darkline = 1, pdftotext = 1 },
    system = blank_darkline(calls),
  }, function()
    docview.convert_async("/x.pdf", "pdf", function(t, c)
      got, got_conv, done = t, c, true
    end)
    wait_for(function()
      return done
    end)
  end)
  eq("poppler text\n", got)
  eq("pdftotext", got_conv.name)
  eq({ "darkline", "pdftotext" }, { calls[1][1], calls[2][1] })

  -- With no other converter, the failure says darkline returned no text.
  calls = {}
  with({
    backend = "auto",
    layout = false,
    ocr = false,
    mac = true,
    bins = { darkline = 1, pdftotext = 0, mutool = 0, osascript = 0 },
    system = function(cmd)
      calls[#calls + 1] = cmd[1]
      return { code = 0, signal = 0, stdout = "  \n", stderr = "" }
    end,
  }, function()
    local text, tried = docview.convert("/x.pdf", "pdf")
    eq(nil, text)
    eq({ "darkline: no text returned" }, tried)
  end)
  eq({ "darkline" }, calls)
end)

test("cache cleanup deletes old zoomed-in darkline renders too", function()
  local cache = require("docview.cache")
  vim.fn.delete(cache.root(), "rf")
  local cfg = docview.config.cache
  local base = docview.config.pages.dpi
  local now = os.time()
  local file = tempdir() .. "/scanned.pdf"
  write(file, "pdf")
  local dir = cache.root() .. "/" .. cache.version_name(file, vim.uv.fs_stat(file))
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ file }, dir .. "/source")
  write(dir .. "/page-0001-" .. base .. "-dl.png", "base")
  local zoom = dir .. "/page-0001-" .. (base * 2) .. "-dl.png"
  write(zoom, "sharper")
  vim.uv.fs_utime(zoom, now - (cfg.zoom_age_days * 86400 + 60), now - (cfg.zoom_age_days * 86400 + 60))
  local report
  cache.prune(function(r)
    report = r
  end)
  wait_for(function()
    return report ~= nil
  end)
  eq(0, vim.fn.filereadable(zoom))
  eq(1, vim.fn.filereadable(dir .. "/page-0001-" .. base .. "-dl.png"))
  eq(1, vim.fn.isdirectory(dir))
  eq(1, report.files)
end)

test("cache cleanup deletes stale darkline temp files and chunk files", function()
  local cache = require("docview.cache")
  vim.fn.delete(cache.root(), "rf")
  local now = os.time()
  local file = tempdir() .. "/doc.pdf"
  write(file, "pdf")
  local dir = cache.root() .. "/" .. cache.version_name(file, vim.uv.fs_stat(file))
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ file }, dir .. "/source")
  local function aged(name, age)
    local path = dir .. "/" .. name
    write(path, "x")
    vim.uv.fs_utime(path, now - age, now - age)
    return path
  end
  local old_tmp = aged(".chunk-180-1-1-1-1.png.w-2-token.tmp", 2 * 86400)
  local old_chunk = aged("chunk-180-1-1-1-2.png", 2 * 86400)
  local fresh_tmp = aged(".chunk-180-1-9-9-1.png.w-2-token.tmp", 0)
  local report
  cache.prune(function(r)
    report = r
  end)
  wait_for(function()
    return report ~= nil
  end)
  eq(0, vim.fn.filereadable(old_tmp))
  eq(0, vim.fn.filereadable(old_chunk))
  eq(1, vim.fn.filereadable(fresh_tmp))
  eq(1, vim.fn.isdirectory(dir))
  eq(2, report.files)
end)

test("install.hint gives darkline's installer on every system", function()
  eq(DARKLINE_HINT, install.hint("darkline"))
  with({ mac = true, bins = { brew = 0 } }, function()
    eq(DARKLINE_HINT, install.hint("darkline"))
  end)
  with({ mac = false, bins = { ["apt-get"] = 1, darkline = 0 } }, function()
    eq(DARKLINE_HINT, install.hint("darkline"))
    eq(false, install.installed("darkline"))
  end)
  with({ bins = { darkline = 1 } }, function()
    eq(true, install.installed("darkline"))
  end)
end)

local function check_health(opts)
  local lines = {}
  local health = vim.health
  local saved = { start = health.start, ok = health.ok, warn = health.warn, info = health.info, error = health.error }
  health.start = function(name)
    lines[#lines + 1] = { kind = "start", msg = name }
  end
  health.ok = function(msg)
    lines[#lines + 1] = { kind = "ok", msg = msg }
  end
  health.warn = function(msg)
    lines[#lines + 1] = { kind = "warn", msg = msg }
  end
  health.info = function(msg)
    lines[#lines + 1] = { kind = "info", msg = msg }
  end
  health.error = function(msg)
    lines[#lines + 1] = { kind = "error", msg = msg }
  end
  local ok, err = pcall(function()
    with(opts, function()
      require("docview.health").check()
    end)
  end)
  health.start, health.ok, health.warn, health.info, health.error =
    saved.start, saved.ok, saved.warn, saved.info, saved.error
  if not ok then
    error(err, 0)
  end
  return lines
end

local function health_line(lines, needle, kind)
  for _, l in ipairs(lines) do
    if (not kind or l.kind == kind) and l.msg:find(needle, 1, true) then
      return l
    end
  end
end

test("checkhealth mentions an absent darkline only as information", function()
  local lines = check_health({
    mac = false,
    backend = "auto",
    bins = { darkline = 0, gs = 0, pdfinfo = 0, pdftotext = 0, mutool = 0, pandoc = 0, zip = 0, unzip = 0 },
  })
  for _, l in ipairs(lines) do
    truthy(not (l.kind == "warn" and l.msg:find("darkline", 1, true)), l.msg)
  end
  local info = truthy(health_line(lines, "darkline not found", "info"))
  truthy(info.msg:find(DARKLINE_HINT, 1, true), info.msg)
  local pdf_line = truthy(health_line(lines, ".pdf: ", "warn"))
  truthy(not pdf_line.msg:find("darkline", 1, true), pdf_line.msg)
end)

test("checkhealth reports darkline's version, backend and OCR", function()
  local lines = check_health({
    mac = true,
    backend = "auto",
    ocr = true,
    -- A Mac always has osascript (PDFKit); pin it so the result doesn't depend on the host.
    bins = { darkline = 1, gs = 1, pdfinfo = 0, pdftotext = 1, mutool = 0, osascript = 1, pandoc = 0, zip = 0, unzip = 0 },
    system = function(cmd)
      if cmd[1] == "darkline" then
        return { code = 0, signal = 0, stdout = "darkline 0.0.0-dev-288\n", stderr = "" }
      end
    end,
  })
  local version = truthy(health_line(lines, "darkline 0.0.0-dev-288", "ok"))
  truthy(version.msg:find('pdf_backend = "auto"', 1, true), version.msg)
  eq("darkline OCR: Apple Vision (macOS)", (truthy(health_line(lines, "Apple Vision", "ok"))).msg)
  local pdf_line = truthy(health_line(lines, ".pdf: using darkline", "ok"))
  truthy(pdf_line.msg:find("(not installed: mutool)", 1, true), pdf_line.msg)
  eq(nil, health_line(lines, "darkline", "warn"))
  eq(nil, health_line(lines, "darkline", "info"))
end)

test("checkhealth reports PP-OCR models on Linux", function()
  local old = vim.env.READER_OCR_MODELS
  local ok, err = pcall(function()
    local models = tempdir()
    vim.env.READER_OCR_MODELS = models
    local lines = check_health({
      mac = false,
      backend = "darkline",
      ocr = true,
      bins = { darkline = 1, gs = 0, pdftotext = 0, mutool = 0, pandoc = 0, zip = 0, unzip = 0 },
      system = function(cmd)
        if cmd[1] == "darkline" then
          return { code = 0, signal = 0, stdout = "darkline 1.2.3\n", stderr = "" }
        end
      end,
    })
    truthy(health_line(lines, "darkline 1.2.3", "ok"))
    truthy(health_line(lines, "PP-OCR models at " .. models, "ok"))

    vim.env.READER_OCR_MODELS = models .. "/missing"
    lines = check_health({
      mac = false,
      backend = "auto",
      ocr = true,
      bins = { darkline = 1, gs = 1 },
      system = function(cmd)
        if cmd[1] == "darkline" then
          return { code = 0, signal = 0, stdout = "darkline 1.2.3\n", stderr = "" }
        end
      end,
    })
    truthy(health_line(lines, "darkline OCR needs PP-OCR models at " .. models .. "/missing", "warn"))
    lines = check_health({
      mac = false,
      backend = "auto",
      ocr = false,
      bins = { darkline = 1, gs = 1 },
      system = function(cmd)
        if cmd[1] == "darkline" then
          return { code = 0, signal = 0, stdout = "darkline 1.2.3\n", stderr = "" }
        end
      end,
    })
    truthy(health_line(lines, "darkline OCR is off (pdf_ocr = false)", "info"))
    eq(nil, health_line(lines, "OCR needs PP-OCR models", "warn"))
    eq(nil, health_line(lines, "PP-OCR models", "ok"))
  end)
  vim.env.READER_OCR_MODELS = old
  if not ok then
    error(err, 0)
  end
end)

test("checkhealth reports OCR off on macOS when pdf_ocr is false", function()
  local lines = check_health({
    mac = true,
    backend = "auto",
    ocr = false,
    bins = { darkline = 1, gs = 1, pdfinfo = 0, pdftotext = 1, mutool = 0, pandoc = 0, zip = 0, unzip = 0 },
    system = function(cmd)
      if cmd[1] == "darkline" then
        return { code = 0, signal = 0, stdout = "darkline 2.0.0\n", stderr = "" }
      end
    end,
  })
  truthy(health_line(lines, "darkline 2.0.0", "ok"))
  truthy(health_line(lines, "darkline OCR is off (pdf_ocr = false)", "info"))
  eq(nil, health_line(lines, "Apple Vision", nil))
  eq(nil, health_line(lines, "darkline", "warn"))
end)

test("checkhealth warns when darkline is required but missing", function()
  local lines = check_health({
    mac = false,
    backend = "darkline",
    bins = { darkline = 0, gs = 0, pdftotext = 0, mutool = 0, pandoc = 0, zip = 0, unzip = 0 },
  })
  local missing = truthy(health_line(lines, "darkline not found", "warn"))
  truthy(missing.msg:find('pdf_backend = "darkline"', 1, true), missing.msg)
  truthy(missing.msg:find(DARKLINE_HINT, 1, true), missing.msg)
  eq(nil, health_line(lines, "darkline OCR", nil))
end)

test("checkhealth prints nothing about darkline in ghostscript mode", function()
  local function run(present, calls)
    return check_health({
      mac = false,
      backend = "ghostscript",
      bins = {
        darkline = present and 1 or 0,
        gs = 1,
        pdfinfo = 0,
        pdftotext = 0,
        mutool = 0,
        pandoc = 0,
        zip = 0,
        unzip = 0,
      },
      system = function(cmd)
        calls[#calls + 1] = cmd
        if cmd[1] == "darkline" then
          return { code = 0, signal = 0, stdout = "darkline 9\n", stderr = "" }
        end
      end,
    })
  end
  local calls = {}
  local with_darkline = run(true, calls)
  eq({}, calls)
  for _, l in ipairs(with_darkline) do
    truthy(not l.msg:find("darkline", 1, true), l.msg)
  end
  local without = run(false, calls)
  eq({}, calls)
  eq(without, with_darkline)
end)

local function health_index(lines, needle)
  for i, l in ipairs(lines) do
    if l.msg:find(needle, 1, true) then
      return i
    end
  end
end

test("checkhealth lists darkline first and Ghostscript as its fallback when darkline renders", function()
  local function run(gs)
    return check_health({
      mac = true,
      backend = "auto",
      ocr = true,
      bins = { darkline = 1, gs = gs, pdfinfo = 0, pdftotext = 0, mutool = 0, pandoc = 0, zip = 0, unzip = 0 },
      system = function(cmd)
        if cmd[1] == "darkline" then
          return { code = 0, signal = 0, stdout = "darkline 3.0.0\n", stderr = "" }
        end
      end,
    })
  end
  local lines = run(1)
  truthy(health_line(lines, "Ghostscript is the fallback for pages darkline can't render", "ok"))
  eq(nil, health_line(lines, "Ghostscript renders pages", nil))
  local dl, gs, lo = health_index(lines, "darkline 3.0.0"), health_index(lines, "Ghostscript"), health_index(lines, "LibreOffice")
  truthy(dl and gs and lo and dl < gs and gs < lo, vim.inspect(lines))

  lines = run(0)
  local missing = truthy(health_line(lines, "Ghostscript not found; pages darkline can't render have no fallback", "info"))
  truthy(missing.msg:find("(", 1, true), missing.msg)
  eq(nil, health_line(lines, "Ghostscript", "warn"))
end)

test("checkhealth keeps the Ghostscript lines when darkline is absent", function()
  local function run(gs)
    return check_health({
      mac = false,
      backend = "auto",
      bins = { darkline = 0, gs = gs, pdfinfo = 0, pdftotext = 0, mutool = 0, pandoc = 0, zip = 0, unzip = 0 },
    })
  end
  local lines = run(1)
  truthy(health_line(lines, "Ghostscript renders pages", "ok"))
  local gs, lo, dl = health_index(lines, "Ghostscript"), health_index(lines, "LibreOffice"), health_index(lines, "darkline not found")
  truthy(gs and lo and dl and gs < lo and lo < dl, vim.inspect(lines))
  lines = run(0)
  truthy(health_line(lines, "Ghostscript not found (", "warn"))
  eq(nil, health_line(lines, "fallback", nil))
end)

test("darkline renders and reads PDFs for real", function()
  skip_unless("darkline", "gs")
  local dir = tempdir()
  local pdf = dir .. "/text.pdf"
  local r = vim.system({
    "gs", "-q", "-dSAFER", "-sDEVICE=pdfwrite", "-o", pdf, "-c",
    "72 700 moveto /Helvetica findfont 14 scalefont setfont (Hello from the real darkline) show showpage "
      .. "72 700 moveto (Second page text) show showpage",
  }):wait()
  assert(r.code == 0, r.stderr)
  with_pages(function(buf)
    with({ backend = "auto", layout = true, ocr = true }, function()
      local st = show_pages(buf, pdf, { 1, 2 })
      eq("darkline", st.backend)
      eq("\137PNG\r\n\26\n", read(st.dir .. "/page-0001-180-dl.png"):sub(1, 8))
      eq("\137PNG\r\n\26\n", read(st.dir .. "/page-0002-180-dl.png"):sub(1, 8))
      eq(0, vim.fn.filereadable(st.dir .. "/page-0001-180.png"))
      local text, conv = docview.convert(pdf, "pdf")
      eq("darkline", conv and conv.name)
      truthy(text and text:find("Second page text", 1, true), text)
      eq({ "Second page text", "" }, pages.page_text(pdf, 2))
    end)
  end)
end)

test("empty READER_OCR_MODELS falls back to the default models directory", function()
  local old = vim.env.READER_OCR_MODELS
  vim.env.READER_OCR_MODELS = ""
  local ok, dir = pcall(darkline.models_dir)
  vim.env.READER_OCR_MODELS = old
  assert(ok, dir)
  eq((vim.env.HOME or "") .. "/.cache/reader-ocr/models", dir)
end)
