-- Shared input and "effective decoration" capture for the styling equivalence test.
-- The golden fixture (style_golden.lua) is generated from 7987b33 with this same file,
-- so a representation change (merging marks) can't make it fail: only what the editor
-- would draw counts.
local M = {}

function M.input()
  return {
    "# Heading *one*",
    "",
    "A paragraph with **bold**, *italic*, `code`, [link](https://example.com) and an entity &#x4E2D;.",
    "",
    "| Name | Value | Notes |",
    "|:-----|------:|:-----:|",
    "| 中文 | **1** | `x` 中 |",
    "| 汉字 | 2 | [l](https://e.co) |",
    "",
    "```lua",
    "local x = 1",
    "```",
    "",
    "> [!NOTE]",
    "> quoted **text**",
    "",
    "- [x] done",
    "- [ ] to do",
    "",
    "~~~",
    "a **b**",
    "~~~",
    "## Heading **bold**   ",
    "",
    "Ends with **bold**   ",
    "",
    "A [link](https://e.co)   ",
    "",
    "`code`   ",
    "",
    "- [x] **done**   ",
    "",
    "> [!NOTE]",
    "> **quoted**   ",
    "",
    "| Name | Value |",
    "| --- | --- |",
    "| **a**   | `b` |",
    "| [l](https://e.co)   | c   |",
    "",
    "hard break **bold**  ",
    "next line",
    "",
    "# Attr **head** {#id}   ",
    "",
    "```",
    "local x = 1   ",
    "   ",
    "```",
    "",
    "    indented code   ",
  }
end

local function sorted(list)
  table.sort(list, function(a, b)
    return vim.inspect(a) < vim.inspect(b)
  end)
  return list
end

-- What is actually drawn: per byte a conceal and the full stack of highlights covering it
-- (lowest priority first, later marks after equal priorities; a group that is applied again
-- later makes its earlier occurrence irrelevant), plus the virtual text/lines, line
-- highlights and signs. Concealing a byte with itself is not a conceal (it is how the old
-- code coloured text without changing it).
function M.capture(style, mode, lines)
  -- The legacy golden is for the plain Markdown rendering of 7987b33, without the
  -- Obsidian reading-view additions (headings spacing etc.).
  local docview = require("docview")
  local markdown = docview.config.markdown
  local previous
  if markdown then
    previous = markdown.obsidian
    markdown.obsidian = false
  else
    docview.config.markdown = { obsidian = false }
  end
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local columns = vim.o.columns
  local rows = vim.o.lines
  vim.o.columns, vim.o.lines = 60, 24
  if mode == "show" then
    style.show(buf, lines, true)
  else
    style.edit(buf)
  end
  local shown = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local cells, line_hl, virt_text, virt_lines, signs = {}, {}, {}, {}, {}
  local best = {}
  local function cell(row, col)
    best[row] = best[row] or {}
    best[row][col] = best[row][col] or { hl = {} }
    return best[row][col]
  end
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, style.ns, 0, -1, { details = true })) do
    local id, row, col, d = mark[1], mark[2], mark[3], mark[4]
    local last = d.end_col or (col + 1)
    if last <= col then
      last = col + 1
    end
    local source = shown[row + 1] or ""
    if d.conceal ~= nil then
      local same = d.conceal ~= "" and source:sub(col + 1, last) == d.conceal
      if not same then
        for c = col, last - 1 do
          local at = cell(row, c)
          if not at.conceal_priority or (d.priority or 0) >= at.conceal_priority then
            at.conceal, at.conceal_priority = d.conceal, d.priority or 0
          end
        end
      end
    end
    if d.hl_group then
      for c = col, last - 1 do
        table.insert(cell(row, c).hl, { hl = d.hl_group, priority = d.priority or 0, id = id })
      end
    end
    if d.line_hl_group then
      line_hl[#line_hl + 1] = { row = row, hl = d.line_hl_group, priority = d.priority or 0 }
    end
    if d.virt_text then
      virt_text[#virt_text + 1] = {
        row = row,
        col = col,
        pos = d.virt_text_pos,
        win_col = d.virt_text_win_col,
        priority = d.priority or 0,
        chunks = d.virt_text,
      }
    end
    if d.virt_lines then
      virt_lines[#virt_lines + 1] = {
        row = row,
        above = d.virt_lines_above or false,
        priority = d.priority or 0,
        lines = d.virt_lines,
      }
    end
    if d.sign_text then
      signs[#signs + 1] = { row = row, text = d.sign_text, hl = d.sign_hl_group }
    end
  end
  local flat = {}
  for row, cols in pairs(best) do
    for col, at in pairs(cols) do
      -- Neovim draws higher priorities last; at equal priority, later-created marks (higher
      -- ids) come last too. A group applied again later overrides its earlier application.
      table.sort(at.hl, function(a, b)
        if a.priority ~= b.priority then
          return a.priority < b.priority
        end
        return a.id < b.id
      end)
      local seen, stack = {}, {}
      for i = #at.hl, 1, -1 do
        local h = at.hl[i]
        if not seen[h.hl] then
          seen[h.hl] = true
          table.insert(stack, 1, { hl = h.hl, priority = h.priority })
        end
      end
      if #stack > 0 then
        flat[#flat + 1] = { row = row, col = col, conceal = at.conceal, stack = stack }
      end
    end
  end
  style.stop(buf)
  vim.o.columns, vim.o.lines = columns, rows
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  if markdown then
    markdown.obsidian = previous
  else
    docview.config.markdown = nil
  end
  return {
    lines = shown,
    cells = sorted(flat),
    line_hl = sorted(line_hl),
    virt_text = sorted(virt_text),
    virt_lines = sorted(virt_lines),
    signs = sorted(signs),
  }
end

return M
