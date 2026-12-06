-- Keeps the page cache and the edit backups from growing forever. Runs shortly after
-- startup (config.cache.auto_clean) or with :DocviewClearCache, a few entries per event
-- loop tick so the editor never waits on it.
--
-- Cache layout (stdpath("cache")/docview):
--   <path hash>-<version hash>/  one version of one document: page-NNNN-DPI.png,
--                                document.pdf (Office files), source (the document's path)
--   edit/<path hash>/            working files of an editing session
-- Earlier versions live in stdpath("data")/docview/backups/<path hash>/ (docview.history).
local M = {}

local DAY = 86400

function M.root()
  return vim.fn.stdpath("cache") .. "/docview"
end

local function config()
  return require("docview").config.cache
end

local function stat(path)
  return vim.uv.fs_stat(path)
end

-- The next entry of a scandir handle, with the type vim.fs.dir would give ("unknown" when
-- the filesystem leaves it out and lstat can't tell).
local function next_entry(handle, dir)
  local name, kind = vim.uv.fs_scandir_next(handle)
  if not name then
    return nil
  end
  if kind == nil then
    local st = vim.uv.fs_lstat(dir .. "/" .. name)
    kind = st and st.type or "unknown"
  end
  return name, kind
end

local dir_size ---@type fun(dir: string, depth: integer): number

-- The total size of the files under `dir`, down to `depth` levels (as vim.fs.dir's depth).
function dir_size(dir, depth)
  local total = 0
  local handle = vim.uv.fs_scandir(dir)
  while handle do
    local name, kind = next_entry(handle, dir)
    if not name then
      break
    end
    if kind == "file" then
      local st = stat(dir .. "/" .. name)
      total = total + (st and st.size or 0)
    elseif kind == "directory" and depth > 1 then
      total = total + dir_size(dir .. "/" .. name, depth - 1)
    end
  end
  return total
end

local remove_tree ---@type fun(dir: string, depth: integer): number, boolean

-- Deletes a folder and everything in it, returning the size of the files it removed (to
-- `depth` levels, as dir_size counts them) and whether it removed anything at all: a
-- folder that someone else deleted meanwhile must not be reported as freed.
function remove_tree(dir, depth)
  local total, removed = 0, false
  local handle = vim.uv.fs_scandir(dir)
  while handle do
    local name, kind = next_entry(handle, dir)
    if not name then
      break
    end
    local full = dir .. "/" .. name
    if kind == "directory" then
      local sub_total, sub_removed = remove_tree(full, depth > 1 and depth - 1 or 0)
      total = total + sub_total
      removed = removed or sub_removed
      if vim.uv.fs_rmdir(full) then
        removed = true
      end
    else
      local size = 0
      if depth > 0 and kind == "file" then
        local st = stat(full)
        size = st and st.size or 0
      end
      if vim.uv.fs_unlink(full) then
        total = total + size
        removed = true
      end
    end
  end
  if vim.uv.fs_rmdir(dir) then
    removed = true
  end
  return total, removed
end

--- The folder name of one version of `path`, from its stat `st`: "<path hash>-<version
--- hash>". The version hash covers the ctime and inode as well, so a write that keeps the
--- document's size and whole-second modification time still gets a new folder.
---@param path string
---@param st table
---@param prefix? string the first 12 hex of sha256(path), when it is already known
---@return string
function M.version_name(path, st, prefix)
  local key = table.concat(
    { path, st.size, st.mtime.sec, st.mtime.nsec, st.ctime.sec, st.ctime.nsec, st.ino or 0 },
    ":"
  )
  return (prefix or vim.fn.sha256(path):sub(1, 12)) .. "-" .. vim.fn.sha256(key):sub(1, 12)
end

-- Whether the folder called `name` holds the version of `path` that is on disk now, from
-- the stat `st` taken for it. Its name starts with the document's path hash, so a folder
-- for another document is stale without hashing a version.
local function is_current(path, name, st, prefix)
  prefix = prefix or vim.fn.sha256(path):sub(1, 12)
  return name:sub(1, 12) == prefix and st ~= nil and M.version_name(path, st, prefix) == name
end

local function in_use(dir)
  return package.loaded["docview.pages"] ~= nil and require("docview.pages").in_use(dir)
end

local function editing(dir)
  for _, s in pairs(package.loaded["docview.edit"] and require("docview.edit").sessions or {}) do
    if s.dir == dir then
      return true
    end
  end
  return false
end

---@class docview.CleanReport
---@field freed number bytes
---@field documents number cache folders removed
---@field files number single files removed (zoom renders, backups)

-- While a cleanup runs, the callbacks waiting for it to finish (a second one started meanwhile,
-- like :DocviewClearCache right after startup, waits for the first instead of racing it).
---@type fun(report: docview.CleanReport)[]|nil
local waiting

--- Cleans up now. `on_done(report)` is called when finished.
---@param on_done? fun(report: docview.CleanReport)
function M.prune(on_done)
  if waiting then
    waiting[#waiting + 1] = on_done
    return
  end
  waiting = { on_done }
  local cfg, now = config(), os.time()
  local report = { freed = 0, documents = 0, files = 0 }
  local root = M.root()

  local function remove_dir(dir)
    local freed, removed = remove_tree(dir, 20)
    report.freed = report.freed + freed
    if removed then
      report.documents = report.documents + 1
    end
  end
  local function remove_file(file, st)
    if vim.uv.fs_unlink(file) then
      report.freed = report.freed + (st and st.size or 0)
      report.files = report.files + 1
    end
  end

  local ticks = 0
  local function pause()
    ticks = ticks + 1
    if ticks % 10 == 0 then
      coroutine.yield()
    end
  end

  -- What a folder's files need, decided once their stats are in: zoomed-in renders and
  -- chunk files that are too old go, and what is left makes up the folder's size.
  local base, zoom_limit = require("docview").config.pages.dpi, cfg.zoom_age_days * DAY
  local function apply_files(r)
    local total, deleted = 0, false
    for _, f in ipairs(r.files) do
      if f.kind == "file" then
        if f.name == "source" and r.source_size then
          -- Its size came from reading it, which is how the folder was found current.
          total = total + r.source_size
        else
          local fst = f.stat
          local remove
          if fst and now - fst.mtime.sec > DAY then
            -- Renders write chunk-*.png first and rename them; one left by a killed render
            -- (or a killed Neovim) is useless. No render takes a day, so none is running.
            remove = f.name:match("^chunk%-.*%.png$") ~= nil
          end
          if fst and not remove and now - fst.mtime.sec > zoom_limit then
            -- Only old files can be zoomed-in renders; fresh ones skip the name parsing.
            local dpi = f.name:match("^page%-%d+%-(%d+)%.png$")
            remove = dpi and tonumber(dpi) ~= base
          end
          if remove then
            local full = r.dir .. "/" .. f.name
            if vim.uv.fs_unlink(full) then
              report.freed = report.freed + fst.size
              report.files = report.files + 1
              deleted = true
            else
              -- Gone meanwhile (do not count it) or still there (it still counts).
              local again = vim.uv.fs_lstat(full)
              total = total + (again and again.size or 0)
            end
          else
            total = total + (fst and fst.size or 0)
          end
        end
      elseif f.kind == "directory" then
        total = total + dir_size(r.dir .. "/" .. f.name, 19)
      end
    end
    return total, deleted
  end

  -- While a batch of filesystem requests is out, the walk waits for their callbacks
  -- instead of blocking the editor on each one. Only one step is ever queued.
  local batch_left, waiting_for_batch, scheduled, stopped = 0, false, false, false
  local step -- set once the coroutine exists

  local function schedule_step()
    if scheduled or stopped then
      return
    end
    scheduled = true
    vim.schedule(function()
      scheduled = false
      step()
    end)
  end

  local function finish_batch()
    batch_left = batch_left - 1
    if batch_left > 0 then
      return
    end
    waiting_for_batch = false
    schedule_step()
  end

  local function fail(err)
    if stopped then
      return
    end
    stopped = true
    waiting = nil
    local message = "docview: cache cleanup failed: " .. tostring(err)
    vim.schedule(function()
      vim.notify(message, vim.log.levels.WARN)
    end)
  end

  -- A filesystem callback's body and its way out. An error in the body fails the cleanup
  -- and finishes this item, so one bad callback can never leave the batch, or `waiting`,
  -- stuck. The body calls `finish()` when its chain is done.
  local function guarded(done)
    local finished = false
    local function finish()
      if not finished then
        finished = true
        done()
      end
    end
    local function safe(fn)
      return function(...)
        local ok, err = pcall(fn, ...)
        if not ok then
          fail(err)
          finish()
        end
      end
    end
    return safe, finish
  end

  -- Runs `start(item, done)` for each item, `concurrency` at a time, and resumes the walk
  -- only when all their callbacks have run. A single bad item cannot leave it waiting.
  local function fetch(items, concurrency, start)
    local first = 1
    while first <= #items and not stopped do
      local last = math.min(first + concurrency - 1, #items)
      batch_left = last - first + 1
      waiting_for_batch = true
      for i = first, last do
        local finished = false
        local function done()
          if not finished then
            finished = true
            finish_batch()
          end
        end
        local ok, err = pcall(start, items[i], done)
        if not ok then
          fail(err)
          done()
        end
      end
      coroutine.yield()
      first = last + 1
    end
  end

  local function run()
    local entries, folders, removals = {}, {}, {}
    local root_st = stat(root)
    if root_st and root_st.type == "directory" then
      local handle = vim.uv.fs_scandir(root)
      while handle do
        local name, kind = next_entry(handle, root)
        if not name then
          break
        end
        local dir = root .. "/" .. name
        if kind ~= "directory" or in_use(dir) then
          -- leave files and folders being shown alone
        elseif name == "libreoffice-profile" or name:match("^%x+$") then
          -- Left over from older versions of docview (the profile now lives in stdpath("data")).
          removals[#removals + 1] = dir
        elseif name == "edit" then
          for sub in vim.fs.dir(dir) do
            local work = dir .. "/" .. sub
            local st = stat(work)
            if not editing(work) and st and now - st.mtime.sec > DAY then
              remove_dir(work)
            end
          end
        elseif name:match("^%x+%-%x+$") then
          local used = vim.fn.getftime(dir)
          if used < 0 or now - used > cfg.max_age_days * DAY then
            -- Gone, or too old to be shown again, whatever the document says.
            removals[#removals + 1] = dir
          else
            folders[#folders + 1] = { dir = dir, name = name, used = used }
          end
        end
        pause()
      end
    end

    -- Read each folder's source: it names the document and gives the file's own size.
    fetch(folders, 16, function(r, done)
      local safe, finish = guarded(done)
      vim.uv.fs_open(r.dir .. "/source", "r", 438, safe(function(_, fd)
        if not fd then
          return finish()
        end
        vim.uv.fs_fstat(fd, safe(function(_, st)
          local size = st and st.size or 0
          vim.uv.fs_read(fd, size, 0, safe(function(_, data)
            vim.uv.fs_close(fd, safe(function()
              if data then
                r.source = data:match("^[^\n]*")
                r.source_size = size
              end
              finish()
            end))
          end))
        end))
      end))
    end)

    -- A folder whose source is a different document (or unreadable) is stale already;
    -- only the rest need their document's stat to compare the version hash.
    local stats = {}
    for _, r in ipairs(folders) do
      if not r.source then
        r.stale = true
      else
        r.prefix = vim.fn.sha256(r.source):sub(1, 12)
        if r.name:sub(1, 12) == r.prefix then
          stats[#stats + 1] = r
        else
          r.stale = true
        end
      end
    end

    fetch(stats, 32, function(r, done)
      local safe, finish = guarded(done)
      vim.uv.fs_stat(r.source, safe(function(_, st)
        r.doc = st
        finish()
      end))
    end)

    local listings = {}
    for _, r in ipairs(stats) do
      if is_current(r.source, r.name, r.doc, r.prefix) then
        listings[#listings + 1] = r
      else
        r.stale = true
      end
    end

    -- List what is still current, then stat its files (their sizes and times).
    fetch(listings, 16, function(r, done)
      local safe, finish = guarded(done)
      vim.uv.fs_scandir(r.dir, safe(function(_, handle)
        r.files = {}
        while handle do
          local name, kind = vim.uv.fs_scandir_next(handle)
          if not name then
            break
          end
          if kind == nil then
            local lst = vim.uv.fs_lstat(r.dir .. "/" .. name)
            kind = lst and lst.type or "unknown"
          end
          r.files[#r.files + 1] = { name = name, kind = kind }
        end
        finish()
      end))
    end)

    local files = {}
    for _, r in ipairs(listings) do
      for _, f in ipairs(r.files) do
        if f.kind == "file" and not (f.name == "source" and r.source_size) then
          files[#files + 1] = { r = r, f = f }
        end
      end
    end
    fetch(files, 32, function(item, done)
      local safe, finish = guarded(done)
      vim.uv.fs_lstat(item.r.dir .. "/" .. item.f.name, safe(function(_, st)
        item.f.stat = st
        finish()
      end))
    end)

    -- Decide and delete: everything that is gone, stale or too old goes first, then the
    -- folders whose files were listed, in the order they were found.
    for _, dir in ipairs(removals) do
      if not in_use(dir) then
        remove_dir(dir)
      end
      pause()
    end
    for _, r in ipairs(folders) do
      if r.stale or not r.files then
        if not in_use(r.dir) then
          remove_dir(r.dir)
        end
      else
        -- A folder that started being shown meanwhile still counts toward the size
        -- limit (as it did before): the least-recently-used pass below never deletes it.
        local size, deleted = apply_files(r)
        if deleted then
          -- Deleting files touches the folder; put back the time it was last used.
          vim.uv.fs_utime(r.dir, r.used, r.used)
        end
        entries[#entries + 1] = { dir = r.dir, used = r.used, size = size }
      end
      pause()
    end

    -- Over the size limit: least recently used documents go first.
    local total, limit = 0, cfg.max_size_mb * 1024 * 1024
    for _, e in ipairs(entries) do
      total = total + e.size
    end
    table.sort(entries, function(a, b)
      return a.used < b.used
    end)
    for _, e in ipairs(entries) do
      if total <= limit then
        break
      end
      if not in_use(e.dir) then
        total = total - e.size
        remove_dir(e.dir)
      end
    end

    -- Earlier versions: the newest few per document, and none older than the age limit.
    -- Each document has a folder (see docview.history); files directly in the backups
    -- folder are from before that, grouped by document name.
    local history = require("docview.history")
    local backups = history.root()
    local function trim(list, sorted)
      if not sorted then
        table.sort(list, function(a, b)
          return a.file > b.file -- the timestamp in the name sorts newest first
        end)
      end
      for i, b in ipairs(list) do
        -- Age from the name: a copied file may keep the original document's modification time.
        if i > cfg.backups_keep or now - b.made > cfg.backups_max_age_days * DAY then
          remove_file(b.file, stat(b.file))
        end
      end
    end
    if vim.fn.isdirectory(backups) == 1 then
      local legacy = {}
      for name, kind in vim.fs.dir(backups) do
        if kind == "directory" then
          local dir = backups .. "/" .. name
          trim(vim.tbl_map(function(v)
            return { file = v.file, made = v.time }
          end, history.versions_in(dir)), true)
          local left = false
          for file in vim.fs.dir(dir) do
            left = left or file ~= "source"
          end
          if not left then
            vim.fn.delete(dir, "rf")
          end
        elseif kind == "file" then
          local doc, ext = name:match("^(.*)%-%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%.([^.]+)$")
          local made = doc and history.time_of(name:sub(#doc + 2))
          if made then
            local key = doc .. "." .. ext
            legacy[key] = legacy[key] or {}
            table.insert(legacy[key], { file = backups .. "/" .. name, made = made })
          end
        end
        pause()
      end
      for _, list in pairs(legacy) do
        trim(list)
      end
    end
  end

  local co = coroutine.create(run)
  step = function()
    if stopped then
      return
    end
    local ok, err = coroutine.resume(co)
    if not ok then
      fail(err)
      return
    end
    if coroutine.status(co) == "dead" then
      local callbacks = waiting or {}
      waiting = nil
      for _, cb in ipairs(callbacks) do
        cb(report)
      end
    elseif not waiting_for_batch then
      schedule_step()
    end
  end
  step()
end

--- Deletes the whole cache except what is in use: the pages on screen and the working
--- files of documents being edited. Waits for a cleanup that is running. Calls
--- `on_done(report, kept)` with the number of folders kept.
---@param on_done? fun(report: docview.CleanReport, kept: number)
function M.clear(on_done)
  if waiting then
    waiting[#waiting + 1] = function()
      M.clear(on_done)
    end
    return
  end
  local root = M.root()
  local report, kept = { freed = 0, documents = 0, files = 0 }, 0
  local function remove(path, kind)
    if kind == "directory" then
      local freed, removed = remove_tree(path, 20)
      report.freed = report.freed + freed
      if removed then
        report.documents = report.documents + 1
      end
    else
      local st = stat(path)
      if vim.uv.fs_unlink(path) then
        report.freed = report.freed + (st and st.size or 0)
        report.files = report.files + 1
      end
    end
  end
  if vim.fn.isdirectory(root) == 1 then
    for name, kind in vim.fs.dir(root) do
      local path = root .. "/" .. name
      if name == "edit" and kind == "directory" then
        for sub, subkind in vim.fs.dir(path) do
          local work = path .. "/" .. sub
          if editing(work) then
            kept = kept + 1
          else
            remove(work, subkind)
          end
        end
        if not next(vim.fn.readdir(path)) then
          vim.fn.delete(path, "d")
        end
      elseif in_use(path) then
        kept = kept + 1
      else
        remove(path, kind)
      end
    end
  end
  if on_done then
    on_done(report, kept)
  end
end

function M.describe(report)
  local parts = { ("freed %.1f MB"):format(report.freed / 1024 / 1024) }
  if report.documents > 0 then
    parts[#parts + 1] = ("%d cached document%s"):format(report.documents, report.documents == 1 and "" or "s")
  end
  if report.files > 0 then
    parts[#parts + 1] = ("%d file%s"):format(report.files, report.files == 1 and "" or "s")
  end
  return table.concat(parts, ", ")
end

return M
