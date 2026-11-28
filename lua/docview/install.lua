-- Install commands for the tools docview uses, for the system it runs on (Homebrew on
-- macOS; apt, dnf, pacman or zypper on Linux), so messages can say exactly what to run.
local M = {}

-- Package names per package manager; a missing entry means "no package known".
local packages = {
  ghostscript = { brew = "ghostscript", apt = "ghostscript", dnf = "ghostscript", pacman = "ghostscript", zypper = "ghostscript" },
  libreoffice = { brew = "--cask libreoffice", apt = "libreoffice", dnf = "libreoffice", pacman = "libreoffice-fresh", zypper = "libreoffice" },
  pandoc = { brew = "pandoc", apt = "pandoc", dnf = "pandoc", pacman = "pandoc-cli", zypper = "pandoc" },
  poppler = { brew = "poppler", apt = "poppler-utils", dnf = "poppler-utils", pacman = "poppler", zypper = "poppler-tools" },
  antiword = { brew = "antiword", apt = "antiword", dnf = "antiword", zypper = "antiword" },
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
