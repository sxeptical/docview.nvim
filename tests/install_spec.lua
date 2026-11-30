local install = require("docview.install")

-- Pretends pandoc has version `v` while `fn` runs.
local function with_pandoc(v, fn)
  local real, real_string = install.pandoc_version, install.pandoc_version_string
  install.pandoc_version = function()
    return v
  end
  install.pandoc_version_string = function()
    return v and table.concat(v, ".")
  end
  local ok, err = pcall(fn)
  install.pandoc_version, install.pandoc_version_string = real, real_string
  assert(ok, err)
end

test("parse_pandoc_version reads pandoc --version", function()
  local v, s = install.parse_pandoc_version("pandoc 3.1.11.1\nFeatures: +server +lua\n")
  eq({ 3, 1, 11 }, v)
  eq("3.1.11.1", s)
  eq({ 2, 9, 0 }, (install.parse_pandoc_version("pandoc.exe 2.9\n")))
  eq(nil, install.parse_pandoc_version("something else"))
  eq(nil, install.parse_pandoc_version(nil))
end)

test("pandoc_at_least compares versions part by part", function()
  with_pandoc({ 2, 11, 2 }, function()
    eq(true, install.pandoc_at_least(2, 11, 2))
    eq(true, install.pandoc_at_least(2, 9))
    eq(true, install.pandoc_at_least(1))
    eq(false, install.pandoc_at_least(2, 14, 2))
    eq(false, install.pandoc_at_least(3))
  end)
  with_pandoc(nil, function()
    eq(false, install.pandoc_at_least(1))
  end)
end)

test("pandoc_too_old explains pandoc's unknown format error", function()
  with_pandoc({ 2, 9, 2 }, function()
    local msg = truthy(install.pandoc_too_old("Unknown input format rtf"))
    truthy(msg:find("2.9.2", 1, true) and msg:find("RTF", 1, true), msg)
    eq(nil, install.pandoc_too_old("some other error"))
  end)
end)

test("installed finds LibreOffice wherever page view does", function()
  eq(require("docview.pages").soffice() ~= nil, install.installed("libreoffice"))
end)

test("hint names an install command or the tool", function()
  truthy(install.hint("pandoc"):find("pandoc", 1, true))
  eq("install nothing-like-this", install.hint("nothing-like-this"))
end)
