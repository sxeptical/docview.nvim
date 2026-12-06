-- Previews documents in snacks.nvim's picker, which would otherwise call them binary files.
-- Documents show as scrollable pages, drawn by the same code as the full viewer: only pages
-- near the visible part are sent to the terminal, and rendering stops when the picker moves
-- to another item (snacks wipes the preview buffer). Until an Office file has been converted
-- to PDF, which takes a few seconds the first time, its text is shown instead.
local M = {}

-- Text of recently previewed documents, the newest few, so going back to one is instant.
-- Failures aren't kept: a converter installed meanwhile should get its chance.
---@type table<string, {key:string, lines:string[], ft:string, reflow?:boolean}>
local text_cache, cached_paths, cache_max = {}, {}, 50

local function remember(path, entry)
  if not text_cache[path] then
    cached_paths[#cached_paths + 1] = path
    if #cached_paths > cache_max then
      text_cache[table.remove(cached_paths, 1)] = nil
    end
  end
  text_cache[path] = entry
end

local function cache_key(path)
  local stat = vim.uv.fs_stat(path)
  if not stat then
    return ""
  end
  -- The same version as the page cache: a same-size rewrite with its mtime put back still
  -- changes the ctime, and its text must not be reused.
  return require("docview.cache").version_name(path, stat)
end

local function title(ctx, path)
  return ctx.item.preview_title or vim.fn.fnamemodify(path, ":t")
end

local function set_text(ctx, path, lines, ft, reflow)
  ctx.preview:reset()
  ctx.preview:set_title(title(ctx, path))
  local style, win = require("docview.style"), ctx.preview.win.win
  if ft == "markdown" and style.enabled() and win and vim.api.nvim_win_is_valid(win) then
    return style.preview(vim.api.nvim_win_get_buf(win), lines, reflow)
  end
  ctx.preview:set_lines(lines)
  ctx.preview:highlight({ ft = ft })
end

-- Converts in the background, so moving through the picker never waits on pandoc.
local function show_text(ctx, path, ext)
  local key, hit = cache_key(path), text_cache[path]
  if hit and hit.key == key then
    return set_text(ctx, path, hit.lines, hit.ft, hit.reflow)
  end
  set_text(ctx, path, { "Loading…" }, "text")
  local item = ctx.item
  require("docview").convert_async(path, ext, function(text, conv)
    local lines, ft, reflow = require("docview").text_lines(path, ext, text, conv)
    if text then
      remember(path, { key = key, lines = lines, ft = ft, reflow = reflow })
    end
    -- Only if the picker still shows this item as text: the pages may have taken over, in
    -- a buffer of their own (so check the one the preview window shows now).
    if ctx.preview.item == item and ctx.preview.win:valid() then
      local shown = vim.api.nvim_win_get_buf(ctx.preview.win.win)
      if not require("docview.pages").state[shown] then
        set_text(ctx, path, lines, ft, reflow)
      end
    end
  end)
end

local function show_pages(ctx, path, ext)
  local buf = ctx.preview:scratch()
  ctx.preview:set_title(title(ctx, path))
  require("docview.pages").show(buf, path, function()
    if ctx.preview.item == ctx.item and ctx.preview.win:valid() then
      show_text(ctx, path, ext)
    end
  end)
end

--- Previews `ctx.item` if it is a document; returns false to leave it to snacks.
---@param ctx snacks.picker.preview.ctx
function M.file(ctx)
  local docview = require("docview")
  if not docview.config.picker.enabled then
    return false
  end
  local item = ctx.item
  if item.buf and vim.api.nvim_buf_is_loaded(item.buf) then
    return false
  end
  local Snacks = require("snacks")
  local path = Snacks.picker.util.path(item)
  if not path or vim.fn.isdirectory(path) == 1 or not vim.uv.fs_stat(path) then
    return false
  end
  local ext = vim.fn.fnamemodify(path, ":e"):lower()
  if not vim.tbl_contains(docview.config.extensions, ext) then
    return false
  end

  local pages = require("docview.pages")
  if docview.config.picker.pages and pages.available(path) then
    local waiting = true
    pages.prepare(path, function(ready)
      if ready then
        waiting = false
        return show_pages(ctx, path, ext)
      end
      -- Converted later: only switch if the picker still shows this item.
      if ctx.preview.item == item and ctx.preview.win:valid() then
        show_pages(ctx, path, ext)
      end
    end)
    if not waiting then
      return true
    end
  elseif Snacks.image.supports(path) and Snacks.image.config.enabled ~= false then
    -- No page view here, but snacks can still draw the first page of a PDF.
    return false
  end

  show_text(ctx, path, ext)
  return true
end

-- Window options Markdown previews need, and those of the preview window without them.
local markdown_options = { wrap = true, linebreak = true, breakindent = true, conceallevel = 2, concealcursor = "" }
---@type table<number, table<string, any>>
local own_options = {}

local function restore_options(win)
  for name, value in pairs(own_options[win] or {}) do
    vim.api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
  own_options[win] = nil
end

-- Styles the preview snacks made of a Markdown file, which keeps its lines: search results
-- are highlighted by their position.
local function style_markdown(ctx)
  local docview = require("docview")
  local path = docview.config.picker.enabled and require("snacks").picker.util.path(ctx.item)
  local win, buf = ctx.win, ctx.buf
  if not path or not win or not vim.api.nvim_win_is_valid(win) or vim.filetype.match({ filename = path }) ~= "markdown" then
    return
  end
  local pos = ctx.item.pos
  local match = pos and pos[1] > 0 and pos[1] or nil
  if not require("docview.style").preview_file(buf, match) then
    return
  end
  own_options[win] = {}
  for name, value in pairs(markdown_options) do
    own_options[win][name] = vim.api.nvim_get_option_value(name, { scope = "local", win = win })
    vim.api.nvim_set_option_value(name, value, { scope = "local", win = win })
  end
  if match then
    vim.api.nvim_win_call(win, function()
      vim.cmd("normal! zz")
    end)
  end
end

--- Makes snacks' file previewer hand documents to `M.file`, and styles its Markdown files.
function M.hook()
  vim.api.nvim_create_autocmd("WinClosed", {
    group = vim.api.nvim_create_augroup("docview.preview", { clear = true }),
    callback = function(ev)
      own_options[tonumber(ev.match)] = nil
    end,
  })
  local ok, previewers = pcall(require, "snacks.picker.preview")
  if not ok or type(previewers) ~= "table" or previewers._docview then
    return
  end
  local file = previewers.file
  previewers.file = function(ctx)
    local handled, res = pcall(M.file, ctx)
    if handled and res then
      return
    end
    if ctx.win then
      restore_options(ctx.win)
    end
    local result = file(ctx)
    pcall(style_markdown, ctx)
    return result
  end
  previewers._docview = true
end

return M
