-- Window options a view needs, set while a window shows its buffer and given back afterwards.
local M = {}

-- The options of each buffer that wants some.
---@type table<number, table<string, any>>
local wanted = {}

-- Each window's own values from before it showed such a buffer. `active` while it shows one.
-- The values are kept afterwards: Neovim remembers a buffer's window options and brings the
-- ones set here back with the buffer, so the window's own can't be read again then.
---@type table<number, {active:boolean, values:table<string, any>, options:table<string, any>}>
local saved = {}

local function equal(a, b)
  if a == b then
    return true
  end
  if type(a) == "table" and type(b) == "table" then
    return vim.deep_equal(a, b)
  end
  return false
end

local function same_options(a, b)
  if a == b then
    return true
  end
  for k, v in pairs(a) do
    if not equal(v, b[k]) then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end

-- Writing an option can trigger OptionSet handlers and a redraw, while reading it is
-- cheap, so only options that actually differ are written.
local function set(win, values)
  local scope = { scope = "local", win = win }
  local get_opt, set_opt = vim.api.nvim_get_option_value, vim.api.nvim_set_option_value
  for name, value in pairs(values) do
    local ok, current = pcall(get_opt, name, scope)
    if not ok or not equal(current, value) then
      pcall(set_opt, name, value, scope)
    end
  end
end

local function restore(win)
  local own = saved[win]
  if own and own.active and vim.api.nvim_win_is_valid(win) then
    own.active = false
    local scope = { scope = "local", win = win }
    local get_opt, set_opt = vim.api.nvim_get_option_value, vim.api.nvim_set_option_value
    local vals = own.values
    for name in pairs(own.options) do
      local value = vals[name]
      if value ~= nil then
        local ok, current = pcall(get_opt, name, scope)
        if not ok or not equal(current, value) then
          pcall(set_opt, name, value, scope)
        end
      end
    end
  end
end

local function apply(win, options)
  local own = saved[win]
  -- `claim` can pass a fresh table with the same values (style.edit builds one on every
  -- call); it is still the same view, so only options that drifted need setting.
  if own and own.active and same_options(own.options, options) then
    own.options = options
    return set(win, options)
  end
  -- From one view to another: back to the window's own values in between.
  restore(win)
  local scope = { scope = "local", win = win }
  local get_opt, set_opt = vim.api.nvim_get_option_value, vim.api.nvim_set_option_value
  local current = {}
  local brought_back = true
  for name, target in pairs(options) do
    local ok, value = pcall(get_opt, name, scope)
    if ok then
      current[name] = value
      if not equal(value, target) then
        brought_back = false
      end
    else
      brought_back = false
    end
  end
  own = saved[win] or { values = {} }
  saved[win] = own
  local vals = own.values
  for name, value in pairs(current) do
    if not brought_back or vals[name] == nil then
      vals[name] = value
    end
  end
  own.active, own.options = true, options
  if not brought_back then
    for name, target in pairs(options) do
      if current[name] == nil or not equal(current[name], target) then
        pcall(set_opt, name, target, scope)
      end
    end
  end
end

--- Sets `options` in every window that shows `buf`, now or later, until `M.release(buf)`.
function M.claim(buf, options)
  wanted[buf] = options
  local wins = vim.api.nvim_list_wins()
  for i = 1, #wins do
    local win = wins[i]
    if vim.api.nvim_win_get_buf(win) == buf then
      apply(win, options)
    end
  end
end

--- Gives the windows showing `buf` their own options back.
function M.release(buf)
  if wanted[buf] then
    wanted[buf] = nil
    local wins = vim.api.nvim_list_wins()
    for i = 1, #wins do
      local win = wins[i]
      if vim.api.nvim_win_get_buf(win) == buf then
        restore(win)
      end
    end
  end
end

local group = vim.api.nvim_create_augroup("docview.winopts", { clear = true })
-- However a window came to show another buffer (also when the document stays visible in
-- another window, which skips BufWinLeave).
vim.api.nvim_create_autocmd("BufWinEnter", {
  group = group,
  callback = function(ev)
    local win = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_buf(win) ~= ev.buf then
      return
    end
    if wanted[ev.buf] then
      apply(win, wanted[ev.buf])
    else
      restore(win)
    end
  end,
})
vim.api.nvim_create_autocmd("BufWinLeave", {
  group = group,
  callback = function(ev)
    local win = vim.api.nvim_get_current_win()
    if wanted[ev.buf] and vim.api.nvim_win_get_buf(win) == ev.buf then
      restore(win)
    end
  end,
})
vim.api.nvim_create_autocmd("WinClosed", {
  group = group,
  callback = function(ev)
    saved[tonumber(ev.match)] = nil
  end,
})
vim.api.nvim_create_autocmd("BufWipeout", {
  group = group,
  callback = function(ev)
    wanted[ev.buf] = nil
  end,
})

return M
