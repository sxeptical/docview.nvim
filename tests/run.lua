-- Runs the tests in a headless Neovim without any config or plugins:
--   nvim --headless -u NONE -l tests/run.lua [tests/foo_spec.lua ...]
-- Each *_spec.lua file registers tests with `test(name, fn)`; `eq`, `truthy` and
-- `skip_unless` are available to them. Exits non-zero when a test fails.
local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local repo = vim.fn.fnamemodify(script, ":p:h:h")
local dist_env = vim.env.DOCVIEW_ROOT
local root = repo
if dist_env and dist_env ~= "" then
  root = vim.fn.resolve(vim.fn.fnamemodify(dist_env, ":p"))
  if #root > 1 then
    root = root:gsub("/+$", "")
  end
  -- Child Neovims started by specs inherit this (style_spec starts one).
  vim.env.DOCVIEW_ROOT = root
end

-- Keep the cache and version history out of the real ones, before anything loads.
local home = vim.fn.tempname()
for _, name in ipairs({ "CACHE", "DATA", "STATE", "CONFIG" }) do
  vim.env["XDG_" .. name .. "_HOME"] = home .. "/" .. name:lower()
end

vim.opt.rtp:prepend(root)

if dist_env and dist_env ~= "" then
  local function under(path, dir)
    path, dir = vim.fn.resolve(path), vim.fn.resolve(dir)
    return path == dir or path:sub(1, #dir + 1) == dir .. "/"
  end
  local matches = vim.api.nvim_get_runtime_file("lua/docview/init.lua", true)
  assert(#matches > 0, "DOCVIEW_ROOT has no lua/docview/init.lua")
  assert(under(matches[1], root), ("docview would load from %s, not DOCVIEW_ROOT %s"):format(matches[1], root))
  assert(not under(matches[1], repo .. "/lua"),
    ("docview would load from the repository at %s"):format(matches[1]))
  local module = require("docview")
  local source
  for _, value in pairs(module) do
    if type(value) == "function" then
      local info = debug.getinfo(value, "S")
      if info and info.source and info.source:sub(1, 1) == "@" then
        source = info.source:sub(2)
        break
      end
    end
  end
  assert(source and under(source, root),
    ("docview was loaded from %s, not DOCVIEW_ROOT %s"):format(source or "<unknown>", root))
  assert(not under(source, repo .. "/lua"),
    ("docview was loaded from the repository at %s"):format(source))
  for entry in package.path:gmatch("[^;]+") do
    local path = vim.fn.fnamemodify(entry:gsub("%?", ""), ":p")
    assert(not under(path, repo .. "/lua"), ("the repository lua/ is on package.path: %s"):format(entry))
  end
  for _, entry in ipairs(vim.opt.rtp:get()) do
    assert(not under(entry, repo .. "/lua"), ("the repository lua/ is on runtimepath: %s"):format(entry))
  end
end

local tests, current = {}, nil

function _G.test(name, fn)
  tests[#tests + 1] = { file = current, name = name, fn = fn }
end

local function show(v)
  return type(v) == "string" and ("%q"):format(v) or vim.inspect(v)
end

function _G.eq(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    error(("%sexpected %s, got %s"):format(msg and (msg .. ": ") or "", show(expected), show(actual)), 2)
  end
end

function _G.truthy(value, msg)
  if not value then
    error(msg or ("expected a true value, got " .. show(value)), 2)
  end
  return value
end

local Skip = {}
--- Skips the test unless all the programs are installed.
function _G.skip_unless(...)
  for _, bin in ipairs({ ... }) do
    if vim.fn.executable(bin) == 0 then
      error(setmetatable({ reason = bin .. " not installed" }, Skip), 0)
    end
  end
end

--- A fresh empty folder.
function _G.tempdir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  return dir
end

--- Zips `files` ({ [member] = content }) into `out`.
function _G.make_zip(out, files)
  local dir = tempdir()
  local members = {}
  for member, content in pairs(files) do
    vim.fn.mkdir(vim.fn.fnamemodify(dir .. "/" .. member, ":h"), "p")
    local fd = assert(io.open(dir .. "/" .. member, "wb"))
    fd:write(content)
    fd:close()
    members[#members + 1] = member
  end
  local r = vim.system(vim.list_extend({ "zip", "-q", "-X", out }, members), { cwd = dir }):wait()
  assert(r.code == 0, r.stderr)
  return out
end

--- Collects vim.notify messages while `fn` runs.
function _G.notifications(fn)
  local seen, notify = {}, vim.notify
  vim.notify = function(msg, level)
    seen[#seen + 1] = { msg = msg, level = level }
  end
  local ok, err = pcall(fn)
  vim.notify = notify
  if not ok then
    error(err, 0)
  end
  return seen
end

local files = _G.arg and #_G.arg > 0 and _G.arg or vim.fn.glob(repo .. "/tests/*_spec.lua", false, true)
table.sort(files)
for _, file in ipairs(files) do
  current = vim.fn.fnamemodify(file, ":t:r")
  dofile(file)
end

local failed, skipped = 0, 0
for _, t in ipairs(tests) do
  local ok, err = xpcall(t.fn, function(e)
    if getmetatable(e) == Skip then
      return e
    end
    return debug.traceback(tostring(e), 2)
  end)
  -- Leave no windows, buffers or autocmds of one test to the next.
  pcall(vim.cmd, "silent! %bwipeout!")
  if ok then
    io.write(("ok    %s: %s\n"):format(t.file, t.name))
  elseif getmetatable(err) == Skip then
    skipped = skipped + 1
    io.write(("skip  %s: %s (%s)\n"):format(t.file, t.name, err.reason))
  else
    failed = failed + 1
    io.write(("FAIL  %s: %s\n%s\n"):format(t.file, t.name, err))
  end
end
io.write(("\n%d tests, %d failed, %d skipped\n"):format(#tests, failed, skipped))
vim.fn.delete(home, "rf")
os.exit(failed == 0 and 0 or 1)
