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

-- Runs `fn(install)` with a freshly loaded docview.install that sees `sys`: whether it is
-- macOS, and which programs exist ([] = only what `sys.executables` names). detect()
-- caches its answer, so each case needs a fresh module.
local function with_system(sys, fn)
  local raw_has, raw_executable = rawget(vim.fn, "has"), rawget(vim.fn, "executable")
  local real_has, real_executable = vim.fn.has, vim.fn.executable
  vim.fn.has = function(feature)
    if feature == "mac" then
      return sys.mac and 1 or 0
    end
    return real_has(feature)
  end
  vim.fn.executable = function(bin)
    return type(sys.executables) == "table" and sys.executables[bin] and 1 or 0
  end
  local module = package.loaded["docview.install"]
  package.loaded["docview.install"] = nil
  local ok, err = pcall(fn, require("docview.install"))
  vim.fn.has, vim.fn.executable = raw_has, raw_executable
  package.loaded["docview.install"] = module
  assert(ok, err)
end

test("hint on macOS without Homebrew links to the tool's own page", function()
  with_system({ mac = true }, function(install)
    eq("https://pandoc.org/installing.html", install.hint("pandoc"))
    eq("https://ghostscript.com/releases/", install.hint("ghostscript"))
    eq("https://www.libreoffice.org/download/", install.hint("libreoffice"))
    eq("https://poppler.freedesktop.org/", install.hint("poppler"))
    eq("https://www.antiword.org/", install.hint("antiword"))
    eq("https://infozip.sourceforge.net/", install.hint("zip"))
    eq("install nothing-like-this", install.hint("nothing-like-this"))
  end)
end)

test("hint on macOS with Homebrew still suggests brew", function()
  with_system({ mac = true, executables = { brew = true } }, function(install)
    eq("brew install pandoc", install.hint("pandoc"))
    eq("brew install --cask libreoffice", install.hint("libreoffice"))
  end)
end)

test("hint on Linux keeps the package manager's command", function()
  with_system({ mac = false, executables = { ["apt-get"] = true } }, function(install)
    eq("sudo apt install poppler-utils", install.hint("poppler"))
    eq("sudo apt install zip unzip", install.hint("zip"))
    eq("install nothing-like-this", install.hint("nothing-like-this"))
  end)
end)
