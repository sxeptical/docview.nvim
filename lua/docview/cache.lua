-- Keeps the page cache and the edit backups from growing forever. Runs shortly after
-- startup (config.cache.auto_clean) or with :DocviewClearCache, a few entries per event
-- loop tick so the editor never waits on it.
--
-- Cache layout (stdpath("cache")/docview):
--   <path hash>-<version hash>/  one version of one document: page-NNNN-DPI.png (pages
--                                darkline rendered end in -dl.png), document.pdf (Office
--                                files), source (the document's path)
--   edit/<path hash>/            working files of an editing session
-- Earlier versions live in stdpath("data")/docview/backups/<path hash>/ (docview.history).
local M = {}

local uv = vim.uv
local sha256 = vim.fn.sha256
local sub = string.sub
local match = string.match
local DAY = 86400

function M.root()
  return vim.fn.stdpath("cache") .. "/docview"
end

local function config()
  return require("docview").config.cache
end

local function stat(path)
  return uv.fs_stat(path)
end

-- The next entry of a scandir handle, with the type vim.fs.dir would give ("unknown" when
-- the filesystem leaves it out and lstat can't tell).
local function next_entry(handle, dir)
  local name, kind = uv.fs_scandir_next(handle)
  if not name then
    return nil
  end
  if kind == nil then
    local st = uv.fs_lstat(dir .. "/" .. name)
    kind = st and st.type or "unknown"
  end
  return name, kind
end

local dir_size ---@type fun(dir: string, depth: integer): number

-- The total size of the files under `dir`, down to `depth` levels (as vim.fs.dir's depth).
function dir_size(dir, depth)
  local total = 0
  local handle = uv.fs_scandir(dir)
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
  local handle = uv.fs_scandir(dir)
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
    else
      local size = 0
      if depth > 0 and kind == "file" then
        local st = stat(full)
        size = st and st.size or 0
      end
      if uv.fs_unlink(full) then
        total = total + size
        removed = true
      end
    end
  end
  if uv.fs_rmdir(dir) then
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
  local key = path
    .. ":" .. st.size
    .. ":" .. st.mtime.sec
    .. ":" .. st.mtime.nsec
    .. ":" .. st.ctime.sec
    .. ":" .. st.ctime.nsec
    .. ":" .. (st.ino or 0)
  return (prefix or sub(sha256(path), 1, 12)) .. "-" .. sub(sha256(key), 1, 12)
end

-- Whether the folder called `name` holds the version of `path` that is on disk now, from
-- the stat `st` taken for it. Its name starts with the document's path hash, so a folder
-- for another document is stale without hashing a version.
local function is_current(path, name, st, prefix)
  if not st then
    return false
  end
  prefix = prefix or sub(sha256(path), 1, 12)
  if sub(name, 1, 12) ~= prefix then
    return false
  end
  local key = path
    .. ":" .. st.size
    .. ":" .. st.mtime.sec
    .. ":" .. st.mtime.nsec
    .. ":" .. st.ctime.sec
    .. ":" .. st.ctime.nsec
    .. ":" .. (st.ino or 0)
  return sub(name, 14) == sub(sha256(key), 1, 12)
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
  local pid = tonumber(match(dir, "/edit/%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%-(%d+)$"))
  if pid and pid ~= uv.os_getpid() then
    local alive, err = uv.kill(pid, 0)
    if alive ~= nil or err == "EPERM" then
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
---@type fun(report: docview.CleanReport?, err?: any)[]|nil
local waiting

--- Cleans up now. `on_done(report, err)` is called when finished (`report` is nil on error).
---@param on_done? fun(report: docview.CleanReport?, err?: any)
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
    if uv.fs_unlink(file) then
      report.freed = report.freed + (st and st.size or 0)
      report.files = report.files + 1
    end
  end

  local ticks = 0
  local function pause()
    ticks = ticks + 1
    if ticks % 64 == 0 then
      coroutine.yield()
    end
  end

  -- What a folder's files need, decided once their stats are in: zoomed-in renders and
  -- chunk files that are too old go, and what is left makes up the folder's size.
  local base, zoom_limit = require("docview").config.pages.dpi, cfg.zoom_age_days * DAY
  local function apply_files(r)
    local total, deleted, active = 0, false, in_use(r.dir)
    for _, f in ipairs(r.files) do
      if f.kind == "file" then
        if f.name == "source" and r.source_size then
          -- Its size came from reading it, which is how the folder was found current.
          total = total + r.source_size
        else
          local fst = f.stat
          local remove
          if not active and fst and now - fst.mtime.sec > DAY then
            -- Renders write chunk-*.png first and rename them, and darkline writes hidden
            -- .chunk-*.tmp files beside them; one left by a killed render (or a killed
            -- Neovim) is useless. No render takes a day, so none is running.
            remove = match(f.name, "^chunk%-.*%.png$") ~= nil or match(f.name, "^%.chunk%-.*%.tmp$") ~= nil
          end
          if not active and fst and not remove and now - fst.mtime.sec > zoom_limit then
            -- Only old files can be zoomed-in renders; fresh ones skip the name parsing.
            local dpi = match(f.name, "^page%-%d+%-(%d+)%-?%a*%.png$")
            remove = dpi and tonumber(dpi) ~= base
          end
          if remove then
            local full = f.path or (r.dir .. "/" .. f.name)
            if uv.fs_unlink(full) then
              report.freed = report.freed + fst.size
              report.files = report.files + 1
              deleted = true
            else
              -- Gone meanwhile (do not count it) or still there (it still counts).
              local again = uv.fs_lstat(full)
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
  local waiting_for_batch, scheduled, stopped = false, false, false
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

  local function fail(err)
    if stopped then
      return
    end
    stopped = true
    local pending = waiting
    waiting = nil
    local message = "docview: cache cleanup failed: " .. tostring(err)
    vim.schedule(function()
      vim.notify(message, vim.log.levels.WARN)
      for _, cb in ipairs(pending or {}) do
        cb(nil, err)
      end
    end)
  end

  -- Runs `start(item, done)` for each item, up to `concurrency` in flight at once, and
  -- resumes the walk once all their callbacks have run. A single bad item cannot leave it waiting.
  local function fetch(items, concurrency, start)
    local n = #items
    if n == 0 or stopped then
      return
    end
    local next_idx, in_flight = 1, 0
    local yielded, pumping = false, false
    local on_one_done

    local function pump()
      if pumping then
        return
      end
      pumping = true
      while in_flight < concurrency and next_idx <= n and not stopped do
        local idx = next_idx
        next_idx = idx + 1
        in_flight = in_flight + 1
        local ok, err = pcall(start, items[idx], on_one_done)
        if not ok then
          fail(err)
          in_flight = in_flight - 1
        end
      end
      pumping = false
      if in_flight == 0 and yielded then
        waiting_for_batch = false
        schedule_step()
      end
    end

    on_one_done = function()
      in_flight = in_flight - 1
      pump()
    end

    waiting_for_batch = true
    pump()
    if in_flight > 0 and not stopped then
      yielded = true
      coroutine.yield()
    else
      waiting_for_batch = false
    end
  end

  local function finish_read(r, data)
    if data then
      r.source = match(data, "^[^\n]*")
      r.source_size = #data
    end
  end

  local function run()
    local entries, folders, removals = {}, {}, {}
    local max_age = cfg.max_age_days * DAY
    local root_st = stat(root)
    if root_st and root_st.type == "directory" then
      local handle = uv.fs_scandir(root)
      while handle do
        local name, kind = next_entry(handle, root)
        if not name then
          break
        end
        local dir = root .. "/" .. name
        if kind ~= "directory" or in_use(dir) then
          -- leave files and folders being shown alone
        elseif name == "libreoffice-profile" or match(name, "^%x+$") then
          -- Left over from older versions of docview (the profile now lives in stdpath("data")).
          removals[#removals + 1] = dir
        elseif name == "edit" then
          local ehandle = uv.fs_scandir(dir)
          while ehandle do
            local esub = uv.fs_scandir_next(ehandle)
            if not esub then
              break
            end
            local work = dir .. "/" .. esub
            local st = stat(work)
            if not editing(work) and st and now - st.mtime.sec > DAY then
              remove_dir(work)
            end
          end
        elseif match(name, "^%x+%-%x+$") then
          local dst = stat(dir)
          local used = dst and dst.mtime.sec or -1
          if used < 0 or now - used > max_age then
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
    -- Source files are a single path (well under 4 KiB), so reading 4096 bytes directly
    -- avoids a separate fs_fstat syscall in the common case.
    fetch(folders, 64, function(r, done)
      uv.fs_open(r.dir .. "/source", "r", 438, function(_, fd)
        if not fd then
          return done()
        end
        uv.fs_read(fd, 4096, 0, function(_, data)
          if type(data) == "string" and #data == 4096 then
            uv.fs_fstat(fd, function(_, st)
              local size = st and st.size or 4096
              if size > 4096 then
                uv.fs_read(fd, size - 4096, 4096, function(_, rest)
                  uv.fs_close(fd, function()
                    local ok, err = pcall(finish_read, r, rest and (data .. rest) or data)
                    if not ok then
                      fail(err)
                    end
                    done()
                  end)
                end)
              else
                uv.fs_close(fd, function()
                  local ok, err = pcall(finish_read, r, data)
                  if not ok then
                    fail(err)
                  end
                  done()
                end)
              end
            end)
          else
            uv.fs_close(fd, function()
              local ok, err = pcall(finish_read, r, data)
              if not ok then
                fail(err)
              end
              done()
            end)
          end
        end)
      end)
    end)

    -- A folder whose source is a different document (or unreadable) is stale already;
    -- only the rest need their document's stat to compare the version hash.
    local stats = {}
    for _, r in ipairs(folders) do
      if not r.source then
        r.stale = true
      else
        r.prefix = sub(sha256(r.source), 1, 12)
        if sub(r.name, 1, 12) == r.prefix then
          stats[#stats + 1] = r
        else
          r.stale = true
        end
      end
    end

    fetch(stats, 64, function(r, done)
      uv.fs_stat(r.source, function(_, st)
        r.doc = st
        done()
      end)
    end)

    local listings = {}
    for _, r in ipairs(stats) do
      if is_current(r.source, r.name, r.doc, r.prefix) then
        listings[#listings + 1] = r
      else
        r.stale = true
      end
    end

    -- List what is still current and stat its files in one pipelined pass (no vim.fn calls).
    local function scan_dir(r, handle)
      local list, fn = {}, 0
      local dir = r.dir
      while handle do
        local name, kind = uv.fs_scandir_next(handle)
        if not name then
          break
        end
        if kind == nil then
          local lst = uv.fs_lstat(dir .. "/" .. name)
          kind = lst and lst.type or "unknown"
        end
        fn = fn + 1
        list[fn] = { name = name, kind = kind }
      end
      r.files = list
      return list
    end

    fetch(listings, 64, function(r, done)
      uv.fs_scandir(r.dir, function(_, handle)
        local ok, list = pcall(scan_dir, r, handle)
        if not ok then
          fail(list)
          return done()
        end
        local dir = r.dir
        local skip_source = r.source_size ~= nil
        local pending = 0
        for i = 1, #list do
          local f = list[i]
          if f.kind == "file" and not (skip_source and f.name == "source") then
            pending = pending + 1
          end
        end
        if pending == 0 then
          return done()
        end
        local left = pending
        for i = 1, #list do
          local f = list[i]
          if f.kind == "file" and not (skip_source and f.name == "source") then
            local path = dir .. "/" .. f.name
            f.path = path
            uv.fs_lstat(path, function(_, st)
              f.stat = st
              left = left - 1
              if left == 0 then
                done()
              end
            end)
          end
        end
      end)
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
          uv.fs_utime(r.dir, r.used, r.used)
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
    if total > limit then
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
    end

    -- Earlier versions: the newest few per document, and none older than the age limit.
    -- Each document has a folder (see docview.history); files directly in the backups
    -- folder are from before that, grouped by document name.
    local history = require("docview.history")
    local backups = history.root()
    local backup_max_age = cfg.backups_max_age_days * DAY
    local function trim(list, sorted)
      if not sorted then
        table.sort(list, function(a, b)
          return a.file > b.file -- the timestamp in the name sorts newest first
        end)
      end
      for i, b in ipairs(list) do
        -- Age from the name: a copied file may keep the original document's modification time.
        if i > cfg.backups_keep or now - (b.time or b.made) > backup_max_age then
          remove_file(b.file, stat(b.file))
        end
      end
    end
    local bst = stat(backups)
    if bst and bst.type == "directory" then
      local legacy = {}
      local bhandle = uv.fs_scandir(backups)
      while bhandle do
        local name, kind = next_entry(bhandle, backups)
        if not name then
          break
        end
        if kind == "directory" then
          local dir = backups .. "/" .. name
          trim(history.versions_in(dir), true)
          local left = false
          local dhandle = uv.fs_scandir(dir)
          while dhandle do
            local file = uv.fs_scandir_next(dhandle)
            if not file then
              break
            end
            if file ~= "source" then
              left = true
              break
            end
          end
          if not left then
            remove_tree(dir, 20)
          end
        elseif kind == "file" then
          local doc, ext = match(name, "^(.*)%-%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%.([^.]+)$")
          local made = doc and history.time_of(sub(name, #doc + 2))
          if made then
            local key = doc .. "." .. ext
            local group = legacy[key]
            if not group then
              group = {}
              legacy[key] = group
            end
            group[#group + 1] = { file = backups .. "/" .. name, made = made }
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
      if uv.fs_unlink(path) then
        report.freed = report.freed + (st and st.size or 0)
        report.files = report.files + 1
      end
    end
  end
  local rst = stat(root)
  if rst and rst.type == "directory" then
    local handle = uv.fs_scandir(root)
    while handle do
      local name, kind = next_entry(handle, root)
      if not name then
        break
      end
      local path = root .. "/" .. name
      if name == "edit" and kind == "directory" then
        local ehandle = uv.fs_scandir(path)
        while ehandle do
          local esub, subkind = next_entry(ehandle, path)
          if not esub then
            break
          end
          local work = path .. "/" .. esub
          if editing(work) then
            kept = kept + 1
          else
            remove(work, subkind)
          end
        end
        uv.fs_rmdir(path)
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
