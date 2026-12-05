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
  }
end

local function sorted(list)
  table.sort(list, function(a, b)
    return vim.inspect(a) < vim.inspect(b)
  end)
  return list
end

-- What is actually drawn: per byte a conceal and the highest-priority highlight, plus the
-- virtual text/lines, line highlights and signs. Concealing a byte with itself is not a
-- conceal (it is how the old code coloured text without changing it).
function M.capture(style, mode, lines)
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
    best[row][col] = best[row][col] or {}
    return best[row][col]
  end
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, style.ns, 0, -1, { details = true })) do
    local row, col, d = mark[2], mark[3], mark[4]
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
        local at = cell(row, c)
        if not at.hl_priority or (d.priority or 0) >= at.hl_priority then
          at.hl, at.hl_priority = d.hl_group, d.priority or 0
        end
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
      flat[#flat + 1] = { row = row, col = col, conceal = at.conceal, hl = at.hl }
    end
  end
  style.stop(buf)
  vim.o.columns, vim.o.lines = columns, rows
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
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
