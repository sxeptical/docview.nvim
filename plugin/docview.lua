if vim.g.loaded_docview then
  return
end
vim.g.loaded_docview = true

-- Autocmds are cheap; the converters are only required when a document is opened.
require("docview").register()

local cmd = vim.api.nvim_create_user_command

cmd("DocviewOpen", function()
  require("docview").open_external()
end, { desc = "Open the current document in its default application" })

cmd("DocviewReload", function()
  require("docview").reload()
end, { desc = "Re-convert the current document" })

cmd("DocviewInfo", function()
  require("docview").info()
end, { desc = "Show which converter rendered the current document" })

cmd("DocviewEdit", function()
  require("docview.edit").start(0)
end, { desc = "Edit the current document as Markdown (Word, ODT, RTF) or CSV (Excel)" })

cmd("DocviewForm", function()
  require("docview.form").open()
end, { desc = "Fill PDF form fields (needs darkline)" })

cmd("DocviewHistory", function(o)
  require("docview.history").pick(o.args)
end, { nargs = "?", complete = "file", desc = "Earlier versions of a document: open, compare or restore them" })

cmd("DocviewToggle", function()
  require("docview").toggle()
end, { desc = "Switch between page images and text" })

cmd("DocviewPage", function(o)
  require("docview").goto_page(o.fargs[1])
end, { nargs = "?", desc = "Go to a page of the current document; without a number, it asks for one" })

-- Without !, the cleanup that runs after startup; with !, that and then everything else not in use.
local function clear_cache(bang)
  local cache = require("docview.cache")
  cache.prune(function(pruned)
    if not bang then
      if pruned then
        vim.notify("docview: " .. cache.describe(pruned))
      end
      return
    end
    cache.clear(function(report, kept)
      if pruned then
        for k, v in pairs(pruned) do
          report[k] = report[k] + v
        end
      end
      local msg = ("docview: cleared %s (%s)"):format(vim.fn.fnamemodify(cache.root(), ":~"), cache.describe(report))
      if kept > 0 then
        msg = msg .. ("; kept %d in use (documents on screen or being edited)"):format(kept)
      end
      vim.notify(msg)
    end)
  end)
end

cmd("DocviewClearCache", function(o)
  clear_cache(o.bang)
end, { bang = true, desc = "Clean up old cached pages and backups now; with ! delete all cached pages not in use" })

-- The old name of :DocviewClearCache without !.
cmd("DocviewCleanCache", function()
  vim.notify("docview: :DocviewCleanCache is now :DocviewClearCache", vim.log.levels.WARN)
  clear_cache(false)
end, { desc = "Deprecated: use :DocviewClearCache" })

-- After setup() has run, and once Neovim has settled, so startup isn't slowed.
vim.defer_fn(function()
  if require("docview").config.cache.auto_clean then
    require("docview.cache").prune()
  end
end, 5000)
