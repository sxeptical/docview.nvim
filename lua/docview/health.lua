local M = {}

local function hint(tool)
  return require("docview.install").hint(tool)
end

local function check_pages()
  vim.health.start("docview: page view")
  local ok, Snacks = pcall(require, "snacks")
  if not ok or not Snacks.image then
    vim.health.warn("snacks.nvim not found; documents open as text")
  elseif not Snacks.image.supports_terminal() then
    vim.health.warn("terminal does not support the kitty graphics protocol (kitty, Ghostty, WezTerm); documents open as text")
  elseif not Snacks.image.terminal.env().placeholders then
    -- Pages are laid out with the protocol's Unicode placeholders, which not every terminal has.
    vim.health.warn(Snacks.image.terminal.env().name .. " can show images but not Unicode placeholders (kitty, Ghostty, WezTerm can); documents open as text")
  else
    vim.health.ok("snacks.nvim image support in " .. Snacks.image.terminal.env().name)
  end
  if vim.fn.executable("gs") == 1 then
    vim.health.ok("Ghostscript renders pages")
  else
    vim.health.warn("Ghostscript not found (" .. hint("ghostscript") .. ")")
  end
  if require("docview.pages").soffice() then
    vim.health.ok("LibreOffice converts Word, PowerPoint and Excel files to pages")
  else
    vim.health.warn("LibreOffice not found; only PDFs get a page view (" .. hint("libreoffice") .. ")")
  end
end

function M.check()
  local docview = require("docview")
  local picker = docview.config.picker
  if docview.config.view == "pages" or (picker.enabled and picker.pages) then
    check_pages()
  end
  vim.health.start("docview: editing")
  local install = require("docview.install")
  if vim.fn.executable("pandoc") == 1 then
    vim.health.ok("pandoc edits .docx, .odt and .rtf as Markdown")
    -- Before 2.14.2 pandoc can't read RTF (Ubuntu 22.04 has 2.9).
    if install.pandoc_version() and not install.pandoc_at_least(2, 14, 2) then
      vim.health.warn(("pandoc %s is older than 2.14.2: RTF files can't be edited, and their text comes from another converter"):format(
        install.pandoc_version_string()
      ), { "Install a newer pandoc from https://pandoc.org/installing.html" })
    end
  else
    vim.health.warn("pandoc not found; Word, ODT and RTF files can't be edited (" .. hint("pandoc") .. ")")
  end
  if vim.fn.executable("zip") == 1 and vim.fn.executable("unzip") == 1 then
    vim.health.ok("zip/unzip edit .xlsx as CSV")
  else
    vim.health.warn("zip/unzip not found; spreadsheets can't be edited (" .. hint("zip") .. ")")
  end

  vim.health.start("docview: text view")
  for _, raw_ext in ipairs(docview.config.extensions) do
    local ext = raw_ext:lower()
    local available, missing = {}, {}
    for _, conv in ipairs(docview.converters[ext] or {}) do
      if not conv.mac_only or vim.fn.has("mac") == 1 then
        table.insert(conv.available() and available or missing, conv.name)
      end
    end
    if #available > 0 then
      local msg = ("." .. ext .. ": using %s"):format(available[1])
      if #missing > 0 then
        msg = msg .. (" (not installed: %s)"):format(table.concat(missing, ", "))
      end
      vim.health.ok(msg)
    else
      local how = docview.install_hint(ext)
      local list = #missing > 0 and (" (one of: %s)"):format(table.concat(missing, ", ")) or ""
      vim.health.warn(("." .. ext .. ": no converter available%s%s"):format(
        list,
        how and ("; " .. how) or ""
      ))
    end
  end
end

return M
