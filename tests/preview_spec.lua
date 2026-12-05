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
