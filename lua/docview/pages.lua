-- Page view: renders each page of a document to a PNG and shows it with snacks.nvim's
-- image support (kitty graphics protocol), the way a PDF viewer would.
--
-- Office files go through LibreOffice to become a PDF, Ghostscript turns PDF pages into
-- PNGs, and everything is cached by file path, size and mtime so reopening is instant.
-- Each page is laid over as many blank buffer lines as it is tall, so it scrolls line by line.
local M = {}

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
---@field closed? boolean
---@field jobs table<vim.SystemObj, boolean> Ghostscript processes still rendering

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
  local candidates = { "soffice", "libreoffice" }
  local opt = vim.fn.glob("/opt/libreoffice*/program/soffice", false, true)
  table.sort(opt, function(a, b)
    return version_of(a) > version_of(b)
  end)
  vim.list_extend(candidates, opt)
  candidates[#candidates + 1] = "/Applications/LibreOffice.app/Contents/MacOS/soffice"
  for _, bin in ipairs(candidates) do
    if vim.fn.executable(bin) == 1 then
      return bin
    end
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
  if vim.fn.fnamemodify(path, ":e"):lower() == "epub" then
    -- E-books reflow to the screen and have no fixed pages; LibreOffice can't open them.
    return false, "EPUB books have no fixed pages"
  end
  if vim.fn.executable("gs") == 0 then
    return false, "Ghostscript is not installed (" .. require("docview.install").hint("ghostscript") .. ")"
  end
  if vim.fn.fnamemodify(path, ":e"):lower() ~= "pdf" and not soffice() then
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
local function page_png(st, i, dpi)
  return ("%s/page-%04d-%d.png"):format(st.dir, i, dpi or config().dpi)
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
  local at = head:find("pHYs", 1, true)
  if not at or at + 12 > #head then
    return 72
  end
  local x = head:byte(at + 4) * 16777216 + head:byte(at + 5) * 65536 + head:byte(at + 6) * 256 + head:byte(at + 7)
  local unit = head:byte(at + 12)
  if unit ~= 1 or x == 0 then
    return 72
  end
  return x / 100
end

--- Whether a cache folder is being shown right now (so cleanup must leave it alone).
function M.in_use(dir)
  for _, st in pairs(M.state) do
    if st.dir == dir then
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
  local key = table.concat({ path, stat.size, stat.mtime.sec, stat.mtime.nsec }, ":")
  local root = require("docview.cache").root()
  local prefix = vim.fn.sha256(path):sub(1, 12)
  local dir = ("%s/%s-%s"):format(root, prefix, vim.fn.sha256(key):sub(1, 12))
  if vim.fn.isdirectory(dir) == 1 then
    local now = os.time()
    vim.uv.fs_utime(dir, now, now)
    return dir
  end
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ path }, dir .. "/source")
  -- The document changed since it was last rendered: its earlier versions are useless now.
  for name in vim.fs.dir(root) do
    local other = root .. "/" .. name
    if vim.startswith(name, prefix .. "-") and other ~= dir and not M.in_use(other) then
      vim.fn.delete(other, "rf")
    end
  end
  return dir
end

-- LibreOffice cannot run twice on one profile, so conversions wait their turn.
local office_queue, office_busy = {}, false

local function next_conversion()
  if office_busy or #office_queue == 0 then
    return
  end
  office_busy = true
  local job = table.remove(office_queue, 1)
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
      vim.schedule(next_conversion)
      if timed_out then
        vim.fn.delete(produced)
        job.cb(nil, ("LibreOffice timed out after %d s converting the file"):format(math.floor(timeout() / 1000)))
      elseif exists(produced) then
        vim.uv.fs_rename(produced, job.out)
        job.cb(job.out)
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
        table.remove(office_queue, i)
      end
    end
  end
  table.insert(office_queue, { source = st.source, dir = st.dir, out = out, cb = cb, preview = preview })
  next_conversion()
end

local function ps_string(s)
  return "(" .. s:gsub("[\\()]", "\\%0") .. ")"
end

-- The number of pages, from pdfinfo (poppler) when installed, else from Ghostscript. The
-- PDF may come from anywhere, so Ghostscript stays in its sandbox (-dSAFER) and is only
-- allowed to read that one file.
local function page_count(pdf, cb)
  local opts = { text = true, timeout = timeout() }
  local function ghostscript()
    local cmd = { "gs", "-q", "-dNODISPLAY", "-dSAFER", "--permit-file-read=" .. pdf, "-dBATCH", "-dNOPAUSE" }
    vim.list_extend(cmd, { "-c", ps_string(pdf) .. " (r) file runpdfbegin pdfpagecount = quit" })
    local ok = pcall(vim.system, cmd, opts, function(r)
      vim.schedule(function()
        cb(r.code == 0 and tonumber(vim.trim(r.stdout or "")) or nil)
      end)
    end)
    if not ok then
      cb(nil)
    end
  end
  if vim.fn.executable("pdfinfo") == 0 then
    return ghostscript()
  end
  local ok = pcall(vim.system, { "pdfinfo", pdf }, opts, function(r)
    local count = r.code == 0 and tonumber(("\n" .. (r.stdout or "")):match("\nPages:%s*(%d+)") or "")
    vim.schedule(function()
      if count then
        cb(count)
      else
        ghostscript()
      end
    end)
  end)
  if not ok then
    ghostscript()
  end
end

-- Distinguishes the temporary files of renders running at once, also across Neovim instances.
local render_serial = 0

local function render_range(st, first, last, cb, dpi)
  dpi = dpi or config().dpi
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
    -- After a failure (or being stopped) the last page written may be incomplete.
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
        vim.uv.fs_rename(chunk, page_png(st, i, dpi))
      end
    end
    cb(ok, err)
  end)
  if obj then
    st.jobs[obj] = true
  end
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

-- Each window's own values from before it showed pages, to give back when it stops.
-- `active` while the window shows pages. The values are kept afterwards: Neovim remembers a
-- buffer's window options and brings the plain ones back with the document, so they can't
-- be read again then.
---@type table<number, {active:boolean, values:table<string, any>}>
local saved_options = {}

local function window_values(win)
  local values = {}
  for name in pairs(plain_window) do
    local ok, value = pcall(vim.api.nvim_get_option_value, name, { scope = "local", win = win })
    if ok then
      values[name] = value
    end
  end
  return values
end

local function set_window_options(win, plain)
  local saved = saved_options[win]
  if plain then
    if not saved or not (saved.active or vim.deep_equal(window_values(win), plain_window)) then
      saved = { values = window_values(win) }
      saved_options[win] = saved
    end
    saved.active = true
    for name, value in pairs(plain_window) do
      pcall(vim.api.nvim_set_option_value, name, value, { scope = "local", win = win })
    end
    return
  end
  if saved and saved.active and vim.api.nvim_win_is_valid(win) then
    saved.active = false
    for name, value in pairs(saved.values) do
      pcall(vim.api.nvim_set_option_value, name, value, { scope = "local", win = win })
    end
  end
end

-- Gives the windows showing `buf` their options back.
local function restore_windows(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    set_window_options(win, false)
  end
end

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
  local dirty = st.dirty_from or math.huge
  st.dirty_from = nil
  local top, bot = vim.fn.line("w0", win), vim.fn.line("w$", win)
  local margin = vim.api.nvim_win_get_height(win)
  for i, p in pairs(st.placed) do
    if not st.layout[i] then
      release(p)
      st.placed[i], st.placed_at[i] = nil, nil
    end
  end
  for i, l in pairs(st.layout) do
    local near = l.last >= top - margin and l.first <= bot + margin
    if near then
      local png = page_png(st, i)
      if l.dpi > config().dpi then
        if exists(page_png(st, i, l.dpi)) then
          png = page_png(st, i, l.dpi)
        elseif not st.sharpening[i .. "@" .. l.dpi] then
          -- Show the page now and swap in a sharper render once it is ready.
          st.sharpening[i .. "@" .. l.dpi] = true
          render_range(st, i, i, function()
            local current = st.layout[i]
            if not st.closed and current and current.dpi == l.dpi and exists(page_png(st, i, l.dpi)) then
              M.sync(buf)
            end
          end, l.dpi)
        end
      end
      local p = st.placed[i]
      if p and p.img.src ~= png then
        release(p)
        st.placed[i], p = nil, nil
      end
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
      elseif not same_layout(st.placed_at[i], l) or l.last >= dirty then
        p.opts = vim.tbl_extend("force", p.opts, opts)
        p._state = nil
        p:update()
      end
      st.placed_at[i] = vim.deepcopy(l)
    elseif st.placed[i] then
      release(st.placed[i])
      st.placed[i], st.placed_at[i] = nil, nil
    end
  end
end

local function current_position(buf, st)
  local win = win_for(buf)
  if not win then
    return
  end
  local function locate(lnum)
    local best
    for i, l in pairs(st.layout) do
      if l.header <= lnum and (not best or l.header > st.layout[best].header) then
        best = i
      end
    end
    if not best then
      return { page = 1, frac = 0 }
    end
    local l = st.layout[best]
    return { page = best, frac = (lnum - l.header) / math.max(1, l.last - l.header + 1) }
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
  if not st.count then
    lines = { "  " .. (st.status or "Rendering pages…") }
  else
    local info = win and vim.fn.getwininfo(win)[1]
    -- At least one column, even in a split narrower than the sign and number columns.
    local avail = math.max(1, info and (info.width - info.textoff - 1) or vim.o.columns)
    local Snacks = snacks()
    local cells = Snacks.image.terminal.size()
    -- Zoom scales the fitted width; pages can't grow past the window (no horizontal scroll).
    local fit = math.max(1, math.min(avail, config().max_width))
    st.zoom = math.min(st.zoom, avail / fit)
    local width = math.max(20, math.min(avail, math.floor(fit * st.zoom)))
    for i = 1, st.count do
      local png = page_png(st, i)
      local w, h, dpi = width, nil, config().dpi
      -- A damaged image has no usable size; it stays a placeholder instead.
      local ok, dim = false, nil
      if st.rendered[i] then
        ok, dim = pcall(Snacks.image.util.dim, png)
        ok = ok and type(dim) == "table" and (dim.width or 0) > 0 and (dim.height or 0) > 0
      end
      if ok then
        -- Never wider than snacks' idea of the image's natural size, or it would draw it smaller.
        local natural = math.floor(dim.width / snacks_dpi(png) * 96 * cells.scale / cells.cell_width)
        w = math.max(1, math.min(w, natural))
        h = math.max(1, math.ceil(w * dim.height / dim.width * cells.cell_width / cells.cell_height))
        -- Resolution that gives about one image pixel per screen pixel at this width.
        local needed = w * cells.cell_width / (dim.width / config().dpi)
        if needed > dpi * 1.15 then
          -- Capped: a page at 480 DPI already takes ~85 MB of the terminal's image memory.
          dpi = math.min(480, math.ceil(needed / 60) * 60)
        end
      end
      local offset = math.max(0, math.floor((avail - w) / 2))
      local pad = string.rep(" ", offset)
      local title = header_fmt:format(i, st.count)
      local header = #lines + 1
      headers[i] = header
      lines[#lines + 1] = string.rep(" ", math.max(0, math.floor((avail - vim.fn.strdisplaywidth(title)) / 2))) .. title
      if h then
        for _ = 1, h do
          lines[#lines + 1] = pad
        end
        st.layout[i] = { header = header, first = header + 1, last = header + h, width = w, offset = offset, dpi = dpi }
      else
        lines[#lines + 1] = pad .. (st.rendered[i] and "(this page could not be shown)" or "rendering…")
      end
      lines[#lines + 1] = ""
    end
  end

  -- Only replace from the first changed line, so pages above keep their place untouched.
  local old = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local from = 1
  while from <= #lines and from <= #old and lines[from] == old[from] do
    from = from + 1
  end
  if from <= #lines or #old > #lines then
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, from - 1, -1, false, vim.list_slice(lines, from))
    vim.bo[buf].modifiable = false
    vim.bo[buf].modified = false
    st.dirty_from = math.min(st.dirty_from or math.huge, from)
  end
  if win then
    set_window_options(win, true)
  end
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
  local todo, above = {}, {}
  for i = 1, st.count do
    if exists(page_png(st, i)) then
      st.rendered[i] = true
    elseif i < (st.target_page or 1) then
      above[#above + 1] = i
    else
      todo[#todo + 1] = i
    end
  end
  vim.list_extend(todo, above)
  -- The first pages missing (the ones in view) get a job each so they appear as soon as
  -- possible; the rest are batched. Jobs run on several Ghostscript processes at once.
  local jobs, k = {}, 1
  while k <= #todo do
    local size = #jobs < 2 and 1 or config().chunk_size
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
    while not st.closed and running < math.max(1, config().jobs) and next_job <= #jobs do
      local job = jobs[next_job]
      next_job, running = next_job + 1, running + 1
      render_range(st, job[1], job[2], function(ok, err)
        running = running - 1
        if st.closed then
          return
        end
        if not ok and not st.warned then
          st.warned = true
          vim.notify("docview: Ghostscript failed: " .. err, vim.log.levels.WARN)
        end
        for i = job[1], job[2] do
          st.rendered[i] = exists(page_png(st, i))
        end
        request_draw(buf, st)
        start()
      end)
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
      return on_fail(err)
    end
    st.pdf = pdf
    page_count(pdf, function(count)
      if st.closed then
        return
      end
      if not count or count < 1 then
        return on_fail("Ghostscript could not read the PDF")
      end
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
  -- Leaving its last window (`:e other`, `:bnext`, a picker): the window gets its options
  -- back, and the images leave the terminal until the buffer is shown again.
  vim.api.nvim_create_autocmd("BufWinLeave", {
    group = group,
    buffer = buf,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_get_buf(win) == buf then
        set_window_options(win, false)
      end
      close_placements(st)
    end,
  })
end

--- The text of page `n` of `pdf` as lines: from pdftotext when installed, else from
--- Ghostscript. Waits for it (a few seconds at most); nil when neither could read it.
function M.page_text(pdf, n)
  local cmds = {}
  if vim.fn.executable("pdftotext") == 1 then
    cmds[1] = { "pdftotext", "-enc", "UTF-8", "-f", tostring(n), "-l", tostring(n), pdf, "-" }
  end
  cmds[#cmds + 1] = { "gs", "-q", "-dSAFER", "-dBATCH", "-dNOPAUSE", "-sDEVICE=txtwrite", "-dFirstPage=" .. n, "-dLastPage=" .. n, "-o", "-", pdf }
  for _, cmd in ipairs(cmds) do
    local ok, obj = pcall(vim.system, cmd, { text = true })
    if ok then
      local r = obj:wait(math.min(timeout(), 5000))
      if r.code == 0 and vim.trim(r.stdout or "") ~= "" then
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
  to_pdf(st, function(pdf)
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

local windows = vim.api.nvim_create_augroup("docview.pages.windows", { clear = true })
-- A window that showed pages and now shows another buffer, however it got there (also
-- when the document stays visible in another window, which skips BufWinLeave).
vim.api.nvim_create_autocmd("BufWinEnter", {
  group = windows,
  callback = function(ev)
    local win = vim.api.nvim_get_current_win()
    if saved_options[win] and saved_options[win].active and not M.state[ev.buf] then
      set_window_options(win, false)
    end
  end,
})
vim.api.nvim_create_autocmd("WinClosed", {
  group = windows,
  callback = function(ev)
    saved_options[tonumber(ev.match)] = nil
  end,
})

--- Stops rendering and removes the page images; the buffer keeps its lines.
function M.stop(buf)
  local st = M.state[buf]
  if not st then
    return
  end
  st.closed = true
  for obj in pairs(st.jobs or {}) do
    pcall(obj.kill, obj, "sigterm")
  end
  st.jobs = {}
  close_placements(st)
  M.state[buf] = nil
  vim.api.nvim_clear_autocmds({ group = group, buffer = buf })
  restore_windows(buf)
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
