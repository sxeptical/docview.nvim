-- Runs the tests in a headless Neovim without any config or plugins:
--   nvim --headless -u NONE -l tests/run.lua [tests/foo_spec.lua ...]
-- Each *_spec.lua file registers tests with `test(name, fn)`; `eq`, `truthy` and
-- `skip_unless` are available to them. Exits non-zero when a test fails.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)

-- Keep the cache and version history out of the real ones.
local home = vim.fn.tempname()
for _, name in ipairs({ "CACHE", "DATA", "STATE", "CONFIG" }) do
  vim.env["XDG_" .. name .. "_HOME"] = home .. "/" .. name:lower()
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

local files = _G.arg and #_G.arg > 0 and _G.arg or vim.fn.glob(root .. "/tests/*_spec.lua", false, true)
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
