if vim.g.loaded_docview then
  return
end
vim.g.loaded_docview = true

-- Autocmds are cheap; the converters are only required when a document is opened.
require("docview").register()

vim.api.nvim_create_user_command("DocviewOpen", function()
  require("docview").open_external()
end, { desc = "Open the current document in its default application" })

vim.api.nvim_create_user_command("DocviewReload", function()
  require("docview").reload()
end, { desc = "Re-convert the current document" })

vim.api.nvim_create_user_command("DocviewInfo", function()
  require("docview").info()
end, { desc = "Show which converter rendered the current document" })

vim.api.nvim_create_user_command("DocviewEdit", function()
  require("docview.edit").start(0)
end, { desc = "Edit the current document as Markdown (Word, ODT, RTF) or CSV (Excel)" })

vim.api.nvim_create_user_command("DocviewHistory", function(o)
  require("docview.history").pick(o.args)
end, { nargs = "?", complete = "file", desc = "Earlier versions of a document: open, compare or restore them" })

vim.api.nvim_create_user_command("DocviewToggle", function()
  require("docview").toggle()
end, { desc = "Switch between page images and text" })

vim.api.nvim_create_user_command("DocviewCleanCache", function()
  require("docview.cache").prune(function(report)
    vim.notify("docview: " .. require("docview.cache").describe(report))
  end)
end, { desc = "Remove old cached pages and backups now (also runs after startup)" })

-- After setup() has run, and once Neovim has settled, so startup isn't slowed.
vim.defer_fn(function()
  if require("docview").config.cache.auto_clean then
    require("docview.cache").prune()
  end
end, 5000)

vim.api.nvim_create_user_command("DocviewClearCache", function()
  local cache = require("docview.cache")
  cache.clear(function(report, kept)
    local msg = ("docview: cleared %s (%s)"):format(vim.fn.fnamemodify(cache.root(), ":~"), cache.describe(report))
    if kept > 0 then
      msg = msg .. ("; kept %d in use (documents on screen or being edited)"):format(kept)
    end
    vim.notify(msg)
  end)
end, { desc = "Delete cached page images and converted PDFs, except those in use" })
