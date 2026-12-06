-- Manual equivalence fuzz for markdown.obsidian = false against 64b68bc.
--   DOCVIEW_ROOT=/path/to/clean/64b68bc nvim --headless -u NONE -l tests/fuzz_obsidian_off.lua
-- Both runs print one hash; the same seed gives the same documents, so equal hashes mean no
-- difference in lines, marks or edit-mode extmarks.
vim.opt.rtp:prepend(assert(vim.env.DOCVIEW_ROOT, "set DOCVIEW_ROOT"))
vim.o.columns = 100
vim.o.lines = 40
local markdown = require("docview.markdown")
local style = require("docview.style")
local docview = require("docview")
if docview.config.markdown then
  docview.config.markdown.obsidian = false
end
local docs = tonumber(vim.env.FUZZ_RENDER or "120000")
local edits = tonumber(vim.env.FUZZ_EDIT or "20000")
local seed = 20251206
local function rnd(n)
  seed = (seed * 48271) % 2147483647
  return seed % n
end
local atoms = {
  "#", "##", "### ", "*", "**", "_", "__", "~~", "[", "]", "[[", "]]", "(", ")", "`", "|", ">",
  "> [!note]", "---", "!", ":", " ", "  ", "\n", "0", "1", "12", "a", "b", "word", "é", "日",
  "😀", "\204\129", "#tag", "#123", "#2024x", "[[A]]", "[[A|B]]", "![[x]]", "[a](b)", "**a#b**",
  "| a | b |", "|---|---|", "+---+---+", "```", "~~~", "\t", "\\#", "&amp;", "<a href=\"#x\">",
  "\r", "\239\187\191---",
}
local function doc()
  local lines, n = {}, 1 + rnd(8)
  for i = 1, n do
    local parts = {}
    for _ = 1, rnd(10) do
      parts[#parts + 1] = atoms[rnd(#atoms) + 1]
    end
    lines[i] = table.concat(parts)
  end
  if rnd(10) == 0 then
    lines[1] = "\239\187\191" .. lines[1]
  end
  for i = 1, #lines do
    if rnd(6) == 0 then
      lines[i] = lines[i] .. "\r"
    end
  end
  return lines
end
local hashes = {}
for i = 1, docs do
  local width = ({ 20, 40, 60 })[rnd(3) + 1]
  local out, marks, src, headings = markdown.render(doc(), { width = width, reflow = rnd(2) == 0, obsidian = false })
  local h = vim.fn.sha256(table.concat(out, "\n") .. vim.inspect({ marks, src, headings }))
  hashes[#hashes + 1] = h
  if vim.env.FUZZ_PER_DOC then
    print("render " .. i .. " " .. h)
  end
end
if edits > 0 then
  local buf = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_set_current_buf(buf)
  for i = 1, edits do
    vim.bo[buf].modifiable = true
    local text = table.concat(doc(), "\n")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
    style.edit(buf)
    local mk = {}
    local at = tonumber(vim.env.FUZZ_AT or "")
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, style.ns, 0, -1, { details = true })) do
      local d = m[4]
      mk[#mk + 1] = table.concat({ m[1], m[2], m[3], d.end_col or -1, d.conceal or "", d.hl_group or "",
        d.url or "", d.virt_text and "vt" or "", d.virt_lines and "vl" or "", d.line_hl_group or "" }, ":")
      if at == i then
        print("mark " .. mk[#mk])
      end
    end
    if at == i then
      print("lines " .. vim.inspect(vim.api.nvim_buf_get_lines(buf, 0, -1, false)))
    end
    table.sort(mk)
    local h = vim.fn.sha256(table.concat(mk, "\n"))
    hashes[#hashes + 1] = h
    if vim.env.FUZZ_PER_DOC then
      print("edit " .. i .. " " .. h)
    end
  end
end
print(("docs=%d edits=%d hash=%s"):format(docs, edits, vim.fn.sha256(table.concat(hashes, "\n"))))
