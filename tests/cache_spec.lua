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

test("clear waits for a running cleanup", function()
  fill_cache()
  local order = {}
  cache.prune(function()
    order[#order + 1] = "prune"
  end)
  cache.clear(function()
    order[#order + 1] = "clear"
  end)
  vim.wait(5000, function()
    return #order == 2
  end)
  eq({ "prune", "clear" }, order)
end)

test("prune keeps the newest versions of each document", function()
  local history = require("docview.history")
  local dir = history.root() .. "/abcdefabcdef"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "/some/doc.docx" }, dir .. "/source")
  local now = os.time()
  for i = 1, 25 do
    touch(dir .. "/" .. os.date("%Y%m%d-%H%M%S", now - i * 60) .. ".docx")
  end
  wait_for(cache.prune)
  eq(require("docview").config.cache.backups_keep, #history.versions_in(dir))
end)
