-- Version history for edited documents. Before a save (or a restore) overwrites a
-- document, the version on disk is copied to
--   stdpath("data")/docview/backups/<path hash>/<YYYYMMDD-HHMMSS>.<ext>
-- next to a `source` file naming the document. :DocviewHistory lists the versions in a
-- picker where each can be previewed, opened, compared with the current version or restored.
local M = {}

local uv = vim.uv
local match = string.match
local sub = string.sub

local function notify(msg, level)
  vim.notify("docview: " .. msg, level or vim.log.levels.INFO)
end

function M.root()
  return vim.fn.stdpath("data") .. "/docview/backups"
end

--- The folder holding the versions of the document at `path`.
function M.dir(path)
  return M.root() .. "/" .. sub(vim.fn.sha256(path), 1, 12)
end

local stamp_pattern = "^(%d%d%d%d)(%d%d)(%d%d)%-(%d%d)(%d%d)(%d%d)"

--- The time a backup was made, from its name (a copy may keep the document's own mtime).
function M.time_of(name)
  local y, mo, d, h, mi, s = match(name, stamp_pattern)
  if not y then
    return nil
  end
  return os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s })
end

-- Before backups were kept per document they sat in the backups folder as
-- <name>-<stamp>.<ext>. Move the ones matching this document's name into its folder.
local function adopt_legacy(path, dir)
  local root = M.root()
  local handle = uv.fs_scandir(root)
  if not handle then
    return
  end
  local stem, ext = vim.fn.fnamemodify(path, ":t:r"), vim.fn.fnamemodify(path, ":e")
  local prefix = stem .. "-"
  local plen = #prefix
  local pat = "^(%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d)%." .. vim.pesc(ext) .. "$"
  local made_dir = false
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if kind == nil then
      local st = uv.fs_lstat(root .. "/" .. name)
      kind = st and st.type or "unknown"
    end
    if kind == "file" and sub(name, 1, plen) == prefix then
      local stamp = match(sub(name, plen + 1), pat)
      if stamp then
        if not made_dir then
          vim.fn.mkdir(dir, "p")
          made_dir = true
        end
        -- Never replace a version already there; number it like a same-second save.
        local dest, n = ("%s/%s.%s"):format(dir, stamp, ext), 2
        while uv.fs_stat(dest) do
          dest, n = ("%s/%s-%d.%s"):format(dir, stamp, n, ext), n + 1
        end
        uv.fs_rename(root .. "/" .. name, dest)
      end
    end
  end
end

---@class docview.Version
---@field file string
---@field time number

--- The versions in one document's history folder, newest first.
---@return docview.Version[]
function M.versions_in(dir)
  local list, count = {}, 0
  local handle = uv.fs_scandir(dir)
  if handle then
    while true do
      local name, kind = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      if kind == nil then
        local st = uv.fs_lstat(dir .. "/" .. name)
        kind = st and st.type or "unknown"
      end
      local time = kind == "file" and M.time_of(name)
      if time then
        -- Saves within the same second are numbered: <stamp>-2.<ext>, <stamp>-3.<ext>, …
        local n = tonumber(match(name, "^%d+%-%d+%-(%d+)%.")) or 1
        count = count + 1
        list[count] = { file = dir .. "/" .. name, time = time, n = n }
      end
    end
  end
  if count > 1 then
    table.sort(list, function(a, b)
      if a.time ~= b.time then
        return a.time > b.time
      end
      return a.n > b.n
    end)
  end
  return list
end

--- The saved versions of `path`, newest first.
---@return docview.Version[]
function M.versions(path)
  local dir = M.dir(path)
  adopt_legacy(path, dir)
  return M.versions_in(dir)
end

--- Whether two files hold the same bytes, read a piece at a time (documents can be large).
function M.same_content(a, b)
  local sa, sb = uv.fs_stat(a), uv.fs_stat(b)
  if not (sa and sb and sa.size == sb.size) then
    return false
  end
  if sa.size == 0 or (sa.ino and sb.ino and sa.ino == sb.ino and sa.dev == sb.dev) then
    return true
  end
  local fa, fb = io.open(a, "rb"), io.open(b, "rb")
  local same = fa ~= nil and fb ~= nil
  while same do
    local ca, cb = fa:read(65536), fb:read(65536)
    same = ca == cb
    if not ca then
      break
    end
  end
  if fa then
    fa:close()
  end
  if fb then
    fb:close()
  end
  return same
end
local same_content = M.same_content

--- Saves the version of `path` currently on disk to its history. Returns the backup's path
--- (an existing one if the newest backup is identical), or nil and an error.
function M.backup(path)
  if not uv.fs_stat(path) then
    return nil, "file not found"
  end
  local dir = M.dir(path)
  vim.fn.mkdir(dir, "p")
  local source_file = dir .. "/source"
  if not uv.fs_stat(source_file) then
    vim.fn.writefile({ path }, source_file)
  end
  adopt_legacy(path, dir)
  local latest = M.versions_in(dir)[1]
  if latest and same_content(latest.file, path) then
    return latest.file
  end
  local ext, stamp = vim.fn.fnamemodify(path, ":e"), os.date("%Y%m%d-%H%M%S")
  local file, n = ("%s/%s.%s"):format(dir, stamp, ext), 2
  while uv.fs_stat(file) do
    file, n = ("%s/%s-%d.%s"):format(dir, stamp, n, ext), n + 1
  end
  local ok, err = uv.fs_copyfile(path, file)
  if not ok then
    return nil, err
  end
  return file
end

function M.label(time, now)
  local ago = ""
  local d = (now or os.time()) - time
  if d < 60 then
    ago = "just now"
  elseif d < 3600 then
    ago = ("%d min ago"):format(d / 60)
  elseif d < 86400 then
    ago = ("%d h ago"):format(d / 3600)
  else
    local days = math.floor(d / 86400)
    ago = ("%d day%s ago"):format(days, days == 1 and "" or "s")
  end
  return os.date("%a %d %b %Y, %H:%M:%S", time), ago
end

-- Text of a document for comparing versions, as `cb(lines, filetype)`: Markdown with one
-- line per paragraph, so the diff lines up by paragraph, or CSV with formulas for
-- spreadsheets. When pandoc can't read it (an old pandoc and RTF), the viewer's text.
local function document_text(file, ext, cb)
  if ext == "xlsx" then
    local lines, err = require("docview.edit").csv_lines(file)
    return cb(lines or { "could not read: " .. tostring(err) }, "csv")
  end
  local function viewer_text()
    require("docview").convert_async(file, ext, function(text, conv)
      cb(require("docview").text_lines(file, ext, text, conv))
    end)
  end
  local from = ({ docx = "docx", odt = "odt", rtf = "rtf" })[ext]
  if not from or vim.fn.executable("pandoc") == 0 then
    return viewer_text()
  end
  local opts = { text = true, timeout = require("docview").config.timeout }
  local ok = pcall(vim.system, { "pandoc", "--from=" .. from, "--to=gfm", "--wrap=none", file }, opts, function(r)
    vim.schedule(function()
      if r.code == 0 and (r.signal or 0) == 0 then
        cb(vim.split(r.stdout, "\n", { plain = true }), "markdown")
      else
        viewer_text()
      end
    end)
  end)
  if not ok then
    viewer_text()
  end
end

--- Opens a tab comparing the text of `version` (left) with the current document (right).
function M.diff(path, version)
  local ext, name = vim.fn.fnamemodify(path, ":e"):lower(), vim.fn.fnamemodify(path, ":t")
  vim.cmd("tabnew")
  local sides = {}
  local function side(win, title)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    pcall(vim.api.nvim_buf_set_name, buf, ("docview-diff://%s (%s)"):format(name, title))
    vim.api.nvim_win_set_buf(win, buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Loading…" })
    vim.bo[buf].modifiable = false
    vim.wo[win].wrap = true
    return { buf = buf, win = win }
  end
  local left_win = vim.api.nvim_get_current_win()
  vim.cmd("rightbelow vsplit")
  sides[1] = side(left_win, M.label(version.time))
  sides[2] = side(vim.api.nvim_get_current_win(), "current")
  local pending = 2
  for i, file in ipairs({ version.file, path }) do
    document_text(file, ext, function(lines, ft)
      local s = sides[i]
      if not vim.api.nvim_buf_is_valid(s.buf) then
        return
      end
      vim.bo[s.buf].modifiable = true
      vim.api.nvim_buf_set_lines(s.buf, 0, -1, false, lines)
      vim.bo[s.buf].modifiable = false
      vim.bo[s.buf].filetype = ft or "text"
      pending = pending - 1
      if pending == 0 then
        for _, x in ipairs(sides) do
          if vim.api.nvim_win_is_valid(x.win) then
            vim.api.nvim_win_call(x.win, function()
              vim.cmd("diffthis")
            end)
          end
        end
      end
    end)
  end
end

--- Replaces the document with `version`, after saving the current one to the history.
---@param opts? {confirm?: boolean}
function M.restore(path, version, opts)
  opts = opts or {}
  local name = vim.fn.fnamemodify(path, ":t")
  local edit = package.loaded["docview.edit"]
  for buf, s in pairs(edit and edit.sessions or {}) do
    if s.source == path and vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].modified then
      return notify(("%s has unsaved edits; save or discard them first"):format(name), vim.log.levels.WARN)
    end
  end
  local form = package.loaded["docview.form"]
  local form_bufs = {}
  for buf, s in pairs(form and form.sessions or {}) do
    if s.source == path and vim.api.nvim_buf_is_valid(buf) then
      if vim.bo[buf].modified then
        return notify(("%s has unsaved edits; save or discard them first"):format(name), vim.log.levels.WARN)
      end
      form_bufs[#form_bufs + 1] = buf
    end
  end
  if opts.confirm ~= false then
    local msg = ("Restore %s to the version from %s?\nThe current version is kept in its history."):format(
      name,
      M.label(version.time)
    )
    if vim.fn.confirm(msg, "&Restore\n&Cancel", 2) ~= 1 then
      return
    end
  end
  if vim.uv.fs_stat(path) then
    local saved, err = M.backup(path)
    if not saved then
      return notify("not restored: could not save the current version: " .. err, vim.log.levels.ERROR)
    end
  end
  -- A short temporary name: the document's own name plus a suffix can be too long for the
  -- filesystem (a name near the 255-byte limit could never be restored).
  local tmp = ("%s/.docview-restore-%d-%s"):format(
    vim.fn.fnamemodify(path, ":h"),
    vim.uv.os_getpid(),
    vim.fn.sha256(path):sub(1, 12)
  )
  local ok, cerr = vim.uv.fs_copyfile(version.file, tmp)
  local renamed, rerr = ok and vim.uv.fs_rename(tmp, path)
  if not renamed then
    vim.fn.delete(tmp)
    return notify("not restored: " .. tostring(cerr or rerr), vim.log.levels.ERROR)
  end
  -- Close an unmodified form for this document properly; it is rendered as the viewer
  -- in the loop below after the restore, never as a form buffer.
  for _, fbuf in ipairs(form_bufs) do
    if form and form.sessions[fbuf] and vim.api.nvim_buf_is_valid(fbuf) then
      if vim.fn.bufwinid(fbuf) ~= -1 then
        form.return_to_viewer(fbuf, { no_render = true })
      else
        form.stop(fbuf)
        pcall(vim.api.nvim_buf_delete, fbuf, { force = true })
      end
    end
  end
  -- Show the restored version wherever the document is open (editing ends there).
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local state = vim.api.nvim_buf_is_loaded(buf) and vim.b[buf].docview
    if state and state.source == path and state.view ~= "preview" and state.view ~= "form" then
      require("docview").render(buf, path)
    end
  end
  notify(("restored %s to the version from %s"):format(name, M.label(version.time)))
  return true
end

local function current_document(arg)
  if arg and arg ~= "" then
    return vim.fn.fnamemodify(vim.fn.expand(arg), ":p")
  end
  local state = vim.b.docview
  if state and state.source then
    return state.source
  end
  local name = vim.api.nvim_buf_get_name(0)
  return name ~= "" and name or nil
end

local function open_version(version)
  vim.cmd("vsplit " .. vim.fn.fnameescape(version.file))
end

--- Lists the versions of a document (the current buffer's by default) in a picker.
function M.pick(arg)
  local path = current_document(arg)
  if not path then
    return notify("no document to show the history of", vim.log.levels.WARN)
  end
  local name = vim.fn.fnamemodify(path, ":t")
  local versions = M.versions(path)
  if #versions == 0 then
    return notify(("%s has no saved versions yet (they are made when you save an edit)"):format(name))
  end

  local now = os.time()
  local ok, Snacks = pcall(require, "snacks")
  if not ok or not Snacks.picker then
    local items = {}
    for i, v in ipairs(versions) do
      local when, ago = M.label(v.time, now)
      items[i] = { version = v, text = ("%s (%s)"):format(when, ago) }
    end
    return vim.ui.select(items, {
      prompt = "History of " .. name,
      format_item = function(item)
        return item.text
      end,
    }, function(item)
      if not item then
        return
      end
      vim.ui.select({ "Open", "Compare with the current version", "Restore" }, { prompt = item.text }, function(choice)
        if choice == "Open" then
          open_version(item.version)
        elseif choice == "Restore" then
          M.restore(path, item.version)
        elseif choice then
          M.diff(path, item.version)
        end
      end)
    end)
  end

  local items = { { file = path, text = "current version", current = true, preview_title = name .. " · current" } }
  for _, v in ipairs(versions) do
    local when, ago = M.label(v.time, now)
    items[#items + 1] = { file = v.file, text = when, ago = ago, version = v, preview_title = name .. " · " .. when }
  end
  local function with_version(fn)
    return function(picker, item)
      if not item or item.current then
        return notify("pick an earlier version")
      end
      picker:close()
      vim.schedule(function()
        fn(item.version)
      end)
    end
  end
  local keys = {
    ["<c-e>"] = { "docview_compare", mode = { "n", "i" }, desc = "Compare with the current version" },
    ["<c-o>"] = { "docview_restore", mode = { "n", "i" }, desc = "Restore this version" },
  }
  return Snacks.picker({
    title = ("History of %s   ⏎ open · ^E compare · ^O restore"):format(name),
    items = items,
    preview = "file",
    format = function(item)
      if item.current then
        return { { "● current version", "SnacksPickerSpecial" } }
      end
      return { { item.text }, { "  " .. item.ago, "SnacksPickerComment" } }
    end,
    confirm = function(picker, item)
      picker:close()
      if item and not item.current then
        vim.schedule(function()
          open_version(item.version)
        end)
      end
    end,
    actions = {
      docview_compare = with_version(function(v)
        M.diff(path, v)
      end),
      docview_restore = with_version(function(v)
        M.restore(path, v)
      end),
    },
    win = { input = { keys = keys }, list = { keys = keys } },
  })
end

return M
