-- Page view: renders each page of a document to a PNG and shows it with snacks.nvim's
-- image support (kitty graphics protocol), the way a PDF viewer would.
--
-- Office files go through LibreOffice to become a PDF, then darkline (when installed and
-- allowed) or Ghostscript turns PDF pages into PNGs, and everything is cached by file path,
-- size and mtime so reopening is instant. Each page is laid over as many blank buffer lines
-- as it is tall, so it scrolls line by line.
local M = {}

local darkline = require("docview.darkline")

local floor = math.floor
local ceil = math.ceil
local max = math.max
local min = math.min
local huge = math.huge
local rep = string.rep
local byte = string.byte
local find = string.find

local ok_tnew, table_new = pcall(require, "table.new")
if not ok_tnew then
  table_new = function()
    return {}
  end
end

---@class docview.PageState
---@field source string
---@field dir string cache directory
---@field pdf? string
---@field count? number
---@field rendered table<number, boolean>
---@field layout table<number, {header:number, first:number, last:number, width:number, offset:number}>
---@field placed table<number, snacks.image.Placement>
---@field placed_at table<number, table> the layout each placement was drawn with
---@field dirty_from? number first buffer line replaced since the last sync
---@field sharpening table<string, boolean> sharper renders started, as "page@dpi"
---@field zoom number
---@field target_page? number page to show first, kept in view until the pages above it are drawn
---@field status? string
---@field backend? "gs"|"darkline" the tool rendering pages of this document
---@field closed? boolean
---@field jobs table<vim.SystemObj, boolean> page renders still running (darkline or Ghostscript)

---@type table<number, docview.PageState>
M.state = {}

local group = vim.api.nvim_create_augroup("docview.pages", { clear = true })
local header_fmt = "── Page %d of %d ──"

local function config()
  return require("docview").config.pages
end

local function timeout()
  return require("docview").config.timeout
end

-- snacks.nvim, without assuming its `Snacks` global has been set up.
local function snacks()
  local ok, mod = pcall(require, "snacks")
  return ok and mod or nil
end

local function version_of(dir)
  local major, minor = dir:match("libreoffice(%d+)%.(%d+)")
  return (tonumber(major) or 0) * 1000 + (tonumber(minor) or 0)
end

--- The LibreOffice command, if installed: `soffice` (most installs), `libreoffice` (some
--- Linux packages), the packages from libreoffice.org (/opt/libreofficeX.Y, which only
--- put a versioned `libreofficeX.Y` on PATH; the newest wins), or the macOS app.
function M.soffice()
  if vim.fn.executable("soffice") == 1 then
    return "soffice"
  end
  if vim.fn.executable("libreoffice") == 1 then
    return "libreoffice"
  end
  local opt = vim.fn.glob("/opt/libreoffice*/program/soffice", false, true)
  if #opt > 1 then
    table.sort(opt, function(a, b)
      return version_of(a) > version_of(b)
    end)
  end
  for _, bin in ipairs(opt) do
    if vim.fn.executable(bin) == 1 then
      return bin
    end
  end
  local mac = "/Applications/LibreOffice.app/Contents/MacOS/soffice"
  if vim.fn.executable(mac) == 1 then
    return mac
  end
end
local soffice = M.soffice

--- Whether pages can be shown for this file; the second value explains why not.
function M.available(path)
  local Snacks = snacks()
  if not Snacks or not Snacks.image then
    return false, "snacks.nvim is not installed"
  end
  if not Snacks.image.supports_terminal() or not Snacks.image.terminal.env().placeholders then
    return false, "this terminal cannot show images (needs kitty, Ghostty or WezTerm)"
  end
  local ext = vim.fn.fnamemodify(path, ":e"):lower()
  if ext == "epub" then
    -- E-books reflow to the screen and have no fixed pages; LibreOffice can't open them.
    return false, "EPUB books have no fixed pages"
  end
  if vim.fn.executable("gs") == 0 and not darkline.usable() then
    return false, "Ghostscript is not installed (" .. require("docview.install").hint("ghostscript") .. ")"
  end
  if ext ~= "pdf" and not soffice() then
    return false, "LibreOffice is not installed (" .. require("docview.install").hint("libreoffice") .. ")"
  end
  return true
end

-- Runs `cmd` in the background and calls `cb(ok, err, timed_out)`. Returns the process,
-- so it can be stopped, or nil when it could not start.
local function run(cmd, cb)
  local limit = timeout()
  local ok, obj = pcall(vim.system, cmd, { text = true, timeout = limit }, function(r)
    vim.schedule(function()
      -- vim.system kills a process that runs past the timeout and reports code 124. A
      -- process killed by a signal otherwise exits with code 0, so check for that too.
      local timed_out = r.code == 124 and r.signal ~= 0
      local err = vim.trim(r.stderr or "")
      if timed_out then
        err = ("%s timed out after %d s"):format(vim.fs.basename(cmd[1]), math.floor(limit / 1000))
      end
      cb(r.code == 0 and r.signal == 0, err, timed_out)
    end)
  end)
  if not ok then
    cb(false, obj, false)
    return nil
  end
  return obj
end

local function exists(file)
  return vim.uv.fs_stat(file) ~= nil
end

-- Pages are rendered at `config.dpi`; zooming in re-renders the visible ones sharper.
-- Pages of a document rendered by darkline have their own name, so they are never taken for
-- Ghostscript's; a Ghostscript fallback inside such a document is saved under the same name.
local function page_png(st, i, dpi)
  local suffix = st.backend == "darkline" and "-dl" or ""
  return ("%s/page-%04d-%d%s.png"):format(st.dir, i, dpi or config().dpi, suffix)
end

-- The resolution snacks.nvim believes a PNG has. It reads ImageMagick's density, which
-- for PNGs is pixels per centimetre, and uses it as DPI; mirror that to know how large
-- snacks will draw a page, since it never scales an image beyond that size.
local function snacks_dpi(png)
  local fd = io.open(png, "rb")
  if not fd then
    return 72
  end
  local head = fd:read(512) or ""
  fd:close()
  local at = find(head, "pHYs", 1, true)
  if not at or at + 12 > #head then
    return 72
  end
  local x = byte(head, at + 4) * 16777216 + byte(head, at + 5) * 65536 + byte(head, at + 6) * 256 + byte(head, at + 7)
  local unit = byte(head, at + 12)
  if unit ~= 1 or x == 0 then
    return 72
  end
  return x / 100
end

-- Cache folders with a conversion queued or running for a picker preview, which have no
-- M.state entry yet: `dir -> how many conversions`. Cleanup must leave them too.
local preparing = {}
-- LibreOffice cannot run twice on one profile, so conversions wait their turn.
local office_queue, office_busy, office_current = {}, false, nil

--- Whether a cache folder is being shown right now (so cleanup must leave it alone).
function M.in_use(dir)
  for _, st in pairs(M.state) do
    if st.dir == dir then
      return true
    end
  end
  if preparing[dir] ~= nil or office_current == dir then
    return true
  end
  for _, job in ipairs(office_queue) do
    if job.dir == dir then
      return true
    end
  end
  return false
end

-- One folder per version of a document: "<path hash>-<version hash>", so the versions of
-- one document can be found by their shared prefix. The folder's modification time records
-- when it was last used, for `docview.cache` to clean up by age. Returns nil and an error
-- when the document can't be read (it may have been deleted meanwhile).
local function cache_dir(path)
  local stat, err = vim.uv.fs_stat(path)
  if not stat then
    return nil, "cannot read " .. vim.fn.fnamemodify(path, ":~") .. ": " .. tostring(err)
  end
  local cache = require("docview.cache")
  local folder = cache.version_name(path, stat)
  local root = cache.root()
  local dir = root .. "/" .. folder
  if vim.fn.isdirectory(dir) == 1 then
    local now = os.time()
    vim.uv.fs_utime(dir, now, now)
    return dir
  end
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ path }, dir .. "/source")
  -- The document changed since it was last rendered: its earlier versions are useless now.
  local prefix = folder:sub(1, 13)
  for name in vim.fs.dir(root) do
    local other = root .. "/" .. name
    if vim.startswith(name, prefix) and other ~= dir and not M.in_use(other) then
      vim.fn.delete(other, "rf")
    end
  end
  return dir
end

local function next_conversion()
  if office_busy or #office_queue == 0 then
    return
  end
  office_busy = true
  local job = table.remove(office_queue, 1)
  office_current = job.dir
  -- A private profile lets this run while the LibreOffice app is open.
  -- Kept out of the cache so clearing it doesn't make LibreOffice set itself up again.
  local profile = vim.uri_from_fname(vim.fn.stdpath("data") .. "/docview/libreoffice-profile")
  local cmd = { soffice(), "-env:UserInstallation=" .. profile, "--headless", "--norestore" }
  vim.list_extend(cmd, { "--convert-to", "pdf", "--outdir", job.dir, job.source })
  local produced = job.dir .. "/" .. vim.fn.fnamemodify(job.source, ":t:r") .. ".pdf"
  local function attempt(tries)
    run(cmd, function(_, err, timed_out)
      -- soffice exits 0 even when the conversion fails, and a fresh profile occasionally
      -- exits before converting, so check for the file and retry once (but not after a
      -- timeout: a document that hangs LibreOffice would only hang it again).
      if not exists(produced) and tries < 2 and not timed_out then
        return attempt(tries + 1)
      end
      -- Free the queue before reporting, so an error in the callback can't block it.
      office_busy = false
      office_current = nil
      vim.schedule(next_conversion)
      if timed_out then
        vim.fn.delete(produced)
        job.cb(nil, ("LibreOffice timed out after %d s converting the file"):format(math.floor(timeout() / 1000)))
      elseif exists(produced) then
        local renamed, rerr = vim.uv.fs_rename(produced, job.out)
        if renamed then
          job.cb(job.out)
        else
          job.cb(nil, "could not save converted PDF: " .. tostring(rerr))
        end
      else
        -- Keep the actual error: drop font-cache and Java warnings, and a crash's stack trace.
        local lines = vim.tbl_filter(function(l)
          return not l:find("^Fontconfig") and not l:find("javaldx")
        end, vim.split(err, "\n"))
        local detail = vim.trim((table.concat(lines, " "):gsub("%s*Stack:.*$", "")))
        if #detail > 160 then
          detail = detail:sub(1, 157) .. "…"
        end
        job.cb(nil, "LibreOffice could not convert the file" .. (detail ~= "" and (": " .. detail) or ""))
      end
    end)
  end
  attempt(1)
end

local function to_pdf(st, cb, preview)
  if vim.fn.fnamemodify(st.source, ":e"):lower() == "pdf" then
    return cb(st.source)
  end
  local out = st.dir .. "/document.pdf"
  if exists(out) then
    return cb(out)
  end
  if preview then
    -- Scrolling through a picker shouldn't queue a conversion per file: a newer preview
    -- replaces older ones that haven't started yet.
    for i = #office_queue, 1, -1 do
      if office_queue[i].preview then
        local dropped = table.remove(office_queue, i)
        -- Tell it it will not run, so `M.prepare` can stop keeping the folder in use.
        if dropped.cb then
          dropped.cb(nil)
        end
      end
    end
  end
  table.insert(office_queue, { source = st.source, dir = st.dir, out = out, cb = cb, preview = preview, st = st })
  next_conversion()
end

local function ps_string(s)
  return "(" .. s:gsub("[\\()]", "\\%0"):gsub("\r", "\\r"):gsub("\n", "\\n") .. ")"
end

-- The number of pages, from darkline when it is used, else pdfinfo (poppler) when installed,
-- else from Ghostscript. The PDF may come from anywhere, so Ghostscript stays in its sandbox
-- (-dSAFER) and is only allowed to read that one file. Calls `cb(count, backend)`.
local function page_count(pdf, cb)
  local opts = { text = true, timeout = timeout() }
  local function ghostscript()
    local cmd = { "gs", "-q", "-dNODISPLAY", "-dSAFER", "--permit-file-read=" .. pdf, "-dBATCH", "-dNOPAUSE" }
    vim.list_extend(cmd, { "-c", ps_string(pdf) .. " (r) file runpdfbegin pdfpagecount = quit" })
    local ok = pcall(vim.system, cmd, opts, function(r)
      vim.schedule(function()
        cb(r.code == 0 and tonumber(vim.trim(r.stdout or "")) or nil, "gs")
      end)
    end)
    if not ok then
      cb(nil, "gs")
    end
  end
  local function poppler()
    if vim.fn.executable("pdfinfo") == 0 then
      return ghostscript()
    end
    local ok = pcall(vim.system, { "pdfinfo", pdf }, opts, function(r)
      local count = r.code == 0 and tonumber(("\n" .. (r.stdout or "")):match("\nPages:%s*(%d+)") or "")
      vim.schedule(function()
        if count then
          cb(count, "gs")
        else
          ghostscript()
        end
      end)
    end)
    if not ok then
      ghostscript()
    end
  end
  if not darkline.usable() then
    return poppler()
  end
  local ok = pcall(vim.system, { "darkline", "info", pdf, "--json", "--no-analysis", "--no-structure", "-q" }, opts, function(r)
    local count
    if r.code == 0 and (r.signal or 0) == 0 then
      local parsed, info = pcall(vim.json.decode, r.stdout or "")
      if
        parsed
        and type(info) == "table"
        and info.schema == "reader.info/1"
        and type(info.page_count) == "number"
        and info.page_count >= 1
        and info.page_count % 1 == 0
      then
        count = info.page_count
      end
    end
    vim.schedule(function()
      if count then
        cb(count, "darkline")
      else
        -- darkline cannot even count its pages, so Ghostscript renders this document.
        poppler()
      end
    end)
  end)
  if not ok then
    poppler()
  end
end

-- Distinguishes the temporary files of renders running at once, also across Neovim instances.
local render_serial = 0

-- Ghostscript renders pages first..last into chunk files and renames them to `page_png`.
-- With `fill`, only the pages marked true in it are renamed and the other chunks deleted
-- (darkline rendered those pages). After a failure (or being stopped) the last page written
-- may be incomplete and is dropped.
local function render_gs(st, first, last, cb, dpi, fill)
  render_serial = render_serial + 1
  local tag = ("%d-%d-%d-%d"):format(dpi, first, vim.uv.os_getpid(), render_serial)
  local pattern = ("%s/chunk-%s-%%d.png"):format(st.dir, tag)
  local cmd = { "gs", "-q", "-dSAFER", "-dBATCH", "-dNOPAUSE", "-sDEVICE=png16m", "-r" .. dpi }
  vim.list_extend(cmd, { "-dTextAlphaBits=4", "-dGraphicsAlphaBits=4" })
  vim.list_extend(cmd, { "-dFirstPage=" .. first, "-dLastPage=" .. last, "-o", pattern, st.pdf })
  st.jobs = st.jobs or {}
  local obj
  obj = run(cmd, function(ok, err)
    if obj then
      st.jobs[obj] = nil
    end
    local last_written
    if not ok then
      for i = last, first, -1 do
        if exists(pattern:format(i - first + 1)) then
          last_written = i
          break
        end
      end
    end
    for i = first, last do
      local chunk = pattern:format(i - first + 1)
      if i == last_written then
        vim.fn.delete(chunk)
      elseif exists(chunk) then
        if fill and not fill[i] then
          vim.fn.delete(chunk)
        else
          vim.uv.fs_rename(chunk, page_png(st, i, dpi))
        end
      end
    end
    cb(ok, err, "Ghostscript")
  end)
  if obj then
    st.jobs[obj] = true
  end
end

-- darkline renders pages first..last into chunk files named by their absolute page number
-- and renames the pages it wrote. When it fails or leaves pages out, Ghostscript renders the
-- missing span and fills in only the missing pages; what darkline wrote stays under `page_png`.
local function render_darkline(st, first, last, cb, dpi)
  render_serial = render_serial + 1
  local tag = ("%d-%d-%d-%d"):format(dpi, first, vim.uv.os_getpid(), render_serial)
  local pattern = ("%s/chunk-%s-%%d.png"):format(st.dir, tag)
  local out = ("%s/chunk-%s-{page}.png"):format(st.dir, tag)
  -- Few pages at once and one raster thread each: pages.jobs renders run together, and the
  -- editor stays responsive while they do.
  local cmd = { "darkline", "render", st.pdf, "--pages", ("%d-%d"):format(first, last), "--dpi", tostring(dpi) }
  vim.list_extend(cmd, { "-o", out, "-q", "--threads", tostring(config().threads or 2), "--raster-threads", "1" })
  st.jobs = st.jobs or {}
  local obj
  obj = run(cmd, function(ok, err)
    if obj then
      st.jobs[obj] = nil
    end
    -- A killed darkline leaves its hidden temporary files beside the outputs it was writing.
    local ok_dir, scan = pcall(vim.fs.dir, st.dir)
    if ok_dir then
      for name in scan do
        if name:match("^%.chunk%-" .. vim.pesc(tag) .. "%-.*%.tmp$") then
          vim.fn.delete(st.dir .. "/" .. name)
        end
      end
    end
    local fill, gs_first, gs_last = {}, nil, nil
    for i = first, last do
      local chunk = pattern:format(i)
      if exists(chunk) then
        vim.uv.fs_rename(chunk, page_png(st, i, dpi))
      end
      if not exists(page_png(st, i, dpi)) then
        fill[i] = true
        gs_first = gs_first or i
        gs_last = i
      end
    end
    -- darkline writes each page atomically: the pages present are complete, whatever the
    -- exit code. Ghostscript only fills in what is missing.
    if not gs_first then
      return cb(true, err, "darkline")
    end
    if st.closed then
      return cb(false, err, "darkline")
    end
    render_gs(st, gs_first, gs_last, function(gs_ok, gs_err)
      if not gs_ok and err and err ~= "" then
        gs_err = (gs_err and gs_err ~= "") and ("%s (darkline: %s)"):format(gs_err, err) or ("darkline: " .. err)
      end
      cb(gs_ok, gs_err, "Ghostscript")
    end, dpi, fill)
  end)
  if obj then
    st.jobs[obj] = true
  end
end

local function render_range(st, first, last, cb, dpi)
  dpi = dpi or config().dpi
  if st.backend == "darkline" then
    return render_darkline(st, first, last, cb, dpi)
  end
  render_gs(st, first, last, cb, dpi)
end

local function win_for(buf)
  local win = vim.fn.bufwinid(buf)
  return win ~= -1 and win or nil
end

-- Window options that would push the page off-centre or draw over it.
local plain_window = {
  number = false,
  relativenumber = false,
  signcolumn = "no",
  foldcolumn = "0",
  statuscolumn = "",
  cursorline = false,
  colorcolumn = "",
  list = false,
  wrap = false,
  spell = false,
}

-- Closes a page's placement. Once an image has no placements left it is freed in the
-- terminal too: kitty keeps at most 320 MB of images and silently drops old unused ones
-- when that fills up (which zooming does quickly), while snacks would assume they are
-- still there and later draw an empty page.
local function release(p)
  pcall(p.close, p)
  local img = p.img
  if img and img.sent and not next(img.placements or {}) then
    pcall(snacks().image.terminal.request, { a = "d", d = "I", i = img.id })
    img.sent = false
  end
end

local function place(buf, png, opts)
  -- An image left over from earlier may have been dropped by the terminal; send it again.
  local ok, img = pcall(snacks().image.image.new, png)
  if ok and img.sent and not next(img.placements or {}) then
    img.sent = false
  end
  return snacks().image.placement.new(buf, png, opts)
end

local function close_placements(st)
  for i, p in pairs(st.placed) do
    release(p)
    st.placed[i] = nil
  end
  st.placed_at = {}
end

local function same_layout(a, b)
  return a and b and a.first == b.first and a.last == b.last and a.width == b.width and a.offset == b.offset
end

-- Only pages near the viewport get an image, so long documents stay light. A page that is
-- already shown keeps its image in the terminal: if it moved or was resized, its placement
-- is redrawn in place, which costs nothing, instead of sending the image again.
function M.sync(buf)
  local st, win = M.state[buf], win_for(buf)
  if not st or st.closed or not win or not st.count then
    return
  end
  local dirty = st.dirty_from or huge
  st.dirty_from = nil
  local top, bot = vim.fn.line("w0", win), vim.fn.line("w$", win)
  local margin = vim.api.nvim_win_get_height(win)
  local min_line, max_line = top - margin, bot + margin
  local base_dpi = config().dpi
  for i, p in pairs(st.placed) do
    if not st.layout[i] then
      release(p)
      st.placed[i], st.placed_at[i] = nil, nil
    end
  end
  for i = 1, st.count do
    local l = st.layout[i]
    if l then
      local near = l.last >= min_line and l.first <= max_line
      if near then
        local png = page_png(st, i, base_dpi)
        if l.dpi > base_dpi then
          local sharp_png = page_png(st, i, l.dpi)
          if exists(sharp_png) then
            png = sharp_png
          else
            local sharp_key = i .. "@" .. l.dpi
            if not st.sharpening[sharp_key] then
              -- Show the page now and swap in a sharper render once it is ready.
              st.sharpening[sharp_key] = true
              render_range(st, i, i, function()
                local current = st.layout[i]
                if not st.closed and current and current.dpi == l.dpi and exists(sharp_png) then
                  M.sync(buf)
                end
              end, l.dpi)
            end
          end
        end
        local p = st.placed[i]
        if p and p.img.src ~= png then
          release(p)
          st.placed[i], p = nil, nil
        end
        if not p or not same_layout(st.placed_at[i], l) or l.last >= dirty then
          local opts = {
            pos = { l.first, l.offset },
            range = { l.first, l.offset, l.last, l.offset },
            inline = true,
            conceal = true,
            width = l.width,
            height = l.last - l.first + 1,
            type = "image",
          }
          if not p then
            st.placed[i] = place(buf, png, opts)
          else
            p.opts = vim.tbl_extend("force", p.opts, opts)
            p._state = nil
            p:update()
          end
          st.placed_at[i] = { first = l.first, last = l.last, width = l.width, offset = l.offset }
        end
      elseif st.placed[i] then
        release(st.placed[i])
        st.placed[i], st.placed_at[i] = nil, nil
      end
    end
  end
end

local function current_position(buf, st)
  local win = win_for(buf)
  if not win then
    return
  end
  local count = st.count or 0
  local layout = st.layout
  local function locate(lnum)
    local best
    for i = 1, count do
      local l = layout[i]
      if l then
        if l.header <= lnum then
          best = i
        else
          break
        end
      end
    end
    if not best then
      return { page = 1, frac = 0 }
    end
    local l = layout[best]
    return { page = best, frac = (lnum - l.header) / max(1, l.last - l.header + 1) }
  end
  return { cursor = locate(vim.fn.line(".", win)), top = locate(vim.fn.line("w0", win)) }
end

local function restore_position(buf, st, pos)
  local win = win_for(buf)
  if not win or not pos then
    return
  end
  local function lnum(loc)
    local l = st.layout[loc.page]
    if not l then
      return 1
    end
    return l.header + math.floor(loc.frac * (l.last - l.header + 1) + 0.5)
  end
  local count = vim.api.nvim_buf_line_count(buf)
  vim.api.nvim_win_call(win, function()
    vim.fn.winrestview({
      topline = math.min(count, lnum(pos.top)),
      lnum = math.min(count, lnum(pos.cursor)),
      col = 0,
    })
  end)
end

--- Lays out the buffer: a header per page and enough blank lines for each page image.
function M.draw(buf)
  local st, win = M.state[buf], win_for(buf)
  if not st or st.closed then
    return
  end
  local pos = st.count and next(st.layout) and current_position(buf, st)
  st.layout = {}

  local lines, headers = {}, {}
  local ln = 0
  if not st.count then
    lines[1] = "  " .. (st.status or "Rendering pages…")
    ln = 1
  else
    local info = win and vim.fn.getwininfo(win)[1]
    -- At least one column, even in a split narrower than the sign and number columns.
    local avail = max(1, info and (info.width - info.textoff - 1) or vim.o.columns)
    local Snacks = snacks()
    local cells = Snacks.image.terminal.size()
    local cfg = config()
    local base_dpi = cfg.dpi
    -- Zoom scales the fitted width; pages can't grow past the window (no horizontal scroll).
    local fit = max(1, min(avail, cfg.max_width))
    st.zoom = min(st.zoom, avail / fit)
    local width = max(20, min(avail, floor(fit * st.zoom)))
    local count = st.count
    local dims = st.dims
    if not dims then
      dims = {}
      st.dims = dims
    end
    headers = table_new(count, 0)
    -- Header width is constant except for the page number's digit count.
    local base_title_w = vim.fn.strdisplaywidth(header_fmt:format(0, count)) - 1
    local scale_factor = 96 * cells.scale / cells.cell_width
    local aspect_factor = cells.cell_width / cells.cell_height
    local last_offset, last_pad = -1, ""
    local last_tpad_n, last_tpad = -1, ""
    for i = 1, count do
      local w, h, dpi = width, nil, base_dpi
      -- A damaged image has no usable size; it stays a placeholder instead.
      local meta = dims[i]
      if meta == nil and st.rendered[i] then
        local png = page_png(st, i, base_dpi)
        local ok, dim = pcall(Snacks.image.util.dim, png)
        if ok and type(dim) == "table" and (dim.width or 0) > 0 and (dim.height or 0) > 0 then
          meta = { width = dim.width, height = dim.height, dpi = snacks_dpi(png) }
        else
          meta = false
        end
        dims[i] = meta
      end
      if meta then
        -- Never wider than snacks' idea of the image's natural size, or it would draw it smaller.
        local natural = floor(meta.width / meta.dpi * scale_factor)
        w = max(1, min(w, natural))
        h = max(1, ceil(w * meta.height / meta.width * aspect_factor))
        -- Resolution that gives about one image pixel per screen pixel at this width.
        local needed = w * cells.cell_width / (meta.width / base_dpi)
        if needed > dpi * 1.15 then
          -- Capped: a page at 480 DPI already takes ~85 MB of the terminal's image memory.
          dpi = min(480, ceil(needed / 60) * 60)
        end
      end
      local offset = max(0, floor((avail - w) / 2))
      local pad
      if offset == last_offset then
        pad = last_pad
      else
        pad = rep(" ", offset)
        last_offset, last_pad = offset, pad
      end
      local title = header_fmt:format(i, count)
      local digits = i < 10 and 1 or (i < 100 and 2 or (i < 1000 and 3 or #tostring(i)))
      local tpad_n = max(0, floor((avail - (base_title_w + digits)) / 2))
      local tpad
      if tpad_n == last_tpad_n then
        tpad = last_tpad
      else
        tpad = rep(" ", tpad_n)
        last_tpad_n, last_tpad = tpad_n, tpad
      end
      ln = ln + 1
      local header = ln
      headers[i] = header
      lines[ln] = tpad .. title
      if h then
        for _ = 1, h do
          ln = ln + 1
          lines[ln] = pad
        end
        st.layout[i] = { header = header, first = header + 1, last = header + h, width = w, offset = offset, dpi = dpi }
      else
        ln = ln + 1
        lines[ln] = pad .. (st.rendered[i] and "(this page could not be shown)" or "rendering…")
      end
      ln = ln + 1
      lines[ln] = ""
    end
  end

  -- Only replace from the first changed line, so pages above keep their place untouched.
  local old = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local old_n = #old
  local from = 1
  while from <= ln and from <= old_n and lines[from] == old[from] do
    from = from + 1
  end
  if from <= ln or old_n > ln then
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, from - 1, -1, false, from == 1 and lines or vim.list_slice(lines, from, ln))
    vim.bo[buf].modifiable = false
    vim.bo[buf].modified = false
    st.dirty_from = min(st.dirty_from or huge, from)
  end
  require("docview.winopts").claim(buf, plain_window)
  if st.target_page and st.count then
    if win then
      local page = math.min(st.target_page, st.count)
      vim.api.nvim_win_call(win, function()
        vim.fn.winrestview({ topline = headers[page], lnum = headers[page], col = 0 })
      end)
      -- Pages above it still growing from a placeholder to their height would push it down.
      local settled = true
      for i = 1, page - 1 do
        if st.rendered[i] == nil then
          settled = false
          break
        end
      end
      if settled then
        st.target_page = nil
      end
    end
  else
    restore_position(buf, st, pos)
  end
  M.sync(buf)
end

-- Coalesces redraws: several renders finishing together cause one redraw.
local function request_draw(buf, st)
  if st.draw_pending then
    return
  end
  st.draw_pending = true
  vim.schedule(function()
    st.draw_pending = false
    if not st.closed and vim.api.nvim_buf_is_valid(buf) then
      M.draw(buf)
    end
  end)
end

local function render_all(buf, st)
  -- From the page shown first on, then the ones above it.
  local cfg = config()
  local base_dpi = cfg.dpi
  local chunk_size = cfg.chunk_size
  local max_jobs = max(1, cfg.jobs)
  local target = st.target_page or 1
  local todo, above = {}, {}
  for i = 1, st.count do
    if exists(page_png(st, i, base_dpi)) then
      st.rendered[i] = true
    elseif i < target then
      above[#above + 1] = i
    else
      todo[#todo + 1] = i
    end
  end
  vim.list_extend(todo, above)
  -- The first pages missing (the ones in view) get a job each so they appear as soon as
  -- possible; the rest are batched. Jobs run on several render processes at once.
  local jobs, k = {}, 1
  while k <= #todo do
    local size = #jobs < 2 and 1 or chunk_size
    local first, last = todo[k], todo[k]
    while k < #todo and todo[k + 1] == last + 1 and last - first + 1 < size do
      k = k + 1
      last = todo[k]
    end
    jobs[#jobs + 1] = { first, last }
    k = k + 1
  end

  M.draw(buf)
  local next_job, running = 1, 0
  local function start()
    while not st.closed and running < max_jobs and next_job <= #jobs do
      local job = jobs[next_job]
      next_job, running = next_job + 1, running + 1
      render_range(st, job[1], job[2], function(ok, err, tool)
        running = running - 1
        if st.closed then
          return
        end
        if not ok and not st.warned then
          st.warned = true
          vim.notify("docview: " .. (tool or "Ghostscript") .. " failed: " .. err, vim.log.levels.WARN)
        end
        for i = job[1], job[2] do
          st.rendered[i] = exists(page_png(st, i, base_dpi))
        end
        request_draw(buf, st)
        start()
      end, base_dpi)
    end
  end
  start()
end

--- Shows `path` as page images in `buf`, from page `page` (default 1). `on_fail(reason)` is
--- called if that is not possible.
function M.show(buf, path, on_fail, page)
  M.stop(buf)
  local dir, err = cache_dir(path)
  if not dir then
    return on_fail(err)
  end
  local st = {
    source = path,
    dir = dir,
    rendered = {},
    dims = {},
    layout = {},
    placed = {},
    placed_at = {},
    sharpening = {},
    jobs = {},
    zoom = 1,
    target_page = page and page > 1 and page or nil,
    status = "Rendering pages…",
  }
  if vim.fn.fnamemodify(path, ":e"):lower() ~= "pdf" and not exists(st.dir .. "/document.pdf") then
    st.status = "Converting with LibreOffice…"
  end
  M.state[buf] = st
  M.draw(buf)

  to_pdf(st, function(pdf, err)
    if st.closed then
      return
    end
    if not pdf then
      M.stop(buf)
      return on_fail(err)
    end
    st.pdf = pdf
    page_count(pdf, function(count, backend)
      if st.closed then
        return
      end
      if count == nil or count < 1 then
        M.stop(buf)
        return on_fail(
          darkline.usable() and "could not read the PDF (darkline, Ghostscript)" or "Ghostscript could not read the PDF"
        )
      end
      st.backend = backend or "gs"
      st.count = count
      render_all(buf, st)
    end)
  end)

  vim.api.nvim_clear_autocmds({ group = group, buffer = buf })
  vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
    group = group,
    buffer = buf,
    callback = function()
      M.stop(buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = buf,
    callback = function()
      M.draw(buf)
    end,
  })
  -- Leaving its last window (`:e other`, `:bnext`, a picker): the images leave the terminal
  -- until the buffer is shown again.
  vim.api.nvim_create_autocmd("BufWinLeave", {
    group = group,
    buffer = buf,
    callback = function()
      close_placements(st)
    end,
  })
end

--- The text of page `n` of `pdf` as lines: from darkline when it is used, else pdftotext
--- when installed, else from Ghostscript. Waits for it (a few seconds at most); nil when
--- none could read it.
function M.page_text(pdf, n)
  local cmds = {}
  if darkline.usable() then
    -- Only editable documents ask for a page's text here: their PDFs come from LibreOffice
    -- and have text, so OCR is not worth blocking the editor on (the text view runs it in
    -- the background). Plain reading order, like the pdftotext call below (no -layout).
    -- A process killed by a signal may have printed only part.
    cmds[1] = { cmd = { "darkline", "text", pdf, "-p", tostring(n), "-q", "--ocr", "off" }, whole = true }
  end
  if vim.fn.executable("pdftotext") == 1 then
    cmds[#cmds + 1] = { cmd = { "pdftotext", "-enc", "UTF-8", "-f", tostring(n), "-l", tostring(n), pdf, "-" } }
  end
  cmds[#cmds + 1] = { cmd = { "gs", "-q", "-dSAFER", "-dBATCH", "-dNOPAUSE", "-sDEVICE=txtwrite", "-dFirstPage=" .. n, "-dLastPage=" .. n, "-o", "-", pdf } }
  for _, entry in ipairs(cmds) do
    local ok, obj = pcall(vim.system, entry.cmd, { text = true })
    if ok then
      local r = obj:wait(math.min(timeout(), 5000))
      if r.code == 0 and not (entry.whole and (r.signal or 0) ~= 0) and vim.trim(r.stdout or "") ~= "" then
        return vim.split(r.stdout:gsub("\r\n?", "\n"), "\n", { plain = true })
      end
    end
  end
end

--- Converts `path` to PDF if needed, then calls `cb(ready)`; `ready` is true when it was
--- already converted (or is a PDF), so `M.show` can draw pages without waiting.
--- Used by picker previews, whose conversions replace each other while queued.
function M.prepare(path, cb)
  local dir = cache_dir(path)
  if not dir then
    return
  end
  local st = { source = path, dir = dir }
  local cached = vim.fn.fnamemodify(path, ":e"):lower() == "pdf" or exists(st.dir .. "/document.pdf")
  if cached then
    return cb(true)
  end
  preparing[dir] = (preparing[dir] or 0) + 1
  to_pdf(st, function(pdf)
    local count = preparing[dir]
    if count then
      if count <= 1 then
        preparing[dir] = nil
      else
        preparing[dir] = count - 1
      end
    end
    if pdf then
      cb(false)
    end
  end, true)
end

-- Coalesces scroll and resize updates per buffer into one per event loop tick. A resize
-- usually also scrolls; "draw" (which syncs too) then wins over "sync".
---@type table<number, "sync"|"draw">
local pending = {}
local function schedule(buf, action)
  if pending[buf] then
    if action == "draw" then
      pending[buf] = "draw"
    end
    return
  end
  pending[buf] = action
  vim.schedule(function()
    local todo = pending[buf]
    pending[buf] = nil
    if vim.api.nvim_buf_is_valid(buf) then
      M[todo](buf)
    end
  end)
end

vim.api.nvim_create_autocmd("WinScrolled", {
  group = vim.api.nvim_create_augroup("docview.pages.scroll", { clear = true }),
  callback = function()
    for buf in pairs(M.state) do
      if win_for(buf) then
        schedule(buf, "sync")
      end
    end
  end,
})

vim.api.nvim_create_autocmd("WinResized", {
  group = vim.api.nvim_create_augroup("docview.pages.resize", { clear = true }),
  callback = function()
    for _, win in ipairs(vim.v.event.windows or {}) do
      local buf = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win)
      if buf and M.state[buf] then
        schedule(buf, "draw")
      end
    end
  end,
})

--- Stops rendering and removes the page images; the buffer keeps its lines.
function M.stop(buf)
  local st = M.state[buf]
  if not st then
    return
  end
  st.closed = true
  for i = #office_queue, 1, -1 do
    if office_queue[i].st == st then
      table.remove(office_queue, i)
    end
  end
  for obj in pairs(st.jobs or {}) do
    pcall(obj.kill, obj, "sigterm")
  end
  st.jobs = {}
  close_placements(st)
  M.state[buf] = nil
  vim.api.nvim_clear_autocmds({ group = group, buffer = buf })
  require("docview.winopts").release(buf)
end

--- Zooms by `delta` (0.2 = 20%); 0 fits the page to the window again.
function M.zoom(buf, delta)
  local st = M.state[buf]
  if not st or not st.count then
    return
  end
  local before = st.zoom
  st.zoom = delta == 0 and 1 or math.max(0.3, st.zoom + delta)
  M.draw(buf)
  local msg = ("docview: zoom %d%%"):format(math.floor(st.zoom * 100 + 0.5))
  if delta > 0 and st.zoom <= before + 1e-6 then
    msg = msg .. " (page already fills the window)"
  end
  vim.api.nvim_echo({ { msg } }, false, {})
end

return M
