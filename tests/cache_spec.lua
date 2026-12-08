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

test(":DocviewClearCache and :DocviewClearCache! handle prune failures", function()
  if vim.fn.exists(":DocviewClearCache") == 0 then
    require("docview").config.cache.auto_clean = false
    vim.cmd.runtime("plugin/docview.lua")
  end
  local history = require("docview.history")
  local old_root = history.root
  local notify = vim.notify

  local ok, err = pcall(function()
    vim.fn.delete(cache.root(), "rf")
    local file = tempdir() .. "/doc.pdf"
    touch(file)
    local dir = cache.root() .. "/" .. cache.version_name(file, vim.uv.fs_stat(file))
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ file }, dir .. "/source")
    history.root = function()
      error("simulated prune failure")
    end

    -- Without !: reports the prune failure without erroring on nil report.
    local messages = {}
    vim.notify = function(m)
      messages[#messages + 1] = m
    end
    vim.cmd("DocviewClearCache")
    vim.wait(5000, function()
      return #messages >= 1
    end)
    -- Give any subsequent scheduled callback a turn to run (and fail if broken).
    vim.wait(50, function() return false end)
    eq(1, #messages)
    truthy(messages[1]:find("cache cleanup failed", 1, true), messages[1])
    eq(1, vim.fn.isdirectory(dir))

    -- With !: reports the prune failure and still clears the cache.
    messages = {}
    vim.cmd("DocviewClearCache!")
    vim.wait(5000, function()
      return #messages >= 2
    end)
    eq(2, #messages)
    truthy(messages[1]:find("cache cleanup failed", 1, true), messages[1])
    truthy(messages[2]:find("cleared", 1, true), messages[2])
    eq(0, vim.fn.isdirectory(dir))
  end)

  history.root = old_root
  vim.notify = notify
  if not ok then
    error(err, 0)
  end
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

