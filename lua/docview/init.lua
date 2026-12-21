-- Loaded at startup, so keep this file small: only the options, setup() and register().
-- The viewer and its converters live in docview/view.lua and are reached through the
-- forwarders below, which load it on first use.
local M = {}

local api = vim.api

-- The options are documented in doc/docview.txt and README.md.
M.config = {
  extensions = { "pdf", "docx", "doc", "odt", "rtf", "epub", "pptx", "xlsx" },
  pdf_layout = true,
  pandoc_args = {
    "--to=markdown_strict-raw_html+pipe_tables+grid_tables+strikeout+footnotes+backtick_code_blocks"
      .. "+task_lists+escaped_line_breaks+all_symbols_escapable+fancy_lists+startnum+tex_math_dollars",
    "--wrap=auto",
    "--columns=100",
  },
  style_markdown = true,
  markdown_files = true,
  pdf_backend = "auto",
  pdf_ocr = true,
  markdown = {
    -- Obsidian-style reading view: properties, callouts, wiki links, tags, stronger headings.
    obsidian = true,
    -- Callout icons: "unicode" (no font needed) or "nerd".
    icons = "unicode",
  },
  timeout = 60000,
  view = "pages",
  pages = {
    dpi = 180,
    max_width = 100,
    chunk_size = 6,
    jobs = 3,
    threads = 2,
  },
  picker = {
    enabled = true,
    pages = true,
  },
  cache = {
    auto_clean = true,
    max_age_days = 30,
    max_size_mb = 1024,
    zoom_age_days = 1,
    backups_keep = 20,
    backups_max_age_days = 90,
  },
  edit = {
    preview = true,
    backup = "save",
  },
  form = {
    -- Let the PDF's JavaScript calculate, validate and format values on save
    -- (false passes --no-scripts to darkline).
    scripts = true,
  },
  keymaps = {
    edit = "i",
    form = "gf",
    history = "gh",
    next_page = "]p",
    prev_page = "[p",
    goto_page = "gp",
    open_external = "gO",
    toggle_view = "<Tab>",
    zoom_in = "+",
    zoom_out = "-",
    zoom_reset = "=",
  },
}

local view

local function load()
  if not view then
    view = require("docview.view")
  end
  return view
end

local forwarded = {
  convert = true,
  convert_async = true,
  text_lines = true,
  set_keymaps = true,
  render = true,
  open_external = true,
  goto_page = true,
  toggle = true,
  reload = true,
  info = true,
  install_hint = true,
}

-- `docview.converters` and the viewer's public API are resolved lazily on first use, so
-- startup allocates no forwarder closures. Reads and whole-table writes to `converters`
-- reach the viewer's table directly, so both `converters.ext = ...` and `converters = {...}` work.
setmetatable(M, {
  __index = function(_, key)
    if key == "converters" then
      return load().converters
    end
    if forwarded[key] then
      return load()[key]
    end
  end,
  __newindex = function(t, key, value)
    if key == "converters" then
      load().converters = value
    else
      rawset(t, key, value)
    end
  end,
})

local group = api.nvim_create_augroup("docview", { clear = true })

-- The picker hook needs docview/preview.lua, and installing it means requiring
-- snacks.picker.preview, which may be a failed search through 'runtimepath' at startup.
-- Watch for the picker's module instead, and hook it once it is loaded, in either order.
local function hook_preview()
  require("docview.preview").hook()
end

-- Which searchers in package.loaders are ours. It outlives package.loaded, so a plugin
-- reload (which starts this module over) does not add a second watcher.
local function watchers()
  local registry = debug.getregistry()
  local mark = registry.docview_preview_watchers
  if not mark then
    mark = setmetatable({}, { __mode = "k" })
    registry.docview_preview_watchers = mark
  end
  return mark
end

local function searcher_list()
  return package.searchers or package.loaders
end

local function remove_watchers()
  local list, mark = searcher_list(), watchers()
  for i = #list, 1, -1 do
    if mark[list[i]] then
      mark[list[i]] = nil
      table.remove(list, i)
    end
  end
end

local function watch_snacks()
  if package.loaded["snacks.picker.preview"] then
    remove_watchers()
    return hook_preview()
  end
  local mark, list = watchers(), searcher_list()
  for _, candidate in ipairs(list) do
    if mark[candidate] then
      return
    end
  end
  local searcher
  searcher = function(name)
    if name ~= "snacks.picker.preview" then
      return
    end
    local current = searcher_list()
    local at
    for i = 1, #current do
      if current[i] == searcher then
        at = i
        break
      end
    end
    if not at then
      return
    end
    for i = at + 1, #current do
      local loader, extra = current[i](name)
      if type(loader) == "function" then
        return function(modname)
          local mod = loader(modname, extra)
          if mod ~= nil then
            package.loaded[modname] = mod
          elseif package.loaded[modname] == nil then
            package.loaded[modname] = true
          end
          hook_preview()
          remove_watchers()
          return package.loaded[modname]
        end
      end
    end
  end
  mark[searcher] = true
  table.insert(list, 1, searcher)
end

-- The bundled zip plugin opens .docx/.xlsx/.pptx/.odt with its own BufReadCmd and would
-- append its archive listing to our buffer, so drop any other handler for the patterns.
local function claim(patterns, wanted)
  for _, au in ipairs(api.nvim_get_autocmds({ event = "BufReadCmd", pattern = patterns })) do
    if au.group ~= group and wanted[au.pattern] then
      if au.id then
        pcall(api.nvim_del_autocmd, au.id)
      elseif au.group then
        pcall(api.nvim_clear_autocmds, { event = "BufReadCmd", group = au.group, pattern = au.pattern })
      end
    end
  end
end

local function case_char(c)
  return "[" .. c .. c:upper() .. "]"
end

local registered = false

function M.register()
  if registered then
    api.nvim_clear_autocmds({ group = group })
  end
  registered = true
  watch_snacks()
  api.nvim_create_autocmd("FileType", {
    group = group,
    desc = "docview: style Markdown files",
    callback = function(ev)
      local style = package.loaded["docview.style"]
      if ev.match ~= "markdown" then
        if style and style.editing(ev.buf) then
          style.stop(ev.buf)
        end
      elseif M.config.style_markdown and M.config.markdown_files and vim.bo[ev.buf].buftype == "" then
        require("docview.style").file(ev.buf)
      end
    end,
  })
  -- Literal patterns for other plugins to be matched against, and one any-case pattern
  -- that opens the documents (e.g. *.[pP][dD][fF] for PDFs).
  local patterns, wanted, alternatives = {}, {}, {}
  local pn, an = 0, 0
  for _, ext in ipairs(M.config.extensions) do
    local lower = ext:lower()
    local pl, pu = "*." .. lower, "*." .. ext:upper()
    pn = pn + 1
    patterns[pn] = pl
    wanted[pl] = true
    pn = pn + 1
    patterns[pn] = pu
    wanted[pu] = true
    an = an + 1
    alternatives[an] = lower:gsub("%l", case_char)
  end
  if pn == 0 then
    return
  end
  local file_pattern = an == 1 and ("*." .. alternatives[1])
    or ("*.{" .. table.concat(alternatives, ",") .. "}")
  claim(patterns, wanted)
  api.nvim_create_autocmd("SourcePost", {
    group = group,
    pattern = "*zipPlugin.vim",
    desc = "docview: take documents back from the zip plugin",
    callback = function()
      claim(patterns, wanted)
    end,
  })
  api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = file_pattern,
    desc = "docview: render documents",
    callback = function(ev)
      local match = ev.match or ""
      if vim.startswith(match, "docview-form://") or vim.startswith(match, "docview-preview://") then
        return
      end
      claim(patterns, wanted)
      M.render(ev.buf, ev.match)
    end,
  })
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  if opts and opts.extensions then
    M.config.extensions = opts.extensions
  end
  for ext, list in pairs(M.config.converters or {}) do
    load().converters[ext] = list
  end
  M.register()
end

return M
