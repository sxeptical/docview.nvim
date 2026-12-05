local M = {}

M.config = {
  -- File extensions rendered as text instead of being opened raw.
  extensions = { "pdf", "docx", "doc", "odt", "rtf", "epub", "pptx", "xlsx" },
  -- Keep the page layout of PDFs (columns, tables) when pdftotext is available.
  pdf_layout = true,
  -- Grid tables hold what others can't (several paragraphs or a list in a cell, merged
  -- cells); without them pandoc writes only "[TABLE]". Without raw_html, it leaves out the
  -- <span>/<div> wrappers some formats come with.
  pandoc_args = {
    "--to=markdown_strict-raw_html+pipe_tables+grid_tables+strikeout+footnotes+backtick_code_blocks"
      .. "+task_lists+escaped_line_breaks+all_symbols_escapable+fancy_lists+startnum+tex_math_dollars",
    "--wrap=auto",
    "--columns=100",
  },
  -- Show Markdown laid out like the document in the text view, with its markup hidden and
  -- its tables drawn, and hide the markup in edit mode except on the cursor's line.
  style_markdown = true,
  -- Do the same in Markdown files (README.md), which otherwise have nothing to do with docview.
  markdown_files = true,
  -- Milliseconds before a converter is given up on.
  timeout = 60000,
  -- "pages" shows the real pages as images (kitty, Ghostty or WezTerm with snacks.nvim);
  -- "text" shows the extracted text. Falls back to text when pages are not possible.
  view = "pages",
  pages = {
    -- Resolution pages are rendered at; higher is sharper but slower.
    dpi = 180,
    -- Widest a page is drawn, in columns, before zooming.
    max_width = 100,
    -- Pages rendered per Ghostscript run; each batch appears as soon as it is ready.
    chunk_size = 6,
    -- Ghostscript processes rendering at once.
    jobs = 3,
  },
  -- Previews in snacks.nvim's picker.
  picker = {
    enabled = true,
    -- Show the pages (scrollable) instead of the text.
    pages = true,
  },
  -- Cleanup of cached pages and edit backups, run shortly after startup.
  -- :DocviewClearCache runs it on demand; :DocviewClearCache! also deletes all of the cache that isn't in use.
  cache = {
    auto_clean = true,
    -- Documents not opened (or previewed) for this long.
    max_age_days = 30,
    -- Beyond this, the least recently used documents go first.
    max_size_mb = 1024,
    -- Sharper renders made while zoomed in.
    zoom_age_days = 1,
    -- Earlier versions of edited documents: the newest few per document, none older
    -- than the age limit.
    backups_keep = 20,
    backups_max_age_days = 90,
  },
  edit = {
    -- Show the real pages in a split while editing, refreshed on every save.
    preview = true,
    -- Keep the previous version in the history on every save ("save"), or only on the
    -- first save of each editing session ("session").
    backup = "save",
  },
  -- Buffer-local keymaps; set any to false to disable it.
  keymaps = {
    edit = "i",
    history = "gh",
    next_page = "]p",
    prev_page = "[p",
    goto_page = "gp",
    open_external = "gO",
    toggle_view = "<Tab>",
    zoom_in = "+",
    zoom_out = "-",
    zoom_reset = "=",
  },
}

local group = vim.api.nvim_create_augroup("docview", { clear = true })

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
  local r = obj:wait(M.config.timeout)
  if r.code == 124 then
    return nil, ("timed out after %d s"):format(math.floor(M.config.timeout / 1000))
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
      return vim.list_extend({ "pandoc", "--from=" .. from, path }, M.config.pandoc_args)
    end,
  }
end

local function command(name, args, ft)
  return {
    name = name,
    ft = ft or "text",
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

-- Converters per extension, tried in order until one is available and succeeds.
M.converters = {
  pdf = {
    command("pdftotext", function(path)
      local args = { "-enc", "UTF-8", path, "-" }
      if M.config.pdf_layout then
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

local function paginate(text)
  local pages = vim.split(text, "\f", { plain = true })
  if #pages > 1 and pages[#pages]:match("^%s*$") then
    table.remove(pages)
  end
  if #pages <= 1 then
    return text
  end
  local out = {}
  for i, page in ipairs(pages) do
    -- The same as page:gsub("^\n+", ""):gsub("%s+$", ""), without scanning it twice.
    local first = page:find("[^\n]")
    if not first then
      page = ""
    else
      local last = #page
      while last >= first do
        local byte = page:byte(last)
        if byte ~= 32 and byte ~= 9 and byte ~= 10 and byte ~= 11 and byte ~= 12 and byte ~= 13 then
          break
        end
        last = last - 1
      end
      page = page:sub(first, last)
    end
    out[#out + 1] = ("── Page %d of %d ──"):format(i, #pages)
    out[#out + 1] = page
    out[#out + 1] = ""
  end
  return table.concat(out, "\n")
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
        -- LibreOffice's --cat succeeds with no output when another instance took the job.
        if out and conv.exclusive and vim.trim(out) == "" then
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
      local opts = { text = true, timeout = M.config.timeout, env = conv.env }
      local ok, err = pcall(vim.system, conv.argv(path), opts, function(r)
        vim.schedule(function()
          done()
          -- vim.system kills a process that runs past the timeout and reports code 124. A
          -- process killed by a signal otherwise exits with code 0, with only part of its output.
          local timed_out = r.code == 124
          local killed = not timed_out and (r.signal or 0) ~= 0
          if r.code == 0 and not killed and (not conv.exclusive or vim.trim(r.stdout or "") ~= "") then
            return cb(r.stdout, conv)
          end
          local msg
          if timed_out then
            msg = ("timed out after %d s"):format(math.floor(M.config.timeout / 1000))
          elseif killed then
            msg = ("killed by signal %d"):format(r.signal)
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
    text = text:gsub("^\239\187\191", "")
    -- Most text has no carriage returns; gsub would still scan all of it.
    if text:find("\r", 1, true) then
      text = text:gsub("\r\n?", "\n")
    end
    if ext == "pdf" then
      text = paginate(text)
    end
    local lines = vim.split(vim.trim(text) == "" and "(no text found in document)" or text, "\n", { plain = true })
    while #lines > 1 and lines[#lines]:match("^%s*$") do
      lines[#lines] = nil
    end
    return lines, conv.ft, conv.reflow
  end
  local lines = { ("docview: could not convert %s"):format(vim.fn.fnamemodify(path, ":t")), "" }
  if #conv == 0 then
    lines[#lines + 1] = "No converter for ." .. ext .. " is installed."
  else
    for _, err in ipairs(conv) do
      vim.list_extend(lines, vim.split(require("docview.install").pandoc_too_old(err) or err, "\n", { plain = true }))
    end
  end
  -- Only suggest installing a tool that is missing; an installed one failed for a reason above.
  local tool = install_hints[ext] and require("docview.install").pick(install_hints[ext])
  if tool and not require("docview.install").installed(tool) then
    vim.list_extend(lines, { "", "Try: " .. require("docview.install").hint(tool) })
  end
  lines[#lines + 1] = "Press gO (or run :DocviewOpen) to open it in its default application."
  return lines, "text"
end

--- Sets the viewer keymaps on `buf`, except the ones named in `skip`.
function M.set_keymaps(buf, skip)
  local km = vim.deepcopy(M.config.keymaps)
  for _, name in ipairs(skip or {}) do
    km[name] = nil
  end
  local function map(lhs, rhs, desc)
    if lhs then
      vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, desc = desc })
    end
  end
  map(km.edit, function()
    require("docview.edit").start(buf)
  end, "Edit document")
  map(km.history, function()
    require("docview.history").pick()
  end, "Earlier versions")
  map(km.next_page, function()
    for _ = 1, vim.v.count1 do
      vim.fn.search(page_pattern, "W")
    end
    vim.cmd("normal! zt")
  end, "Next page")
  map(km.prev_page, function()
    for _ = 1, vim.v.count1 do
      vim.fn.search(page_pattern, "bW")
    end
    vim.cmd("normal! zt")
  end, "Previous page")
  map(km.goto_page, function()
    M.goto_page(vim.v.count > 0 and vim.v.count or nil)
  end, "Go to page")
  map(km.open_external, M.open_external, "Open in default application")
  map(km.toggle_view, M.toggle, "Switch between pages and text")
  map(km.zoom_in, function()
    require("docview.pages").zoom(buf, 0.2 * vim.v.count1)
  end, "Zoom in")
  map(km.zoom_out, function()
    require("docview.pages").zoom(buf, -0.2 * vim.v.count1)
  end, "Zoom out")
  map(km.zoom_reset, function()
    require("docview.pages").zoom(buf, 0)
  end, "Reset zoom")
end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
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
    M.set_keymaps(buf)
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
  M.set_keymaps(buf)
  M.convert_async(path, ext, function(text, conv)
    -- Skip if the buffer is gone, switched to pages or editing, or loading again.
    local state = vim.api.nvim_buf_is_valid(buf) and vim.b[buf].docview
    if text_jobs[buf] ~= job or not state or state.view ~= "text" then
      return
    end
    text_jobs[buf] = nil
    local lines, ft = M.text_lines(path, ext, text, conv)
    finish(lines, ft, text and conv or nil)
  end)
end

-- The caller has checked `pages.available(path)`.
local function show_pages(buf, path)
  local pages = require("docview.pages")
  local is_pdf = vim.fn.fnamemodify(path, ":e"):lower() == "pdf"
  vim.bo[buf].filetype = "docview"
  M.set_keymaps(buf)
  vim.b[buf].docview = {
    source = path,
    view = "pages",
    converter = is_pdf and "Ghostscript (page images)" or "LibreOffice + Ghostscript (page images)",
  }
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

  local pages, note = (view or M.config.view) == "pages" and vim.fn.filereadable(path) == 1, nil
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
  require("docview.style").stop(buf)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false

  M.set_keymaps(buf)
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
    return vim.notify(
      total and ("docview: no page %d; the document has %d pages"):format(page, total)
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
    if not (M.config.style_markdown and M.config.markdown_files) then
      return
    end
    return style.edit(buf, true)
  end
  local state = viewer_state("switch views")
  if not state then
    return
  end
  if M.render(vim.api.nvim_get_current_buf(), state.source, state.view == "pages" and "text" or "pages") then
    vim.fn.winrestview({ topline = 1, lnum = 1 })
  end
end

function M.reload()
  local state = viewer_state("reload")
  if not state then
    return
  end
  local view, win = vim.fn.winsaveview(), vim.api.nvim_get_current_win()
  M.render(vim.api.nvim_get_current_buf(), state.source, state.view, function()
    if vim.api.nvim_win_is_valid(win) then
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
  local msg = ("docview: %s rendered by %s"):format(state.source, state.converter or "nothing (conversion failed)")
  vim.notify(state.note and (msg .. "\n" .. state.note) or msg)
end

-- The bundled zip plugin also opens .docx/.xlsx/.pptx/.odt with BufReadCmd and would append
-- its archive listing to our buffer, so drop any other handler for the same patterns.
local function claim(patterns)
  local wanted = {}
  for _, p in ipairs(patterns) do
    wanted[p] = true
  end
  for _, au in ipairs(vim.api.nvim_get_autocmds({ event = "BufReadCmd" })) do
    if au.group ~= group and wanted[au.pattern] then
      if au.id then
        pcall(vim.api.nvim_del_autocmd, au.id)
      elseif au.group then
        -- Vimscript autocmds have no id; remove them by group and pattern instead.
        pcall(vim.api.nvim_clear_autocmds, { event = "BufReadCmd", group = au.group, pattern = au.pattern })
      end
    end
  end
end

function M.register()
  vim.api.nvim_clear_autocmds({ group = group })
  -- The picker hook needs the preview module's code; install it at the next event-loop
  -- tick, once startup is over, rather than while the plugin is loading.
  vim.schedule(function()
    require("docview.preview").hook()
  end)
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    desc = "docview: style Markdown files",
    callback = function(ev)
      local style = package.loaded["docview.style"]
      if ev.match ~= "markdown" then
        if style and style.editing(ev.buf) then
          style.stop(ev.buf)
        end
      elseif M.config.style_markdown and M.config.markdown_files and vim.bo[ev.buf].buftype == "" then
        require("docview.style").file(ev.buf)
      end
    end,
  })
  -- What other plugins (the zip one) handle, matched literally, so `claim` can drop it.
  local patterns = {}
  -- What opens documents. Extensions are often typed in mixed case (Report.Pdf), which
  -- the two literal patterns would miss on systems where file name matching is case-sensitive.
  local file_patterns = {}
  for _, ext in ipairs(M.config.extensions) do
    local lower = ext:lower()
    patterns[#patterns + 1] = "*." .. lower
    patterns[#patterns + 1] = "*." .. ext:upper()
    local any = {}
    for i = 1, #lower do
      local char = lower:sub(i, i)
      local upper = char:upper()
      any[i] = char ~= upper and ("[" .. char .. upper .. "]") or char
    end
    file_patterns[#file_patterns + 1] = "*." .. table.concat(any)
  end
  if #patterns == 0 then
    return
  end
  claim(patterns)
  vim.api.nvim_create_autocmd("SourcePost", {
    group = group,
    pattern = "*zipPlugin.vim",
    desc = "docview: take documents back from the zip plugin",
    callback = function()
      claim(patterns)
    end,
  })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = file_patterns,
    desc = "docview: render documents",
    callback = function(ev)
      claim(patterns)
      M.render(ev.buf, ev.match)
    end,
  })
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  if opts and opts.extensions then
    M.config.extensions = opts.extensions
  end
  for ext, list in pairs(M.config.converters or {}) do
    M.converters[ext] = list
  end
  M.register()
end

return M
