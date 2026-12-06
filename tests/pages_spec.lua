local pages = require("docview.pages")

local function upvalue(fn, name)
  for i = 1, 200 do
    local n, v = debug.getupvalue(fn, i)
    if not n then
      break
    end
    if n == name then
      return v
    end
  end
  error("no upvalue " .. name)
end

-- A PDF with `n` blank pages.
local function pdf(n)
  local out = tempdir() .. "/blank (1).pdf"
  local r = vim.system({ "gs", "-q", "-dSAFER", "-sDEVICE=pdfwrite", "-o", out, "-c", string.rep("showpage ", n) }):wait()
  assert(r.code == 0, r.stderr)
  return out
end

test("page_count reads the number of pages", function()
  skip_unless("gs")
  local count
  upvalue(pages.show, "page_count")(pdf(3), function(n)
    count = n
  end)
  vim.wait(10000, function()
    return count ~= nil
  end)
  eq(3, count)
end)

test("showing a missing file fails instead of raising an error", function()
  local reason
  pages.show(vim.api.nvim_get_current_buf(), "/no/such/file.pdf", function(err)
    reason = err
  end)
  truthy(reason and reason:find("cannot read", 1, true), reason)
  eq(nil, pages.state[vim.api.nvim_get_current_buf()])
end)

local function window_options()
  return { vim.wo.number, vim.wo.signcolumn, vim.wo.list }
end

local function setlocal(name, value)
  vim.api.nvim_set_option_value(name, value, { scope = "local", win = 0 })
end

test("a window gets its own options back when it leaves the pages", function()
  skip_unless("gs")
  local file = pdf(1)
  vim.wo.number, vim.wo.signcolumn, vim.wo.list = true, "yes", true
  local buf = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_win_set_buf(0, buf)
  pages.show(buf, file, function() end)
  eq({ false, "no", false }, window_options())
  vim.cmd("enew")
  eq({ true, "yes", true }, window_options(), "after :enew")
  vim.api.nvim_win_set_buf(0, buf)
  eq(false, vim.wo.number, "pages again")
  pages.stop(buf)
  eq({ true, "yes", true }, window_options(), "after stop")
end)

test("leaving the pages restores local values, not the global ones", function()
  skip_unless("gs")
  vim.o.number, vim.o.signcolumn, vim.o.list = false, "auto", false
  local buf = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_win_set_buf(0, buf)
  setlocal("number", true)
  setlocal("signcolumn", "yes:2")
  setlocal("list", true)
  pages.show(buf, pdf(1), function() end)
  eq({ false, "no", false }, window_options())
  -- What switching to the text view does.
  pages.stop(buf)
  eq({ true, "yes:2", true }, window_options())
end)

test("a resize during a scroll still redraws the pages", function()
  local scroll = vim.api.nvim_get_autocmds({ group = "docview.pages.scroll" })[1].callback
  local schedule = upvalue(scroll, "schedule")
  local calls, draw, sync = {}, pages.draw, pages.sync
  pages.draw = function()
    calls[#calls + 1] = "draw"
  end
  pages.sync = function()
    calls[#calls + 1] = "sync"
  end
  local buf = vim.api.nvim_get_current_buf()
  schedule(buf, "sync")
  schedule(buf, "draw")
  schedule(buf, "sync")
  vim.wait(100, function()
    return #calls > 0
  end)
  vim.wait(20)
  pages.draw, pages.sync = draw, sync
  eq({ "draw" }, calls)
end)

test("page_text reads one page of a PDF", function()
  skip_unless("gs")
  local out = tempdir() .. "/text.pdf"
  local ps = "/Helvetica findfont 14 scalefont setfont "
    .. "72 700 moveto (First page words) show showpage "
    .. "72 700 moveto (Second page words) show showpage"
  local r = vim.system({ "gs", "-q", "-dSAFER", "-sDEVICE=pdfwrite", "-o", out, "-c", ps }):wait()
  assert(r.code == 0, r.stderr)
  local text = table.concat(pages.page_text(out, 2) or {}, "\n")
  truthy(text:find("Second page words", 1, true), text)
  truthy(not text:find("First", 1, true), text)
end)

-- The folder of a preview's conversion is in use until that conversion ends, so a cache
-- cleanup can't delete it while LibreOffice writes into it.
test("a picker conversion's cache folder stays in use while it runs", function()
  local dir = tempdir()
  local file = dir .. "/doc.docx"
  vim.fn.writefile({ "x" }, file)
  local real_system, pending = vim.system, nil
  vim.system = function(cmd, _, cb)
    pending = { cmd = cmd, cb = cb }
    return { kill = function() end }
  end
  local ok, err = pcall(function()
    local prepared
    pages.prepare(file, function(ready)
      prepared = ready
    end)
    local root, cachedir = require("docview.cache").root(), nil
    for name, kind in vim.fs.dir(root) do
      local source = root .. "/" .. name .. "/source"
      if kind == "directory" and vim.fn.filereadable(source) == 1 and vim.fn.readfile(source)[1] == file then
        cachedir = root .. "/" .. name
      end
    end
    truthy(cachedir, "the conversion has a cache folder")
    eq(true, pages.in_use(cachedir), "in use while converting")
    require("docview.cache").clear()
    eq(1, vim.fn.isdirectory(cachedir), "clear keeps it")
    -- The conversion finishes.
    vim.fn.writefile({ "%PDF" }, cachedir .. "/doc.pdf")
    pending.cb({ code = 0, signal = 0, stderr = "", stdout = "" })
    vim.wait(1000, function()
      return prepared ~= nil
    end)
    eq(false, prepared)
    eq(false, pages.in_use(cachedir), "not in use once converted")
  end)
  vim.system = real_system
  if not ok then
    error(err, 0)
  end
end)

-- A whole-second mtime (filesystems without sub-second times, rsync, `touch -t`) must not
-- hide an edit of the same length: the version in the folder name covers ctime and the
-- inode, which a write changes, so the old pages are not shown again.
test("an edit with the same size and second gets a new cache folder", function()
  vim.fn.delete(require("docview.cache").root(), "rf")
  local file = tempdir() .. "/same.pdf"
  local function write(content)
    local fd = assert(io.open(file, "wb"))
    fd:write(content)
    fd:close()
  end
  local function folder()
    pages.prepare(file, function() end)
    local found
    local root = require("docview.cache").root()
    for name, kind in vim.fs.dir(root) do
      local source = root .. "/" .. name .. "/source"
      if kind == "directory" and vim.fn.filereadable(source) == 1 and vim.fn.readfile(source)[1] == file then
        found = name
      end
    end
    return found
  end
  write("first!")
  local mtime = vim.uv.fs_stat(file).mtime.sec
  vim.uv.fs_utime(file, mtime, mtime) -- whole seconds, like a filesystem without nsec
  local first = truthy(folder(), "the document's cache folder")
  write("secnd!") -- the same size
  vim.uv.fs_utime(file, mtime, mtime)
  local second = truthy(folder(), "the document's cache folder after the edit")
  truthy(first ~= second, "the edit reused " .. first)
end)
