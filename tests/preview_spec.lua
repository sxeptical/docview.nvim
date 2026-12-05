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

