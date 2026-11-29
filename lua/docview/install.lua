-- Install commands for the tools docview uses, for the system it runs on (Homebrew on
-- macOS; apt, dnf, pacman or zypper on Linux), so messages can say exactly what to run.
local M = {}

-- Package names per package manager, checked against each one's package index (the
-- package providing the program); a missing entry means the system has no package for it.
local packages = {
  ghostscript = { brew = "ghostscript", apt = "ghostscript", dnf = "ghostscript", pacman = "ghostscript", zypper = "ghostscript" },
  libreoffice = { brew = "--cask libreoffice", apt = "libreoffice", dnf = "libreoffice", pacman = "libreoffice-fresh", zypper = "libreoffice" },
  pandoc = { brew = "pandoc", apt = "pandoc", dnf = "pandoc-cli", pacman = "pandoc-cli", zypper = "pandoc-cli" },
  poppler = { brew = "poppler", apt = "poppler-utils", dnf = "poppler-utils", pacman = "poppler", zypper = "poppler-tools" },
  antiword = { brew = "antiword", apt = "antiword", dnf = "antiword", pacman = "antiword" },
  zip = { brew = "zip", apt = "zip unzip", dnf = "zip unzip", pacman = "zip unzip", zypper = "zip unzip" },
}

local managers = {
  { name = "apt", bin = "apt-get", cmd = "sudo apt install %s" },
  { name = "dnf", bin = "dnf", cmd = "sudo dnf install %s" },
  { name = "pacman", bin = "pacman", cmd = "sudo pacman -S %s" },
  { name = "zypper", bin = "zypper", cmd = "sudo zypper install %s" },
}

local manager ---@type {name:string, cmd:string}|false|nil

local function detect()
  if manager == nil then
    manager = false
    if vim.fn.has("mac") == 1 then
      manager = { name = "brew", cmd = "brew install %s" }
    else
      for _, m in ipairs(managers) do
        if vim.fn.executable(m.bin) == 1 then
          manager = m
          break
        end
      end
    end
  end
  return manager
end

-- The program each tool provides, to tell whether it is installed.
local programs = {
  ghostscript = "gs",
  pandoc = "pandoc",
  poppler = "pdftotext",
  antiword = "antiword",
  zip = "unzip",
  libreoffice = "soffice",
}

--- Whether `tool` is installed (so suggesting to install it would not help).
function M.installed(tool)
  return programs[tool] ~= nil and vim.fn.executable(programs[tool]) == 1
end

local pandoc_version ---@type number[]|false|nil
local pandoc_version_string

--- pandoc's version as { major, minor, patch }, or nil when pandoc isn't installed.
function M.pandoc_version()
  if pandoc_version == nil then
    pandoc_version = false
    if vim.fn.executable("pandoc") == 1 then
      local out = vim.system({ "pandoc", "--version" }, { text = true }):wait().stdout or ""
      local a, b, c = out:match("^pandoc[^%d]*(%d+)%.(%d+)%.?(%d*)")
      if a then
        pandoc_version = { tonumber(a), tonumber(b), tonumber(c) or 0 }
        pandoc_version_string = out:match("^pandoc[^%d]*([%d%.]+)")
      end
    end
  end
  return pandoc_version or nil
end

--- Whether pandoc is at least `major.minor.patch`.
function M.pandoc_at_least(major, minor, patch)
  local v = M.pandoc_version()
  if not v then
    return false
  end
  for i, want in ipairs({ major, minor or 0, patch or 0 }) do
    if v[i] ~= want then
      return v[i] > want
    end
  end
  return true
end

--- A message for pandoc's "Unknown input format" error, which means pandoc is too old.
function M.pandoc_too_old(err)
  local fmt = (err or ""):match("Unknown input format (%w+)")
  local v = M.pandoc_version()
  if fmt and v then
    return ("your pandoc (%s) is too old to read %s files; newer versions can (https://pandoc.org/installing.html)"):format(
      pandoc_version_string or table.concat(v, "."),
      fmt:upper()
    )
  end
end

--- The first of `tools` this system has a package for (or the first one), so a hint
--- never names a package that doesn't exist here (openSUSE has no antiword, for one).
function M.pick(tools)
  if type(tools) == "string" then
    return tools
  end
  local m = detect()
  for _, tool in ipairs(tools) do
    if m and packages[tool] and packages[tool][m.name] then
      return tool
    end
  end
  return tools[1]
end

--- The command that installs `tool` here, e.g. "sudo apt install poppler-utils", or a
--- plain "install <tool>" when the package manager or package is unknown.
function M.hint(tool)
  local m = detect()
  local pkg = m and packages[tool] and packages[tool][m.name]
  if pkg then
    return m.cmd:format(pkg)
  end
  return "install " .. tool
end

return M
