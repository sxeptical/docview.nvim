-- Runs `fn()` with docview.install freshly loaded for a Mac without Homebrew, recording
-- what :checkhealth docview reports.
local function on_mac_without_homebrew(fn)
  local raw_has, raw_executable = rawget(vim.fn, "has"), rawget(vim.fn, "executable")
  local real_has = vim.fn.has
  vim.fn.has = function(feature)
    if feature == "mac" then
      return 1
    end
    return real_has(feature)
  end
  vim.fn.executable = function()
    return 0
  end
  local module = package.loaded["docview.install"]
  package.loaded["docview.install"] = nil

  local health, reported = vim.health, {}
  local saved = { start = health.start, ok = health.ok, warn = health.warn, info = health.info }
  health.start, health.ok, health.info = function() end, function() end, function() end
  health.warn = function(msg)
    reported[#reported + 1] = msg
  end
  local ok, err = pcall(fn, reported)
  health.start, health.ok, health.warn, health.info = saved.start, saved.ok, saved.warn, saved.info
  vim.fn.has, vim.fn.executable = raw_has, raw_executable
  package.loaded["docview.install"] = module
  assert(ok, err)
end

test("checkhealth points a Mac without Homebrew at the tools' pages", function()
  on_mac_without_homebrew(function(reported)
    require("docview.health").check()
    local text = table.concat(reported, "\n")
    for _, url in ipairs({
      "https://ghostscript.com/releases/",
      "https://www.libreoffice.org/download/",
      "https://pandoc.org/installing.html",
      "https://infozip.sourceforge.net/",
    }) do
      truthy(text:find(url, 1, true), "no " .. url .. " in:\n" .. text)
    end
  end)
end)
