local cache = require("docview.cache")
local pages = require("docview.pages")
local edit = require("docview.edit")

local function touch(file)
  vim.fn.mkdir(vim.fn.fnamemodify(file, ":h"), "p")
  vim.fn.writefile({ "x" }, file)
end

local function wait_for(fn)
  local result
  fn(function(...)
    result = { ... }
  end)
  vim.wait(5000, function()
    return result ~= nil
  end)
  return truthy(result, "timed out")
end

test("clear keeps the pages on screen and the files of edits in progress", function()
  local root = cache.root()
  vim.fn.delete(root, "rf")
  local shown, old = root .. "/aaaaaaaaaaaa-111111111111", root .. "/bbbbbbbbbbbb-222222222222"
  local editing, stale = root .. "/edit/cccc-1", root .. "/edit/dddd-2"
  for _, dir in ipairs({ shown, old, editing, stale }) do
    touch(dir .. "/file")
  end
  touch(root .. "/stray-file")
  pages.state[-1] = { dir = shown }
  edit.sessions[-1] = { dir = editing }
  local report, kept = unpack(wait_for(cache.clear))
  pages.state[-1], edit.sessions[-1] = nil, nil
  eq(2, kept)
  eq(1, vim.fn.isdirectory(shown))
  eq(1, vim.fn.isdirectory(editing))
  eq(0, vim.fn.isdirectory(old))
  eq(0, vim.fn.isdirectory(stale))
  eq(0, vim.fn.filereadable(root .. "/stray-file"))
  eq(2, report.documents)
  eq(1, report.files)
end)

-- Enough cached documents that a cleanup takes several event loop ticks.
local function fill_cache()
  vim.fn.delete(cache.root(), "rf")
  for i = 1, 40 do
    touch(("%s/%012x-%012x/source"):format(cache.root(), i, i))
  end
end

test("a cleanup started during another waits for it and reports the same", function()
  fill_cache()
  local first, second
  cache.prune(function(r)
    first = r
  end)
  cache.prune(function(r)
    second = r
  end)
  vim.wait(5000, function()
    return first ~= nil and second ~= nil
  end)
  truthy(first and second, "both callbacks run")
  eq(40, first.documents)
  eq(first, second)
end)

test("clear waits for a running cleanup", function()
  fill_cache()
  local order = {}
  cache.prune(function()
    order[#order + 1] = "prune"
  end)
  cache.clear(function()
    order[#order + 1] = "clear"
  end)
  vim.wait(5000, function()
    return #order == 2
  end)
  eq({ "prune", "clear" }, order)
end)

-- A cache folder for the current version of a real file, which a cleanup keeps, and more
-- versions in its history than a cleanup keeps.
local function current_doc()
  vim.fn.delete(cache.root(), "rf")
  local file = tempdir() .. "/doc.pdf"
  touch(file)
  local dir = cache.root() .. "/" .. cache.version_name(file, vim.uv.fs_stat(file))
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ file }, dir .. "/source")
  local history = require("docview.history")
  local versions = history.root() .. "/" .. vim.fn.sha256(file):sub(1, 12)
  vim.fn.mkdir(versions, "p")
  vim.fn.writefile({ file }, versions .. "/source")
  for i = 1, 25 do
    touch(versions .. "/" .. os.date("%Y%m%d-%H%M%S", os.time() - i * 60) .. ".pdf")
  end
  return dir, function()
    return #history.versions_in(versions)
  end
end

local function run_command(cmd)
  if vim.fn.exists(":DocviewClearCache") == 0 then
    -- Not loaded under -u NONE; and keep its cleanup after startup out of the other tests.
    require("docview").config.cache.auto_clean = false
    vim.cmd.runtime("plugin/docview.lua")
  end
  local notify, msg = vim.notify, nil
  vim.notify = function(m)
    msg = m
  end
  vim.cmd(cmd)
  vim.wait(5000, function()
    return msg ~= nil
  end)
  vim.notify = notify
  return truthy(msg, "timed out")
end

test(":DocviewClearCache cleans up and keeps current documents", function()
  local dir, versions = current_doc()
  run_command("DocviewClearCache")
  eq(1, vim.fn.isdirectory(dir))
  eq(require("docview").config.cache.backups_keep, versions())
end)

test(":DocviewClearCache! also deletes current documents", function()
  local dir, versions = current_doc()
  local msg = run_command("DocviewClearCache!")
  eq(0, vim.fn.isdirectory(dir))
  eq(require("docview").config.cache.backups_keep, versions())
  truthy(msg:find("cleared", 1, true), msg)
end)

test("prune keeps the newest versions of each document", function()
  local history = require("docview.history")
  local dir = history.root() .. "/abcdefabcdef"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "/some/doc.docx" }, dir .. "/source")
  local now = os.time()
  for i = 1, 25 do
    touch(dir .. "/" .. os.date("%Y%m%d-%H%M%S", now - i * 60) .. ".docx")
  end
  wait_for(cache.prune)
  eq(require("docview").config.cache.backups_keep, #history.versions_in(dir))
end)

-- A cache folder for `file` as pages.cache_dir() names it, with the file as its source.
local function doc_dir(file)
  local dir = cache.root() .. "/" .. cache.version_name(file, vim.uv.fs_stat(file))
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ file }, dir .. "/source")
  return dir
end

local function write_bytes(file, bytes)
  touch(file)
  local fd = assert(io.open(file, "wb"))
  fd:write(string.rep("x", bytes))
  fd:close()
  return bytes
end

test("prune reports exactly what it frees and deletes stale, aged and zoomed renders", function()
  vim.fn.delete(cache.root(), "rf")
  local cfg = require("docview").config.cache
  local base = require("docview").config.pages.dpi
  local now = os.time()
  local freed = 0
  local function document(name)
    local file = tempdir() .. "/" .. name
    touch(file)
    return file
  end

  -- A current document: its old zoomed-in render goes, the document stays.
  local current = doc_dir(document("current.pdf"))
  write_bytes(current .. "/page-0001-" .. base .. ".png", 100)
  local zoom = current .. "/page-0001-" .. (base * 2) .. ".png"
  write_bytes(zoom, 200)
  vim.uv.fs_utime(zoom, now - (cfg.zoom_age_days * 86400 + 60), now - (cfg.zoom_age_days * 86400 + 60))
  vim.uv.fs_utime(current, now - 3 * 86400, now - 3 * 86400)
  freed = freed + 200

  -- A document not opened for too long, and one that changed since it was cached.
  local aged = doc_dir(document("aged.pdf"))
  write_bytes(aged .. "/page-0001-" .. base .. ".png", 300)
  vim.uv.fs_utime(aged, now - (cfg.max_age_days * 86400 + 60), now - (cfg.max_age_days * 86400 + 60))
  local changed = doc_dir(document("changed.pdf"))
  write_bytes(changed .. "/page-0001-" .. base .. ".png", 400)
  vim.fn.writefile({ "changed" }, vim.fn.readfile(changed .. "/source")[1])

  for _, dir in ipairs({ aged, changed }) do
    for name, kind in vim.fs.dir(dir) do
      if kind == "file" then
        freed = freed + vim.uv.fs_stat(dir .. "/" .. name).size
      end
    end
  end

  local report = (wait_for(cache.prune))[1]
  eq(1, vim.fn.isdirectory(current))
  eq(0, vim.fn.filereadable(zoom))
  eq(0, vim.fn.isdirectory(aged))
  eq(0, vim.fn.isdirectory(changed))
  -- Deleting the zoomed-in render must not make the document look just used.
  eq(now - 3 * 86400, vim.uv.fs_stat(current).mtime.sec)
  eq(2, report.documents)
  eq(1, report.files)
  eq(freed, report.freed)
end)

test("prune deletes chunk files left by a killed render after a day", function()
  vim.fn.delete(cache.root(), "rf")
  local file = tempdir() .. "/chunks.pdf"
  touch(file)
  local dir = doc_dir(file)
  local old, fresh = dir .. "/chunk-180-1-1-1-1.png", dir .. "/chunk-180-1-1-1-2.png"
  write_bytes(old, 100)
  write_bytes(fresh, 100)
  local now = os.time()
  vim.uv.fs_utime(old, now - 2 * 86400, now - 2 * 86400)
  local report = (wait_for(cache.prune))[1]
  eq(0, vim.fn.filereadable(old))
  eq(1, vim.fn.filereadable(fresh))
  eq(1, report.files)
end)

test("prune deletes the least recently used documents above the size limit", function()
  vim.fn.delete(cache.root(), "rf")
  local cfg = require("docview").config.cache
  local old_limit, now = cfg.max_size_mb, os.time()
  local dirs = {}
  for i = 1, 3 do
    local file = tempdir() .. "/doc" .. i .. ".pdf"
    touch(file)
    local dir = doc_dir(file)
    write_bytes(dir .. "/page-0001-" .. require("docview").config.pages.dpi .. ".png", 1000)
    vim.uv.fs_utime(dir, now - (4 - i) * 60, now - (4 - i) * 60)
    dirs[i] = dir
  end
  cfg.max_size_mb = 2500 / 1024 / 1024
  local ok, result = pcall(wait_for, cache.prune)
  cfg.max_size_mb = old_limit
  assert(ok, result)
  local report = result[1]
  eq(0, vim.fn.isdirectory(dirs[1]))
  eq(1, vim.fn.isdirectory(dirs[2]))
  eq(1, vim.fn.isdirectory(dirs[3]))
  eq(1, report.documents)
end)

test("prune finishes once on an empty or missing cache", function()
  vim.fn.delete(cache.root(), "rf")
  local calls, report = 0, nil
  cache.prune(function(r)
    calls, report = calls + 1, r
  end)
  vim.wait(5000, function()
    return calls > 0
  end)
  vim.wait(50)
  eq(1, calls)
  eq({ freed = 0, documents = 0, files = 0 }, report)
  vim.fn.mkdir(cache.root(), "p")
  calls, report = 0, nil
  cache.prune(function(r)
    calls, report = calls + 1, r
  end)
  vim.wait(5000, function()
    return calls > 0
  end)
  vim.wait(50)
  eq(1, calls)
  eq(0, report.documents)
end)

test("prune leaves a folder that is being shown alone", function()
  vim.fn.delete(cache.root(), "rf")
  local file = tempdir() .. "/shown.pdf"
  touch(file)
  local dir = doc_dir(file)
  local now = os.time()
  vim.uv.fs_utime(dir, now - 40 * 86400, now - 40 * 86400) -- older than max_age_days
  pages.state[-1] = { dir = dir }
  local ok, result = pcall(wait_for, cache.prune)
  pages.state[-1] = nil
  assert(ok, result)
  eq(1, vim.fn.isdirectory(dir))
  eq(0, result[1].documents)
end)

test("prune finishes when a folder's files can't be read", function()
  vim.fn.delete(cache.root(), "rf")
  local file = tempdir() .. "/unreadable.pdf"
  touch(file)
  local dir = doc_dir(file)
  write_bytes(dir .. "/page-0001-" .. require("docview").config.pages.dpi .. ".png", 50)
  local calls, real = 0, vim.uv.fs_lstat
  vim.uv.fs_lstat = function(_, cb)
    if cb then
      return cb("EACCES: permission denied", nil)
    end
    return nil
  end
  local ok, result = pcall(function()
    cache.prune(function()
      calls = calls + 1
    end)
    vim.wait(5000, function()
      return calls > 0
    end)
  end)
  vim.uv.fs_lstat = real
  assert(ok, result)
  vim.wait(50)
  eq(1, calls)
  eq(1, vim.fn.isdirectory(dir))
end)

-- Starts a prune on a folder and hands back what it asked the disk for, so a test can
-- make something happen while those requests are in flight.
local function stalled_prune(name, stub)
  local file = tempdir() .. "/" .. name .. ".pdf"
  touch(file)
  local dir = doc_dir(file)
  local real, pending = vim.uv[stub], {}
  vim.uv[stub] = function(a, b, c, cb)
    pending[#pending + 1] = { a, b, c, cb }
  end
  local calls, report
  cache.prune(function(r)
    calls, report = (calls or 0) + 1, r
  end)
  return {
    dir = dir,
    pending = pending,
    real = real,
    release = function()
      for _, p in ipairs(pending) do
        real(p[1], p[2], p[3], p[4])
      end
    end,
    wait = function()
      local ok, err = pcall(vim.wait, 5000, function()
        return calls ~= nil
      end)
      vim.uv[stub] = real
      assert(ok, err)
      return calls, report
    end,
  }
end

test("a cleanup that fails is reported and does not block later ones", function()
  local module = package.loaded["docview.cache"]
  package.loaded["docview.cache"] = nil
  local fresh = require("docview.cache")
  local ok, err = pcall(function()
    vim.fn.delete(fresh.root(), "rf")
    local file = tempdir() .. "/boom.pdf"
    touch(file)
    local dir = fresh.root() .. "/" .. fresh.version_name(file, vim.uv.fs_stat(file))
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ file }, dir .. "/source")
    local real_read, calls = vim.uv.fs_read, 0
    vim.uv.fs_read = function(_, _, _, cb)
      cb(nil, {}) -- a value that makes the callback body throw
    end
    local seen = notifications(function()
      fresh.prune(function()
        calls = calls + 1
      end)
      vim.wait(300)
    end)
    vim.uv.fs_read = real_read
    eq(0, calls, "the failed cleanup does not claim to be done")
    truthy(#seen > 0, "the failure is reported")
    truthy(seen[1].msg:find("cache cleanup failed", 1, true), seen[1].msg)
    calls = 0
    fresh.prune(function()
      calls = calls + 1
    end)
    vim.wait(5000, function()
      return calls > 0
    end)
    eq(1, calls, "a later cleanup still runs")
  end)
  package.loaded["docview.cache"] = module
  assert(ok, err)
end)

test("a folder that starts being shown mid-prune still counts toward the limit", function()
  vim.fn.delete(cache.root(), "rf")
  local cfg = require("docview").config.cache
  local old_limit, now = cfg.max_size_mb, os.time()
  local function folder(name, bytes, age)
    local file = tempdir() .. "/" .. name .. ".pdf"
    touch(file)
    local dir = doc_dir(file)
    write_bytes(dir .. "/page-0001-" .. require("docview").config.pages.dpi .. ".png", bytes)
    vim.uv.fs_utime(dir, now - age, now - age)
    return dir
  end
  local a, b = folder("a", 1000, 120), folder("b", 100, 60)
  cfg.max_size_mb = 500 / 1024 / 1024
  local run = stalled_prune("shown", "fs_read")
  local ok, err = pcall(function()
    local ready = vim.wait(5000, function()
      return #run.pending >= 3
    end)
    truthy(ready, "the batch is in flight")
    pages.state[-1] = { dir = a } -- starts being shown while the prune reads
    run.release()
  end)
  local calls, report
  if ok then
    calls, report = run.wait()
  end
  vim.uv.fs_read = run.real
  pages.state[-1] = nil
  cfg.max_size_mb = old_limit
  assert(ok, err)
  eq(1, calls)
  truthy(report, "a report")
  eq(1, vim.fn.isdirectory(a), "the folder being shown is kept")
  eq(0, vim.fn.isdirectory(b), "its size still pushed the cache over the limit")
end)

test("a folder removed while pruning is not reported as removed", function()
  vim.fn.delete(cache.root(), "rf")
  local run = stalled_prune("gone", "fs_open")
  local ok, err = pcall(function()
    local ready = vim.wait(5000, function()
      return #run.pending > 0
    end)
    truthy(ready, "the batch is in flight")
    vim.fn.delete(run.dir, "rf") -- someone else removes it meanwhile
    run.release()
  end)
  local calls, report
  if ok then
    calls, report = run.wait()
  end
  vim.uv.fs_open = run.real
  assert(ok, err)
  eq(1, calls)
  truthy(report, "a report")
  eq(0, report.documents)
  eq(0, report.freed)
end)
