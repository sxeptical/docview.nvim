if vim.g.loaded_docview then
  return
end
vim.g.loaded_docview = true

-- Autocmds are cheap; the converters are only required when a document is opened.
require("docview").register()

vim.api.nvim_create_user_command("DocviewOpen", "lua require('docview').open_external()", { desc = "Open the current document in its default application" })
vim.api.nvim_create_user_command("DocviewReload", "lua require('docview').reload()", { desc = "Re-convert the current document" })
vim.api.nvim_create_user_command("DocviewInfo", "lua require('docview').info()", { desc = "Show which converter rendered the current document" })
vim.api.nvim_create_user_command("DocviewEdit", "lua require('docview.edit').start(0)", { desc = "Edit the current document as Markdown (Word, ODT, RTF) or CSV (Excel)" })
vim.api.nvim_create_user_command("DocviewHistory", "lua require('docview.history').pick(<q-args>)", { nargs = "?", complete = "file", desc = "Earlier versions of a document: open, compare or restore them" })
vim.api.nvim_create_user_command("DocviewToggle", "lua require('docview').toggle()", { desc = "Switch between page images and text" })
vim.api.nvim_create_user_command("DocviewPage", "lua require('docview').goto_page(({<f-args>})[1])", { nargs = "?", desc = "Go to a page of the current document; without a number, it asks for one" })
vim.api.nvim_create_user_command("DocviewClearCache", "lua require('docview').clear_cache(\"<bang>\" == \"!\")", { bang = true, desc = "Clean up old cached pages and backups now; with ! delete all cached pages not in use" })
vim.api.nvim_create_user_command("DocviewCleanCache", "lua vim.notify(\"docview: :DocviewCleanCache is now :DocviewClearCache\", vim.log.levels.WARN); require('docview').clear_cache(false)", { desc = "Deprecated: use :DocviewClearCache" })

-- After setup() has run, and once Neovim has settled, so startup isn't slowed.
vim.defer_fn(function()
  if require("docview").config.cache.auto_clean then
    require("docview.cache").prune()
  end
end, 5000)
