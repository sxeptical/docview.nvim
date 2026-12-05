local docview = require("docview")

-- The picker preview hook must be installed whether snacks.nvim was loaded before docview
-- or after it, without docview scanning 'runtimepath' for it at startup.

test("hooks the picker previewer when snacks was loaded before docview", function()
  local loaded = package.loaded["snacks.picker.preview"]
  local preview = { file = function() return "default" end }
  package.loaded["snacks.picker.preview"] = preview
  package.loaded["docview.preview"] = nil
  local ok, err = pcall(function()
    docview.register()
    eq(true, preview._docview)
    eq("function", type(preview.file))
    eq("default", preview.file({}))
  end)
  package.loaded["snacks.picker.preview"] = loaded
  if not ok then
    error(err, 0)
  end
end)

test("hooks the picker previewer when snacks is loaded after docview", function()
  local loaded, preloaded = package.loaded["snacks.picker.preview"], package.preload["snacks.picker.preview"]
  package.loaded["snacks.picker.preview"] = nil
  package.loaded["docview.preview"] = nil
  local preview = { file = function() return "default" end }
  local ok, err = pcall(function()
    docview.register()
    package.preload["snacks.picker.preview"] = function()
      return preview
    end
    eq(preview, require("snacks.picker.preview"))
    eq(true, preview._docview)
    eq("default", preview.file({}))
  end)
  package.preload["snacks.picker.preview"] = preloaded
  package.loaded["snacks.picker.preview"] = loaded
  if not ok then
    error(err, 0)
  end
end)

test("a same-size, same-mtime rewrite is previewed with its new text", function()
  local dir = tempdir()
  local file = dir .. "/doc.docx"
  local function write(text)
    local fd = assert(io.open(file, "wb"))
    fd:write(text)
    fd:close()
  end
  local when = 1700000000
  write("AAAA\n")
  vim.uv.fs_utime(file, when, when)

  local old_snacks, old_convert, old_picker = package.loaded["snacks"], docview.convert_async, docview.config.picker
  package.loaded["snacks"] = {
    picker = { util = { path = function() return file end } },
    image = { supports = function() return false end, config = { enabled = false } },
  }
  docview.config.picker = { enabled = true, pages = false }
  docview.convert_async = function(path, _, cb)
    local fd = assert(io.open(path, "rb"))
    local text = fd:read("*a")
    fd:close()
    cb(text, { name = "stub", ft = "text" })
  end
  local shown
  local ctx = { item = { preview_title = "doc" } }
  ctx.preview = {
    item = ctx.item,
    win = { valid = function() return true end, win = vim.api.nvim_get_current_win() },
    reset = function() end,
    set_title = function() end,
    set_lines = function(_, lines)
      shown = lines
    end,
    highlight = function() end,
  }
  local preview = require("docview.preview")
  local before = vim.uv.fs_stat(file)
  local ok, err = pcall(function()
    eq(true, preview.file(ctx))
    eq({ "AAAA" }, shown)
    -- Same size and (put back) mtime; only ctime and the inode version differ.
    write("BBBB\n")
    vim.uv.fs_utime(file, when, when)
    local after = vim.uv.fs_stat(file)
    eq(before.size, after.size)
    eq(before.mtime.sec, after.mtime.sec)
    eq(before.mtime.nsec, after.mtime.nsec)
    preview.file(ctx)
    eq({ "BBBB" }, shown)
  end)
  docview.convert_async, docview.config.picker = old_convert, old_picker
  package.loaded["snacks"] = old_snacks
  if not ok then
    error(err, 0)
  end
end)

local target = "snacks.picker.preview"

local function searchers()
  return package.searchers or package.loaders
end

test("an error from another searcher is not swallowed", function()
  local list, loaded, preloaded = searchers(), package.loaded[target], package.preload[target]
  package.loaded[target] = nil
  package.preload[target] = function()
    return { file = function() end }
  end
  local boom = function(name)
    if name == target then
      error("searcher exploded")
    end
  end
  local ok, err = pcall(function()
    docview.register()
    table.insert(list, 2, boom)
    local loaded_ok, load_err = pcall(require, target)
    eq(false, loaded_ok)
    truthy(tostring(load_err):find("searcher exploded", 1, true), tostring(load_err))
  end)
  for i = #list, 1, -1 do
    if list[i] == boom then
      table.remove(list, i)
    end
  end
  -- A successful load is needed to let the watcher remove itself.
  pcall(require, target)
  package.preload[target], package.loaded[target] = preloaded, loaded
  if not ok then
    error(err, 0)
  end
end)

local function marks()
  return debug.getregistry().docview_preview_watchers or {}
end

local function watcher_count()
  local n, mark = 0, marks()
  for _, candidate in ipairs(searchers()) do
    if mark[candidate] then
      n = n + 1
    end
  end
  return n
end

-- Loads the picker previewer from a stub, which lets any watcher hook it and remove
-- itself, then puts the registry back as it was.
local function hook_with_stub()
  local loaded, preloaded = package.loaded[target], package.preload[target]
  local stub = { file = function() end }
  package.loaded[target] = nil
  package.preload[target] = function()
    return stub
  end
  local ok, err = pcall(require, target)
  package.preload[target], package.loaded[target] = preloaded, loaded
  if not ok then
    error(err, 0)
  end
  return stub
end

test("the preview watcher removes itself after the picker loads", function()
  hook_with_stub()
  eq(0, watcher_count())
  docview.register()
  eq(1, watcher_count())
  local with = #searchers()
  local stub = { file = function() end }
  package.loaded[target] = nil
  package.preload[target] = function()
    return stub
  end
  local ok, err = pcall(function()
    eq(stub, require(target))
    eq(true, stub._docview)
    eq(0, watcher_count())
  end)
  package.preload[target], package.loaded[target] = nil, nil
  if not ok then
    error(err, 0)
  end
  eq(with - 1, #searchers())
end)

test("a searcher inserted in front does not make the watcher recurse", function()
  hook_with_stub()
  docview.register()
  local list = searchers()
  local foreign = function() end
  table.insert(list, 1, foreign)
  local stub = { file = function() end }
  package.loaded[target] = nil
  package.preload[target] = function()
    return stub
  end
  local started = (vim.uv or vim.loop).hrtime()
  local ok, err = pcall(function()
    eq(stub, require(target))
    eq(true, stub._docview)
    eq(0, watcher_count())
  end)
  local elapsed = ((vim.uv or vim.loop).hrtime() - started) / 1e6
  for i = #list, 1, -1 do
    if list[i] == foreign then
      table.remove(list, i)
    end
  end
  package.preload[target], package.loaded[target] = nil, nil
  if not ok then
    error(err, 0)
  end
  truthy(elapsed < 500, ("require took %.0f ms"):format(elapsed))
end)

test("a reloaded docview adds no second preview watcher", function()
  hook_with_stub()
  local docview = require("docview")
  local saved = package.loaded["docview"]
  docview.register()
  eq(1, watcher_count())
  -- A plugin reload clears package.loaded and starts the module over.
  package.loaded["docview"] = nil
  local fresh = require("docview")
  fresh.register()
  eq(1, watcher_count())
  local started = (vim.uv or vim.loop).hrtime()
  local ok = pcall(require, target)
  local elapsed = ((vim.uv or vim.loop).hrtime() - started) / 1e6
  eq(false, ok)
  eq(1, watcher_count(), "a failed require keeps the watcher")
  truthy(elapsed < 500, ("require took %.0f ms"):format(elapsed))
  package.loaded["docview"] = saved
  saved.register()
  hook_with_stub()
  eq(0, watcher_count())
end)

test("a missing picker fails with require's usual error", function()
  hook_with_stub()
  package.loaded[target] = nil
  local _, baseline = pcall(require, target)
  docview.register()
  local ok, err = pcall(require, target)
  eq(false, ok)
  eq(baseline, err)
  hook_with_stub()
end)

