-- The viewer: converters, rendering, the text and page views, and the commands that act on
-- them. It is only loaded once a document is opened (docview/init.lua forwards to it), so
-- startup parses the options and the autocmds alone.
local M = {}

local docview = require("docview")
local darkline = require("docview.darkline")

local str_find, str_sub, str_byte = string.find, string.sub, string.byte

local function is_blank(s, first, last)
  for i = first or 1, last or #s do
    local b = str_byte(s, i)
    if b ~= 32 and (b < 9 or b > 13) then
      return false
    end
  end
  return true
end

local function append_lines(out, n, s, first, last)
  local pos = first
  while true do
    local nl = str_find(s, "\n", pos, true)
    if not nl or nl > last then
      n = n + 1
      out[n] = str_sub(s, pos, last)
      return n
    end
    n = n + 1
    out[n] = str_sub(s, pos, nl - 1)
    pos = nl + 1
  end
end

-- Page headers look the same in both views; in the page view they are centred.
local page_pattern = [[^\s*── Page \d\+ of \d\+ ──]]

local function has(bin)
  return vim.fn.executable(bin) == 1
end

local function exec(cmd, env)
  local ok, obj = pcall(vim.system, cmd, { text = true, env = env })
  if not ok then
    return nil, obj
  end
  local r = obj:wait(docview.config.timeout)
  if r.code == 124 then
    return nil, ("timed out after %d s"):format(math.floor(docview.config.timeout / 1000))
  end
  -- A process killed by a signal can report exit code 0, with only part of its output.
  if (r.signal or 0) ~= 0 then
    return nil, ("killed by signal %d"):format(r.signal)
  end
  if r.code ~= 0 then
    local err = vim.trim(r.stderr or "")
    return nil, err ~= "" and err or ("exited with code " .. r.code)
  end
  return r.stdout
end

local function builtin(name)
  return {
    name = "built-in " .. name .. " reader (needs unzip)",
    ft = "markdown",
    available = function()
      return has("unzip")
    end,
    run = function(path)
      return require("docview.ooxml")[name](path)
    end,
  }
end

local function pandoc(from)
  return {
    name = "pandoc",
    ft = "markdown",
    -- Line breaks within its paragraphs are only there to wrap them.
    reflow = true,
    available = function()
      return has("pandoc")
    end,
    argv = function(path)
      return vim.list_extend({ "pandoc", "--from=" .. from, path }, docview.config.pandoc_args)
    end,
  }
end

local function command(name, args)
  return {
    name = name,
    ft = "text",
    available = function()
      return has(name)
    end,
    argv = function(path)
      return vim.list_extend({ name }, args(path))
    end,
  }
end

local textutil = command("textutil", function(path)
  return { "-convert", "txt", "-encoding", "UTF-8", "-stdout", path }
end)
textutil.mac_only = true

-- macOS ships PDFKit, reachable from JavaScript for Automation, so PDFs work with no installs.
local pdfkit_script = [[
ObjC.import('PDFKit');
function run(argv) {
  var doc = $.PDFDocument.alloc.initWithURL($.NSURL.fileURLWithPath(argv[0]));
  if (!doc || doc.isNil()) throw new Error('could not open PDF');
  if (doc.isLocked) throw new Error('PDF is password protected');
  var pages = [];
  for (var i = 0; i < doc.pageCount; i++) {
    var s = doc.pageAtIndex(i).string;
    pages.push(s.isNil() ? '' : s.js);
  }
  return pages.join('\f');
}
]]

local pdfkit = {
  name = "macOS PDFKit",
  mac_only = true,
  ft = "text",
  available = function()
    return vim.fn.has("mac") == 1 and has("osascript")
  end,
  argv = function(path)
    return { "osascript", "-l", "JavaScript", "-e", pdfkit_script, path }
  end,
}

-- Last resort for word-processor files: LibreOffice prints a document's text with --cat.
-- It has its own profile so it never collides with page conversions, and runs one at a
-- time (a second LibreOffice on the same profile hands its work to the first and returns
-- nothing).
local libreoffice_text = {
  name = "LibreOffice",
  ft = "text",
  exclusive = true,
  available = function()
    return require("docview.pages").soffice() ~= nil
  end,
  -- --cat writes in the locale's encoding, which is Latin-1 in a plain C locale.
  env = { LC_ALL = vim.fn.has("mac") == 1 and "en_US.UTF-8" or "C.UTF-8" },
  argv = function(path)
    local profile = vim.uri_from_fname(vim.fn.stdpath("data") .. "/docview/libreoffice-text-profile")
    return { require("docview.pages").soffice(), "-env:UserInstallation=" .. profile, "--headless", "--norestore", "--cat", path }
  end,
}

-- darkline reads PDF text first when it is used, and recognises scanned pages when `pdf_ocr`
-- is on. Its OCR results are kept in darkline's own cache folder, so reopening a scanned PDF
-- is instant and docview needs no text cache of its own. Optional: not listed as missing.
local darkline_pdf = {
  name = "darkline",
  ft = "text",
  optional = true,
  -- Blank output (a scanned PDF with OCR off) is a failure, so the next converter runs.
  needs_text = true,
  available = function()
    return darkline.usable()
  end,
  argv = function(path)
    local args = { "darkline", "text", path, "-q" }
    if docview.config.pdf_layout then
      args[#args + 1] = "--layout"
    end
    vim.list_extend(args, { "--ocr", darkline.ocr() })
    return args
  end,
}

-- Converters per extension, tried in order until one is available and succeeds.
M.converters = {
  pdf = {
    darkline_pdf,
    command("pdftotext", function(path)
      local args = { "-enc", "UTF-8", path, "-" }
      if docview.config.pdf_layout then
        table.insert(args, 1, "-layout")
      end
      return args
    end),
    command("mutool", function(path)
      return { "draw", "-q", "-F", "txt", "-o", "-", path }
    end),
    pdfkit,
  },
  docx = { pandoc("docx"), textutil, builtin("docx"), libreoffice_text },
  doc = {
    textutil,
    -- Both write in the system's legacy encoding unless told otherwise (Latin-1 in a
    -- plain C locale, common on servers), so ask for UTF-8.
    command("antiword", function(path)
      return { "-m", "UTF-8.txt", path }
    end),
    command("catdoc", function(path)
      return { "-d", "utf-8", path }
    end),
    libreoffice_text,
  },
  odt = { pandoc("odt"), textutil, libreoffice_text },
  rtf = { pandoc("rtf"), textutil, libreoffice_text },
  epub = { pandoc("epub") },
  pptx = { builtin("pptx") },
  xlsx = { builtin("xlsx") },
}

-- The tool to install when no text converter for a format works.
local install_hints = {
  pdf = "poppler",
  epub = "pandoc",
  doc = { "antiword", "libreoffice" },
  odt = "pandoc",
  rtf = "pandoc",
  docx = "pandoc",
  pptx = "zip",
  xlsx = "zip",
}

local function paginate_lines(text)
  local ff = str_find(text, "\f", 1, true)
  if not ff then
    return nil
  end
  local starts, stops, count = { 1 }, { ff - 1 }, 1
  local pos = ff + 1
  while true do
    local next_ff = str_find(text, "\f", pos, true)
    count = count + 1
    if not next_ff then
      starts[count], stops[count] = pos, #text
      break
    end
    starts[count], stops[count] = pos, next_ff - 1
    pos = next_ff + 1
  end
  if count > 1 and is_blank(text, starts[count], stops[count]) then
    count = count - 1
  end
  if count <= 1 then
    return nil
  end
  local out, n = {}, 0
  for i = 1, count do
    local first, last = starts[i], stops[i]
    while first <= last and str_byte(text, first) == 10 do
      first = first + 1
    end
    n = n + 1
    out[n] = ("── Page %d of %d ──"):format(i, count)
    if first > last then
      n = n + 1
      out[n] = ""
    else
      while last >= first do
        local byte = str_byte(text, last)
        if byte ~= 32 and (byte < 9 or byte > 13) then
          break
        end
        last = last - 1
      end
      n = append_lines(out, n, text, first, last)
    end
    n = n + 1
    out[n] = ""
  end
  while n > 1 and is_blank(out[n]) do
    out[n] = nil
    n = n - 1
  end
  return out
end

--- What to install for a text view of `ext` files, e.g. "sudo apt install pandoc".
function M.install_hint(ext)
  local install = require("docview.install")
  return install_hints[ext] and install.hint(install.pick(install_hints[ext]))
end

--- Converts `path` to text, waiting for the converter: returns the text and the converter,
--- or nil and the errors. The viewer uses `M.convert_async`, which gives the same results.
function M.convert(path, ext)
  local tried = {}
  for _, conv in ipairs(M.converters[ext] or {}) do
    if conv.available() then
      local ok, text, err = pcall(conv.run or function(p)
        local out, e = exec(conv.argv(p), conv.env)
        -- LibreOffice's --cat succeeds with no output when another instance took the job, and
        -- darkline exits 0 with blank output when it found no text to return.
        if out and (conv.exclusive or conv.needs_text) and vim.trim(out) == "" then
          return nil, "no text returned"
        end
        return out, e
      end, path)
      if ok and text then
        return text, conv
      end
      tried[#tried + 1] = ("%s: %s"):format(conv.name, ok and (err or "failed") or text)
    end
  end
  return nil, tried
end

-- Converters marked `exclusive` run one at a time; the rest wait here.
local exclusive_queue, exclusive_busy = {}, false

local function run_exclusive(start)
  if exclusive_busy then
    exclusive_queue[#exclusive_queue + 1] = start
    return
  end
  exclusive_busy = true
  start(function()
    exclusive_busy = false
    local nxt = table.remove(exclusive_queue, 1)
    if nxt then
      run_exclusive(nxt)
    end
  end)
end

--- Like `M.convert`, but runs external converters in the background so the editor never
--- waits on them. Calls `cb(text, converter)` on success or `cb(nil, errors)`.
function M.convert_async(path, ext, cb)
  local list = vim.tbl_filter(function(conv)
    return conv.available()
  end, M.converters[ext] or {})
  local tried = {}
  local function try(i)
    local conv = list[i]
    if not conv then
      return cb(nil, tried)
    end
    local function fail(err)
      tried[#tried + 1] = ("%s: %s"):format(conv.name, err or "failed")
      try(i + 1)
    end
    if not conv.argv then
      -- Built-in readers only unzip a few XML files; they are quick enough to run inline.
      local ok, text, err = pcall(conv.run, path)
      if ok and text then
        return cb(text, conv)
      end
      return fail(ok and err or text)
    end
    local function start(done)
      local argv_ok, argv = pcall(conv.argv, path)
      if not argv_ok then
        done()
        return fail(argv)
      end
      local opts = { text = true, timeout = docview.config.timeout, env = conv.env }
      local ok, err = pcall(vim.system, argv, opts, function(r)
        vim.schedule(function()
          done()
          -- vim.system kills a process that runs past the timeout and reports code 124. A
          -- process killed by a signal otherwise exits with code 0, with only part of its output.
          local timed_out = r.code == 124
          local killed = not timed_out and (r.signal or 0) ~= 0
          local needs = conv.exclusive or conv.needs_text
          if r.code == 0 and not killed and (not needs or vim.trim(r.stdout or "") ~= "") then
            return cb(r.stdout, conv)
          end
          local msg
          if timed_out then
            msg = ("timed out after %d s"):format(math.floor(docview.config.timeout / 1000))
          elseif killed then
            msg = ("killed by signal %d"):format(r.signal)
          elseif r.code == 0 and needs then
            msg = "no text returned"
          else
            msg = vim.trim(r.stderr or "")
          end
          fail(msg ~= "" and msg or ("exited with code " .. r.code))
        end)
      end)
      if not ok then
        done()
        fail(err)
      end
    end
    if conv.exclusive then
      run_exclusive(start)
    else
      start(function() end)
    end
  end
  try(1)
end

--- Turns converter output (or failure) into buffer lines and a filetype; also returns
--- whether line breaks within paragraphs mean nothing.
function M.text_lines(path, ext, text, conv)
  if text then
    -- Drop a UTF-8 byte-order mark (LibreOffice writes one) and Windows line endings.
    if str_byte(text, 1) == 239 and str_byte(text, 2) == 187 and str_byte(text, 3) == 191 then
      text = str_sub(text, 4)
    end
    -- Most text has no carriage returns; gsub would still scan all of it.
    if str_find(text, "\r", 1, true) then
      text = text:gsub("\r\n?", "\n")
    end
    if ext == "pdf" then
      local lines = paginate_lines(text)
      if lines then
        return lines, conv.ft, conv.reflow
      end
    end
    if is_blank(text) then
      return { "(no text found in document)" }, conv.ft, conv.reflow
    end
    local lines = {}
    local n = append_lines(lines, 0, text, 1, #text)
    while n > 1 and is_blank(lines[n]) do
      lines[n] = nil
      n = n - 1
    end
    return lines, conv.ft, conv.reflow
  end
  local install = require("docview.install")
  local lines = { ("docview: could not convert %s"):format(vim.fn.fnamemodify(path, ":t")), "" }
  if #conv == 0 then
    lines[#lines + 1] = "No converter for ." .. ext .. " is installed."
  else
    for _, err in ipairs(conv) do
      vim.list_extend(lines, vim.split(install.pandoc_too_old(err) or err, "\n", { plain = true }))
    end
  end
  -- Only suggest installing a tool that is missing; an installed one failed for a reason above.
  local tool = install_hints[ext] and install.pick(install_hints[ext])
  if tool and not install.installed(tool) then
    vim.list_extend(lines, { "", "Try: " .. install.hint(tool) })
  end
  lines[#lines + 1] = "Press gO (or run :DocviewOpen) to open it in its default application."
  return lines, "text"
end

--- Sets the viewer keymaps on `buf`, except the ones named in `skip`.
function M.set_keymaps(buf, skip)
  local km = docview.config.keymaps
  local skipped
  if skip and #skip > 0 then
    skipped = {}
    for _, name in ipairs(skip) do
      skipped[name] = true
    end
  end
  local function map(name, rhs, desc)
    local lhs = not (skipped and skipped[name]) and km[name]
    if lhs then
      vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, desc = desc })
    end
  end
  local state = vim.b[buf].docview
  local source = state and state.source or vim.api.nvim_buf_get_name(buf)
  if vim.fn.fnamemodify(source or "", ":e"):lower() == "pdf" then
    map("form", function()
      require("docview.form").open()
    end, "Fill PDF form fields")
  end
  map("edit", function()
    require("docview.edit").start(buf)
  end, "Edit document")
  map("history", function()
    require("docview.history").pick()
  end, "Earlier versions")
  map("next_page", function()
    local found = 0
    for _ = 1, vim.v.count1 do
      found = vim.fn.search(page_pattern, "W")
    end
    if found > 0 then
      vim.cmd("normal! zt")
    end
  end, "Next page")
  map("prev_page", function()
    local found = 0
    for _ = 1, vim.v.count1 do
      found = vim.fn.search(page_pattern, "bW")
    end
    if found > 0 then
      vim.cmd("normal! zt")
    end
  end, "Previous page")
  map("goto_page", function()
    docview.goto_page(vim.v.count > 0 and vim.v.count or nil)
  end, "Go to page")
  map("open_external", docview.open_external, "Open in default application")
  map("toggle_view", docview.toggle, "Switch between pages and text")
  map("zoom_in", function()
    require("docview.pages").zoom(buf, 0.2 * vim.v.count1)
  end, "Zoom in")
  map("zoom_out", function()
    require("docview.pages").zoom(buf, -0.2 * vim.v.count1)
  end, "Zoom out")
  map("zoom_reset", function()
    require("docview.pages").zoom(buf, 0)
  end, "Reset zoom")
end

local function set_lines(buf, lines)
  if not vim.bo[buf].modifiable then
    vim.bo[buf].modifiable = true
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

-- The latest text conversion per buffer; an older one finishing late is ignored.
local text_jobs = {}

local function show_text(buf, path, note, on_done)
  require("docview.pages").stop(buf)
  local ext = vim.fn.fnamemodify(path, ":e"):lower()
  local function finish(lines, ft, conv)
    local style = require("docview.style")
    if ft == "markdown" and style.enabled() then
      style.show(buf, lines, conv and conv.reflow)
    else
      set_lines(buf, lines)
      vim.bo[buf].filetype = ft
    end
    vim.b[buf].docview = { source = path, view = "text", converter = conv and conv.name or nil, note = note }
    -- After 'filetype': ftplugins map keys too (markdown maps gO to an outline).
    docview.set_keymaps(buf)
    if on_done then
      on_done()
    end
  end
  if vim.fn.filereadable(path) == 0 then
    -- A conversion started earlier must not fill the buffer after this.
    text_jobs[buf] = nil
    return finish({ "docview: cannot read " .. path }, "text")
  end

  local job = {}
  text_jobs[buf] = job
  set_lines(buf, { "  Loading text…" })
  vim.bo[buf].filetype = "text"
  vim.b[buf].docview = { source = path, view = "text", note = note }
  docview.set_keymaps(buf)
  docview.convert_async(path, ext, function(text, conv)
    -- Skip if the buffer is gone, switched to pages or editing, or loading again.
    if text_jobs[buf] ~= job then
      return
    end
    text_jobs[buf] = nil
    local state = vim.api.nvim_buf_is_valid(buf) and vim.b[buf].docview
    if not state or state.view ~= "text" then
      return
    end
    local lines, ft = docview.text_lines(path, ext, text, conv)
    finish(lines, ft, text and conv or nil)
  end)
end

-- The caller has checked `pages.available(path)`.
local function show_pages(buf, path)
  local pages = require("docview.pages")
  local is_pdf = vim.fn.fnamemodify(path, ":e"):lower() == "pdf"
  vim.bo[buf].filetype = "docview"
  vim.b[buf].docview = {
    source = path,
    view = "pages",
    converter = is_pdf and "Ghostscript (page images)" or "LibreOffice + Ghostscript (page images)",
  }
  docview.set_keymaps(buf)
  pages.show(buf, path, function(err)
    if vim.api.nvim_buf_is_valid(buf) then
      vim.notify("docview: " .. err .. "; showing text instead", vim.log.levels.WARN)
      show_text(buf, path, err)
    end
  end)
end

--- Renders `path` into `buf` as pages or text (`view` defaults to `config.view`).
--- `on_done` runs once the text view has its content (right away for pages).
--- Returns false, leaving the buffer as it was, when pages were asked for and can't be shown.
function M.render(buf, path, view, on_done)
  path = vim.fn.fnamemodify(path, ":p")

  local pages, note = (view or docview.config.view) == "pages" and vim.fn.filereadable(path) == 1, nil
  if pages then
    local ok, reason = require("docview.pages").available(path)
    if not ok then
      note = "page view unavailable: " .. reason
      if view == "pages" then
        -- Asked for explicitly (e.g. the toggle key): say why, and keep the current view.
        vim.notify("docview: " .. note, vim.log.levels.WARN)
        return false
      end
      pages = false
    end
  end

  -- Never let :w write converted text over the original document. ('modifiable' is off too;
  -- 'readonly' is not used because every redraw would warn about changing a readonly file.)
  if package.loaded["docview.edit"] then
    require("docview.edit").stop(buf)
  end
  if package.loaded["docview.form"] then
    require("docview.form").stop(buf)
  end
  if package.loaded["docview.style"] then
    require("docview.style").stop(buf)
  end
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false

  docview.set_keymaps(buf)
  if pages then
    show_pages(buf, path)
    if on_done then
      on_done()
    end
    return true
  end
  show_text(buf, path, note, on_done)
  return true
end

local function current_source()
  local state = vim.b.docview
  return state and state.source or vim.api.nvim_buf_get_name(0)
end

function M.open_external()
  local path = current_source()
  if path == "" then
    return vim.notify("docview: buffer has no file", vim.log.levels.WARN)
  end
  local name = vim.fn.fnamemodify(path, ":t")
  local function failed(msg)
    vim.notify(("docview: could not open %s: %s"):format(name, msg), vim.log.levels.ERROR)
  end
  vim.notify(("docview: opening %s in its default app…"):format(name))
  local opener = vim.fn.has("mac") == 1 and "open" or (vim.fn.executable("xdg-open") == 1 and "xdg-open")
  if opener then
    -- vim.ui.open drops the opener's errors, so run it directly and report them.
    local ok, err = pcall(vim.system, { opener, path }, { text = true }, function(r)
      if r.code ~= 0 then
        vim.schedule(function()
          failed(vim.trim(r.stderr or "") ~= "" and vim.trim(r.stderr) or (opener .. " exited with code " .. r.code))
        end)
      end
    end)
    if not ok then
      failed(err)
    end
  else
    local _, err = vim.ui.open(path)
    if err then
      failed(err)
    end
  end
end

-- The viewer state of the current buffer, or nil (with a message) when `action` doesn't
-- apply to it: editing buffers and edit previews are left alone so no edits are lost.
local function viewer_state(action)
  local state = vim.b.docview
  if not state then
    vim.notify("docview: not a docview buffer", vim.log.levels.WARN)
  elseif state.view == "edit" then
    vim.notify(("docview: can't %s while editing; :w saves, :e returns to the viewer (:e! drops unsaved edits)"):format(action), vim.log.levels.WARN)
  elseif state.view == "preview" then
    vim.notify(("docview: can't %s the edit preview; it refreshes on every :w"):format(action), vim.log.levels.WARN)
  elseif state.view == "form" then
    vim.notify(("docview: can't %s while filling a form; :w saves, :e returns to the viewer (:e! drops unsaved changes)"):format(action), vim.log.levels.WARN)
  else
    return state
  end
end

--- Goes to page `page` of the current document, following its "── Page N of M ──"
--- headers (they are laid out for every page in the page view, and only PDFs have
--- them in the text view). Without a page (no count, no command argument) it asks.
function M.goto_page(page)
  -- Only a missing page (no count, no command argument) asks; "x" is an error.
  if page == nil then
    local ok, answer = pcall(vim.fn.input, "Go to page: ")
    -- An empty answer, or Ctrl-C, is a change of mind rather than an error.
    if not ok or answer == "" then
      return
    end
    page = answer
  end
  local given = page
  page = tonumber(page)
  if not page or page < 1 or page % 1 ~= 0 then
    return vim.notify("docview: not a page number: " .. tostring(given), vim.log.levels.WARN)
  end
  -- The header is there even before the page is rendered; WinScrolled, like after
  -- ]p, brings it onto the screen once the jump has moved the view.
  if vim.fn.search(([[^\s*── Page %d of \d\+ ──]]):format(page), "w") == 0 then
    local header = vim.fn.search(page_pattern, "wcn")
    local total = header > 0 and tonumber(vim.fn.getline(header):match("of (%d+)"))
    if not total then
      local state = vim.b.docview
      if state and state.view == "text" and vim.fn.fnamemodify(state.source or "", ":e"):lower() == "pdf" then
        -- paginate leaves no header on a single-page PDF, so its only page has none.
        total = 1
      end
    end
    if total == 1 and page == 1 then
      -- Its only page is the top of the document.
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.cmd("normal! zt")
      return
    end
    -- "%d" saturates above 2^53; say what the user typed instead of a wrong number.
    local named = page <= 9007199254740992 and ("%d"):format(page)
      or (type(given) == "string" and vim.trim(given) or tostring(page))
    return vim.notify(
      total and ("docview: no page %s; the document has %d page%s"):format(named, total, total == 1 and "" or "s")
        or "docview: no page headers in this view (the text view has them for PDFs only)",
      vim.log.levels.WARN
    )
  end
  vim.cmd("normal! zt")
end

function M.toggle()
  local buf = vim.api.nvim_get_current_buf()
  if not vim.b.docview and vim.bo.filetype == "markdown" and vim.bo.buftype == "" then
    -- A Markdown file: between styled and as it is.
    local style = require("docview.style")
    if style.editing(buf) then
      return style.stop(buf)
    end
    -- Styling is off for Markdown files: the setting turns it off for all, including this.
    if not (docview.config.style_markdown and docview.config.markdown_files) then
      return
    end
    return style.edit(buf, true)
  end
  local state = viewer_state("switch views")
  if not state then
    return
  end
  if docview.render(vim.api.nvim_get_current_buf(), state.source, state.view == "pages" and "text" or "pages") then
    vim.fn.winrestview({ topline = 1, lnum = 1 })
  end
end

function M.reload()
  local state = viewer_state("reload")
  if not state then
    return
  end
  local buf, view, win = vim.api.nvim_get_current_buf(), vim.fn.winsaveview(), vim.api.nvim_get_current_win()
  docview.render(buf, state.source, state.view, function()
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      vim.api.nvim_win_call(win, function()
        vim.fn.winrestview(view)
      end)
    end
  end)
end

function M.info()
  local state = vim.b.docview
  if not state then
    return vim.notify("docview: not a docview buffer", vim.log.levels.WARN)
  end
  local converter = state.converter
  -- The page view learns which tool renders its pages once the PDF has been read.
  local st = state.view == "pages" and require("docview.pages").state[vim.api.nvim_get_current_buf()]
  if converter and st and st.backend == "darkline" then
    converter = converter:gsub("Ghostscript", "darkline")
  end
  local msg = ("docview: %s rendered by %s"):format(state.source, converter or "nothing (conversion failed)")
  vim.notify(state.note and (msg .. "\n" .. state.note) or msg)
end

return M
