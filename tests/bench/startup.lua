-- Startup benchmark helper: a fresh Neovim loads docview's plugin file and module and
-- prints how long that took, in milliseconds, for tests/bench.lua to collect.
--   nvim --headless -u NONE -i NONE -n -l tests/bench/startup.lua <checkout>
local uv = vim.uv or vim.loop
local root = vim.fn.fnamemodify(assert(arg[1], "missing checkout path"), ":p"):gsub("/+$", "")
vim.opt.rtp:prepend(root)

local started = uv.hrtime()
local ok, err = pcall(function()
  dofile(root .. "/plugin/docview.lua")
  require("docview")
end)
local elapsed = (uv.hrtime() - started) / 1e6

if not ok then
  io.stderr:write("BENCH_ERROR=" .. tostring(err) .. "\n")
  vim.cmd("cquit")
end
io.write(("BENCH_STARTUP_MS=%.4f\n"):format(elapsed))
