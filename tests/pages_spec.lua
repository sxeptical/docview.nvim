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

