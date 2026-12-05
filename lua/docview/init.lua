local M = {}

M.config = {
  -- File extensions rendered as text instead of being opened raw.
  extensions = { "pdf", "docx", "doc", "odt", "rtf", "epub", "pptx", "xlsx" },
  -- Keep the page layout of PDFs (columns, tables) when pdftotext is available.
  pdf_layout = true,
  -- Grid tables hold what others can't (several paragraphs or a list in a cell, merged
  -- cells); without them pandoc writes only "[TABLE]". Without raw_html, it leaves out the
  -- <span>/<div> wrappers some formats come with.
  pandoc_args = {
    "--to=markdown_strict-raw_html+pipe_tables+grid_tables+strikeout+footnotes+backtick_code_blocks"
      .. "+task_lists+escaped_line_breaks+all_symbols_escapable+fancy_lists+startnum+tex_math_dollars",
    "--wrap=auto",
    "--columns=100",
  },
  -- Show Markdown laid out like the document in the text view, with its markup hidden and
  -- its tables drawn, and hide the markup in edit mode except on the cursor's line.
  style_markdown = true,
  -- Do the same in Markdown files (README.md), which otherwise have nothing to do with docview.
  markdown_files = true,
  -- Milliseconds before a converter is given up on.
  timeout = 60000,
  -- "pages" shows the real pages as images (kitty, Ghostty or WezTerm with snacks.nvim);
  -- "text" shows the extracted text. Falls back to text when pages are not possible.
  view = "pages",
  pages = {
    -- Resolution pages are rendered at; higher is sharper but slower.
    dpi = 180,
    -- Widest a page is drawn, in columns, before zooming.
    max_width = 100,
    -- Pages rendered per Ghostscript run; each batch appears as soon as it is ready.
    chunk_size = 6,
    -- Ghostscript processes rendering at once.
    jobs = 3,
  },
  -- Previews in snacks.nvim's picker.
  picker = {
    enabled = true,
    -- Show the pages (scrollable) instead of the text.
    pages = true,
  },
  -- Cleanup of cached pages and edit backups, run shortly after startup.
  -- :DocviewClearCache runs it on demand; :DocviewClearCache! also deletes all of the cache that isn't in use.
  cache = {
    auto_clean = true,
    -- Documents not opened (or previewed) for this long.
    max_age_days = 30,
    -- Beyond this, the least recently used documents go first.
    max_size_mb = 1024,
    -- Sharper renders made while zoomed in.
    zoom_age_days = 1,
    -- Earlier versions of edited documents: the newest few per document, none older
    -- than the age limit.
    backups_keep = 20,
    backups_max_age_days = 90,
  },
  edit = {
    -- Show the real pages in a split while editing, refreshed on every save.
    preview = true,
    -- Keep the previous version in the history on every save ("save"), or only on the
    -- first save of each editing session ("session").
    backup = "save",
  },
  -- Buffer-local keymaps; set any to false to disable it.
  keymaps = {
    edit = "i",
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

-- The viewer and its converters are only needed once a document is opened; keeping them
-- in docview/view.lua means startup parses this file alone. These forwarders keep the
-- public API and its signatures exactly as they were.
local view

local function load()
  if not view then
    view = require("docview.view")
  end
  return view
end

local function forward(name)
  return function(...)
    return load()[name](...)
  end
end

for _, name in ipairs({
  "convert",
  "convert_async",
  "text_lines",
  "set_keymaps",
  "render",
  "open_external",
  "goto_page",
  "toggle",
  "reload",
  "info",
  "install_hint",
}) do
  M[name] = forward(name)
end

-- `docview.converters` stays available (health checks and setups use it), but is only
-- built when first asked for. Reads and whole-table writes go to the viewer's table, so
-- both `converters.ext = ...` and `converters = { ... }` affect conversion.
setmetatable(M, {
  __index = function(_, key)
    if key == "converters" then
      return load().converters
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

local group = vim.api.nvim_create_augroup("docview", { clear = true })

-- The picker hook needs docview/preview.lua, and installing it means requiring
-- snacks.picker.preview, which may be a failed search through 'runtimepath' at startup.
-- Hook it once snacks' picker previewer is loaded instead, before any preview can be drawn.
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
    -- Our place may have moved (a plugin prepended its own searcher), and only the
    -- searchers after this one have not been tried by require yet.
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
      -- Errors from another searcher must reach require as they would without us.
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

-- The bundled zip plugin also opens .docx/.xlsx/.pptx/.odt with BufReadCmd and would append
-- its archive listing to our buffer, so drop any other handler for the same patterns.
local function claim(patterns)
  local wanted = {}
  for _, p in ipairs(patterns) do
    wanted[p] = true
  end
  for _, au in ipairs(vim.api.nvim_get_autocmds({ event = "BufReadCmd" })) do
    if au.group ~= group and wanted[au.pattern] then
      if au.id then
        pcall(vim.api.nvim_del_autocmd, au.id)
      elseif au.group then
        -- Vimscript autocmds have no id; remove them by group and pattern instead.
        pcall(vim.api.nvim_clear_autocmds, { event = "BufReadCmd", group = au.group, pattern = au.pattern })
      end
    end
  end
end

function M.register()
  vim.api.nvim_clear_autocmds({ group = group })
  watch_snacks()
  vim.api.nvim_create_autocmd("FileType", {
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
  -- What other plugins (the zip one) handle, matched literally, so `claim` can drop it.
  local patterns = {}
  -- What opens documents. Extensions are often typed in mixed case (Report.Pdf), which
  -- the two literal patterns would miss on systems where file name matching is case-sensitive.
  local alternatives = {}
  for _, ext in ipairs(M.config.extensions) do
    local lower = ext:lower()
    patterns[#patterns + 1] = "*." .. lower
    patterns[#patterns + 1] = "*." .. ext:upper()
    local any = {}
    for i = 1, #lower do
      local char = lower:sub(i, i)
      local upper = char:upper()
      any[i] = char ~= upper and ("[" .. char .. upper .. "]") or char
    end
    alternatives[#alternatives + 1] = table.concat(any)
  end
  if #patterns == 0 then
    return
  end
  -- One pattern for all of them: every extra pattern costs about as much at startup.
  local file_pattern = #alternatives == 1 and ("*." .. alternatives[1])
    or ("*.{" .. table.concat(alternatives, ",") .. "}")
  claim(patterns)
  vim.api.nvim_create_autocmd("SourcePost", {
    group = group,
    pattern = "*zipPlugin.vim",
    desc = "docview: take documents back from the zip plugin",
    callback = function()
      claim(patterns)
    end,
  })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = file_pattern,
    desc = "docview: render documents",
    callback = function(ev)
      claim(patterns)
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
