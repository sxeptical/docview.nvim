local markdown = require("docview.markdown")

local function render(text, width, reflow)
  return (markdown.render(vim.split(vim.trim(text), "\n"), { width = width or 80, reflow = reflow ~= false }))
end

local function shown(text, opts)
  return table.concat(vim.tbl_map(function(tok)
    return tok.text
  end, markdown.inline(text, opts)))
end

test("inline markup goes, text that looks like it stays", function()
  eq("bold, italic, both, gone, code", shown("**bold**, *italic*, ***both***, ~~gone~~, `code`"))
  eq("a link and me@x.org", shown('a [link](https://x.org/a_(b) "title") and <me@x.org>'))
  eq("[image: A *] [image]", shown("![A \\*](a.png) ![](b.png)"))
  eq("note[1]", shown("note[^1]"))
  eq("snake_case_name 2 * 3 * 4 [TBD] a < b & c", shown("snake_case_name 2 * 3 * 4 \\[TBD\\] a \\< b &amp; c"))
  eq("$a*b*c$ costs $5 and $6", shown("$a*b*c$ costs $5 and $6"))
  eq("* not closed and [brackets] and `tick", shown("* not closed and [brackets] and `tick"))
end)

test("a closing parenthesis in a link title does not end the link", function()
  eq("a link here", shown('a [link](u "title ) with ( paren") here'))
  eq("a link here", shown("a [link](u 'title ) with ( paren') here"))
  eq("a link here", shown('a [link](u "title \\" ) here") here'))
end)

test("a quote in a link address is not a title", function()
  eq("a link here", shown("a [link](https://example.com/it's) here"))
  eq("a link here", shown('a [link](<https://example.com/it"s>) here'))
end)

test("a run of markers can close one span and open the next", function()
  eq("ab", shown("**a***b*"))
  eq("ab", shown("***a**b*"))
  eq("a bolditalic", shown("a **bold***italic*"))
  eq("bolditalic", shown("**bold***italic*"))
end)

test("tokens cover the source without gaps", function()
  local src = "A **b *c* [d](e)** `f` \\* &lt; <g:h> ![i](j){width=1} [^k]"
  for _, opts in ipairs({ {}, { edit = true }, { edit = true, treesitter = true } }) do
    local at = 1
    for _, tok in ipairs(markdown.inline(src, opts)) do
      eq(at, tok.s)
      at = tok.e + 1
    end
    eq(#src + 1, at)
  end
end)

test("markup and wide characters in cells don't move the columns", function()
  eq({
    "╭──────────┬───────┬───────╮",
    "│ Item     │ Price │ Notes │",
    "├──────────┼───────┼───────┤",
    "│ Apple    │  1.20 │ shop  │",
    "│ 北京市场 │ 12.50 │ a | b │",
    "╰──────────┴───────┴───────╯",
  }, render([[
| Item | Price | Notes |
|:--|--:|:-:|
| **Apple** | 1.20 | [shop](https://example.com/a/long/address) |
| 北京市场 | 12.50 | a \| b |]]))
end)

test("a table wider than the window wraps in its cells", function()
  local out = render("| Feature | Description |\n|---|---|\n| Wide | one two three four five six |\n| Short | ok |", 30)
  eq({
    "╭─────────┬───────────────╮",
    "│ Feature │ Description   │",
    "╞═════════╪═══════════════╡",
    "│ Wide    │ one two three │",
    "│         │ four five six │",
    "├─────────┼───────────────┤",
    "│ Short   │ ok            │",
    "╰─────────┴───────────────╯",
  }, out)
end)

test("grid tables hold paragraphs and lists", function()
  eq({
    "╭───────┬─────────╮",
    "│ Name  │ Steps   │",
    "╞═══════╪═════════╡",
    "│ Multi │ First.  │",
    "│       │         │",
    "│       │ Second. │",
    "├───────┼─────────┤",
    "│ List  │ • one   │",
    "│       │ • two   │",
    "╰───────┴─────────╯",
  }, render([[
+----------+---------------+
| Name     | Steps         |
+==========+===============+
| Multi    | First.        |
|          |               |
|          | Second.       |
+----------+---------------+
| List     | - one         |
|          | - two         |
+----------+---------------+]]))
end)

test("a grid table of only rules keeps its frame", function()
  eq({ "╭───┬───╮", "╰───┴───╯" }, render("+---+---+\n+---+---+"))
end)

test("merged cells keep their place", function()
  eq({
    "╭──────┬───────╮",
    "│ A    │ Both  │",
    "╞══════╪═══╤═══╡",
    "│ tall │ 1 │ 2 │",
    "│      ├───┼───┤",
    "│      │ 3 │ 4 │",
    "├──────┴───┴───┤",
    "│ all          │",
    "╰──────────────╯",
  }, render([[
+------+-------+
| A    | Both  |
+======+===+===+
| tall | 1 | 2 |
|      +---+---+
|      | 3 | 4 |
+------+---+---+
| all          |
+--------------+]]))
end)

test("horizontal rules keep their old limits", function()
  for _, line in ipairs({ "---", "- - -", "   ***", "_\t_\r_", "*  *\t*" }) do
    truthy(markdown.is_rule(line), line)
  end
  for _, line in ipairs({ "", "--", "-*-", "    ---", "\t---", " -a-", "--- x" }) do
    eq(false, markdown.is_rule(line), line)
  end
end)

test("a list item with no text keeps its bullet", function()
  eq({ "•" }, render("-"))
  eq({ "•", "• next" }, render("-\n- next"))
end)

test("a footnote definition with no text keeps its label", function()
  eq({ "[1]" }, render("[^1]:"))
end)

test("tables without a separator or with an empty header have no header", function()
  local expected = { "╭───┬───╮", "│ a │ b │", "│ c │ d │", "╰───┴───╯" }
  eq(expected, render("| a | b |\n| c | d |"))
  eq(expected, render("|   |   |\n|---|---|\n| a | b |\n| c | d |"))
end)

test("line breaks are kept unless the converter only wrapped", function()
  eq({ "one two", "three" }, render("one\ntwo\\\nthree"))
  eq({ "one", "two" }, render("one\ntwo", 80, false))
  -- A sheet's rows are lined up already.
  eq({ "a   │ *b*" }, render("a   │ *b*", 80, false))
end)

test("headings, lists, quotes, notes and code", function()
  local out, _, src, headings = markdown.render({
    "# Title *here*", "", "- one", "  - two", "    more", "", "1.  first", "", "> quoted", "> text", "", "    code | *here*",
    "", "[^1]: A note.",
  }, { width = 40, reflow = true })
  eq({
    "Title here", "━━━━━━━━━━", "", "• one", "  ◦ two more", "", "1. first", "", "▌ quoted text", "", "    code | *here*", "",
    "[1] A note.",
  }, out)
  eq(true, headings[1])
  eq(false, headings[2])
  eq(9, src[9])
end)

test("words longer than the width are cut, and CJK text wraps anywhere", function()
  eq({ "a", "aaaaaaaaaaaaaaaaaaaa", "aaaaa" }, render("a " .. ("a"):rep(25), 20))
  eq({ ("北"):rep(10), "北北" }, render(("北"):rep(12), 20))
end)

test("prompts go before commands, not comments, output or scripts", function()
  local function prompts(code, language)
    local found = markdown.prompts(vim.split(code, "\n"), language or "bash")
    return found and vim.tbl_map(function(p)
      return p and p.typed or false
    end, found)
  end
  eq({ false, 0, 0, false, false }, prompts("# it's set up once\nmake\nrun -a \\\n  -b\n"))
  eq({ 2, false, 2 }, prompts("$ ls\na.txt\n$ pwd", "console"))
  eq(nil, prompts("for f in *; do\n  x\ndone"))
  eq(nil, prompts("#!/bin/sh\nls"))
  eq(nil, prompts("cat <<EOF\nhi\nEOF"))
  eq(nil, prompts("echo 'one\ntwo'"))
  eq({ 0 }, prompts('git commit -m "it\'s done"'))
  eq(nil, prompts("print(1)", "python"))
end)

-- Rendering this fixture must not change while the layout code is made faster.
test("markdown layout of a medium document", function()
  local lines = {
    "# Overview of *markup* and `code`",
    "",
    "Intro paragraph with **bold**, *italic*, ***both***, ~~gone~~, a [link](https://example.com/a_(b) \"t (x)\") and an image ![alt `x`](p.png).",
    "",
    "## Lists",
    "",
    "- first item with [ref](https://example.com)",
    "  - nested item 日本語 and 東京",
    "    - deeper item",
    "",
    "1. ordered one",
    "2. ordered two",
    "",
    "> quoted **text** with `code`",
    ">",
    "> second line",
    "",
    "```lua",
    "local x = 1 -- comment",
    "print(\"日本語\")",
    "```",
    "",
    "| Name | Value | Notes |",
    "|:-----|------:|:-----:|",
    "| apples | 12.50 | **fresh** |",
    "| 北京 | 3 | a \\| b |",
    "",
    "+------+-------+",
    "| A    | B     |",
    "+======+=======+",
    "| 1    | two   |",
    "|      | three |",
    "+------+-------+",
    "",
    "[^1]: A footnote with `code`.",
    "",
    "Setext heading",
    "--------------",
    "",
    "Final paragraph with CJK 日本語 and a long word xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.",
  }
  local function rendered(opts)
    return table.concat(markdown.render(lines, opts), "\n")
  end
  local wide = [==[
Overview of markup and code
━━━━━━━━━━━━━━━━━━━━━━━━━━━

Intro paragraph with bold, italic, both, gone, a link and an
image [image: alt x].

Lists
─────

• first item with ref
  ◦ nested item 日本語 and 東京
    ▪ deeper item

1. ordered one
2. ordered two

▌ quoted text with code
▌
▌ second line

local x = 1 -- comment
print("日本語")

╭────────┬───────┬───────╮
│ Name   │ Value │ Notes │
├────────┼───────┼───────┤
│ apples │ 12.50 │ fresh │
│ 北京   │     3 │ a | b │
╰────────┴───────┴───────╯

╭───┬───────────╮
│ A │ B         │
├───┼───────────┤
│ 1 │ two three │
╰───┴───────────╯

[1] A footnote with code.

Setext heading
──────────────

Final paragraph with CJK 日本語 and a long word
xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.
]==]
  local narrow = [==[
Overview of markup and code
━━━━━━━━━━━━━━━━━━━━━━━━━━━

Intro paragraph with bold,
italic, both, gone, a link and
an image [image: alt x].

Lists
─────

• first item with ref
  ◦ nested item 日本語 and 東
    京
    ▪ deeper item

1. ordered one
2. ordered two

▌ quoted text with code
▌
▌ second line

local x = 1 -- comment
print("日本語")

╭────────┬───────┬───────╮
│ Name   │ Value │ Notes │
├────────┼───────┼───────┤
│ apples │ 12.50 │ fresh │
│ 北京   │     3 │ a | b │
╰────────┴───────┴───────╯

╭───┬───────╮
│ A │ B     │
╞═══╪═══════╡
│ 1 │ two   │
│   │ three │
╰───┴───────╯

[1] A footnote with code.

Setext heading
──────────────

Final paragraph with CJK 日本
語 and a long word
xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
xxxxxxxxxx.
]==]
  eq(wide, rendered({ width = 60, reflow = true }) .. "\n")
  eq(narrow, rendered({ width = 30, reflow = false }) .. "\n")
  -- With the Obsidian reading view off the layout is byte-for-byte the 7987b33 one.
  eq(wide, rendered({ width = 60, reflow = true, obsidian = false }) .. "\n")
  eq(narrow, rendered({ width = 30, reflow = false, obsidian = false }) .. "\n")
end)

-- Obsidian reading view ----------------------------------------------------------------

local obsidian_note = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/fixtures/obsidian_note.lua")

local function rendered_groups(marks)
  local groups = {}
  for _, mark in ipairs(marks) do
    local row = mark[1] + 1
    local group = mark.line or mark.hl
    if group then
      groups[row] = groups[row] or {}
      groups[row][#groups[row] + 1] = group
    end
  end
  for row, list in pairs(groups) do
    table.sort(list)
    local unique = {}
    for _, group in ipairs(list) do
      if unique[#unique] ~= group then
        unique[#unique + 1] = group
      end
    end
    groups[row] = unique
  end
  return groups
end

test("Obsidian reading view of a note", function()
  local out, marks = markdown.render(obsidian_note.note, { width = 60, reflow = true })
  eq(obsidian_note.rendered, out)
  local groups = rendered_groups(marks)
  for row, expected in pairs(obsidian_note.groups) do
    eq(expected, groups[row], "highlight groups on line " .. row)
  end
end)

test("front matter is only a Properties panel at the top with a closing line", function()
  local out = render("---\ntitle: x\n  - not a list\n")
  truthy(table.concat(out, "\n"):find("Properties") == nil, "unterminated front matter")
  out = render("intro\n---\ntitle: x\n---\n")
  truthy(table.concat(out, "\n"):find("Properties") == nil, "front matter below line 1")
  out = render("---\n---\nbody")
  eq("Properties", out[1])
  eq("body", out[3])
end)

test("callout types, aliases, folding, custom titles and unknown types", function()
  local function first(lines)
    return (markdown.render(lines, { width = 60, reflow = true }))[1]
  end
  eq("✎ Note", first({ "> [!note]" }))
  eq("✎ Abstract", first({ "> [!abstract]" }))
  eq("✎ Summary", first({ "> [!summary]" }))
  eq("✎ Tldr", first({ "> [!TLDR]" }))
  eq("✦ Hint", first({ "> [!hint]-" }))
  eq("✦ Check", first({ "> [!check]+" }))
  eq("⚠ Faq", first({ "> [!faq]" }))
  eq("✗ Missing", first({ "> [!missing]" }))
  eq("✗ Bug", first({ "> [!bug]" }))
  eq("✦ Example", first({ "> [!example]" }))
  eq("✎ Cite", first({ "> [!cite]" }))
  eq("✦ Mine", first({ "> [!tip] Mine" }))
  eq("✎ Nonsense", first({ "> [!nonsense]" }))
  eq("✎ Mycustom", first({ "> [!mycustom]" }))
  eq("✎ Mine", first({ "> [!mycustom] Mine" }))
end)

test("a callout inside a list keeps its bullet", function()
  local out = render("- > [!tip]\n  > body")
  truthy(table.concat(out, "\n"):find("✦ Tip", 1, true), table.concat(out, "\n"))
  truthy(table.concat(out, "\n"):find("body", 1, true))
end)

test("wiki links and embeds show their display text, also in tables", function()
  eq("Alias and Note > Heading and img.png", shown("[[Note|Alias]] and [[Note#Heading]] and ![[img.png]]", { obsidian = true }))
  local out = render("| A | B |\n|---|---|\n| [[X|shown]] | ![[y.png]] |")
  truthy(table.concat(out, "\n"):find("shown", 1, true))
  truthy(table.concat(out, "\n"):find("y.png", 1, true))
  -- Edit mode hides the brackets exactly as it hides other markup.
  local toks = markdown.inline("[[Note|Alias]]", { edit = true, wiki = true })
  local texts = vim.tbl_map(function(tok) return tok.text end, toks)
  eq({ "", "Alias", "" }, texts)
  eq("DocviewWikiLink", toks[2].hl[1])
end)

test("inline tags follow Obsidian rules", function()
  eq("\194\160tag\194\160", shown("#tag", { obsidian = true }))
  eq("#123", shown("#123", { obsidian = true }))
  eq("C#", shown("C#", { obsidian = true }))
  eq("#code", shown("`#code`", { obsidian = true }))
  eq("https://e.co/#frag", shown("<https://e.co/#frag>", { obsidian = true }))
  eq("#x", shown("[#x](u)", { obsidian = true }))
  eq("\194\160a/b-c\194\160", shown("#a/b-c", { obsidian = true }))
end)

test("Nerd Font callout icons are configurable", function()
  local docview = require("docview")
  local before = docview.config.markdown.icons
  docview.config.markdown.icons = "nerd"
  local out = markdown.render({ "> [!tip]" }, { width = 60, reflow = true })
  docview.config.markdown.icons = before
  eq("\239\131\171 Tip", out[1])
end)

test("H1 and H2 are bold with blank space above, H3-H6 as before", function()
  local lines = { "# One", "text", "## Two", "more", "### Three", "more", "#### Four" }
  local out, marks = markdown.render(lines, { width = 60, reflow = true })
  eq({ "One", "━━━", "text", "", "Two", "───", "more", "Three", "more", "Four" }, out)
  local groups = rendered_groups(marks)
  truthy(vim.tbl_contains(groups[1], "DocviewHeadingBold"), "H1 bold")
  truthy(vim.tbl_contains(groups[5], "DocviewHeadingBold"), "H2 bold")
  truthy(not vim.tbl_contains(groups[8] or {}, "DocviewHeadingBold"), "H3 not bold")
  truthy(not vim.tbl_contains(groups[10] or {}, "DocviewHeadingBold"), "H4 not bold")
end)

test("heading space before: not at the top, never doubled, not after Properties", function()
  local function lines(l)
    return markdown.render(l, { width = 60, reflow = true })
  end
  eq("One", lines({ "# One" })[1])
  eq({ "text", "", "Two", "───" }, lines({ "text", "", "## Two" }))
  local front = lines({ "---", "title: x", "---", "## Two" })
  eq({ "Properties", "title  x", "", "Two", "───" }, front)
  eq({ "text", "Three" }, lines({ "text", "### Three" }))
end)

test("# is literal, never an emphasis delimiter", function()
  eq("see #todo in C# code", shown("see #todo in C# code", { obsidian = false }))
  eq({ "see #todo in C# code" }, markdown.render({ "see #todo in C# code" }, { width = 60, reflow = true, obsidian = false }))
  eq("see #todo in C#", shown("[see #todo in C#](u)", { obsidian = true }))
  eq("see #todo in C#", shown("[see #todo in C#](u)", { obsidian = false }))
end)

test("wiki tokens cover the source without gaps in edit mode", function()
  for _, src in ipairs({ "a ![[x.png]] b", "[[Note|Alias]] [[#H]]", "![[x|100]]" }) do
    local at = 1
    for _, tok in ipairs(markdown.inline(src, { edit = true, wiki = true })) do
      eq(at, tok.s)
      at = tok.e + 1
    end
    eq(#src + 1, at)
  end
end)

test("escaped pipes in a wiki link stay in one table cell; raw pipes split", function()
  eq({ "╭───────┬───╮", "│ A     │ B │", "├───────┼───┤", "│ shown │ c │", "╰───────┴───╯" },
    render("| A | B |\n|---|---|\n| [[X\\|shown]] | c |"))
  local raw = render("| A | B |\n|---|---|\n| [[X|shown]] | c |")
  truthy(select(2, raw[4]:gsub("│", "")) > 3, raw[4])
end)

test("tags may start with a digit unless they are all digits", function()
  eq("\194\1602024recap\194\160", shown("#2024recap", { obsidian = true }))
  eq("\194\160123abc\194\160", shown("#123abc", { obsidian = true }))
  eq("#123", shown("#123", { obsidian = true }))
end)

test("wiki links with only a heading, or an empty alias", function()
  eq("Heading and Note", shown("[[#Heading]] and [[Note|]]", { obsidian = true }))
end)

test("front matter: zero-indent lists, nested maps and lists, quotes", function()
  local out = markdown.render({ "---", "tags:", "- one", "- two", "author:", "  name: A", "  org: X", "items:", "  - a", "    - b", "---" }, { width = 60, reflow = true })
  eq("Properties", out[1])
  truthy(out[2]:find("one", 1, true) and out[2]:find("two", 1, true), vim.inspect(out))
  truthy(vim.tbl_contains(out, "author  name: A  org: X"), vim.inspect(out))
  truthy(vim.tbl_contains(out, "items   a  b"), vim.inspect(out))
  truthy(not vim.tbl_contains(out, "org  X"), "nested map is not a key")
  eq("A B", markdown.render({ "---", 'title: "A B"', "---" }, { width = 60, reflow = true })[2]:gsub("^title%s+", ""):gsub("^\"", ""):gsub("\"$", ""))
end)

test("a top --- block that is not YAML stays Markdown", function()
  local out = render("---\nHello world\n---\n")
  truthy(not vim.tbl_contains(out, "Properties"), vim.inspect(out))
  truthy(table.concat(out, "\n"):find("Hello world", 1, true))
  truthy(not out[1]:find("[^─]"), out[1])
end)

test("properties and callout titles wrap at the window width", function()
  local out = markdown.render({
    "---", "aliases:", "  - a very long alias value that has to wrap somewhere", "tags:", "  - averylongtagname", "---",
    "> [!tip] A callout title that is much longer than forty columns",
  }, { width = 40, reflow = true })
  for _, line in ipairs(out) do
    truthy(vim.fn.strdisplaywidth(line) <= 40, line)
  end
  truthy(table.concat(out, "\n"):find("averylongtagname", 1, true))
end)

test("indented code that looks like a callout stays code", function()
  local out = markdown.render({ "text", "", "    > [!tip]" }, { width = 60, reflow = false })
  truthy(not table.concat(out, "\n"):find("✦", 1, true), vim.inspect(out))
  truthy(table.concat(out, "\n"):find("> [!tip]", 1, true))
end)

test("a single [ is never a wiki link opener", function()
  eq("docs then ]]", shown("[docs](https://example.com) then ]]"))
  eq({ "a c" }, render("[a](b) [[c]]"))
  eq({ "Read the docs and then see Other note for more." },
    render("Read the [docs](https://example.com) and then see [[Other note]] for more."))
  eq("a[i] followed by ]] here.", shown("a[i] followed by ]] here."))
  eq("A note[1] and ]].", shown("A note[^1] and ]]."))
end)

test("front matter needs a key before list items", function()
  local out = render("---\n- alpha\n- beta\n---\nbody text")
  truthy(not vim.tbl_contains(out, "Properties"), vim.inspect(out))
  local all = table.concat(out, "\n")
  truthy(all:find("alpha", 1, true) and all:find("beta", 1, true) and all:find("body text", 1, true), all)
  out = render("---\n  - a\ntitle: x\n---\nbody")
  truthy(not vim.tbl_contains(out, "Properties"), vim.inspect(out))
  truthy(table.concat(out, "\n"):find("a", 1, true))
end)

test("property values use the normal wrapping for CJK, emoji and long words", function()
  local lines = {
    "---",
    "title: 这是一个很长很长的中文标题值需要换行显示干净",
    "url: https://example.com/a/very/long/address/that/never/ends/and/keeps/going",
    "emoji: 😀😀😀😀😀😀😀😀😀😀😀😀",
    "averyveryverylongpropertykeynamethatdoesnotfit: x",
    "---",
  }
  for _, width in ipairs({ 20, 40, 60 }) do
    for _, line in ipairs(markdown.render(lines, { width = width, reflow = true })) do
      truthy(vim.fn.strdisplaywidth(line) <= width, ("width %d: %q (%d)"):format(width, line, vim.fn.strdisplaywidth(line)))
    end
  end
end)

test("a callout directly after another is not swallowed", function()
  local out = markdown.render({ "> [!note] First", "> body one", "> [!tip] Second", "> body two" }, { width = 60, reflow = true })
  local all = table.concat(out, "\n")
  truthy(all:find("First", 1, true) and all:find("Second", 1, true), all)
  truthy(not all:find("[!tip]", 1, true), all)
  truthy(all:find("body one", 1, true) and all:find("body two", 1, true), all)
end)

test("YAML block scalars, comments, flow lists and escapes", function()
  local literal = markdown.render({ "---", "description: |", "  line one", "  line two", "---" }, { width = 60, reflow = true })
  truthy(not table.concat(literal, "\n"):find("|", 1, true))
  truthy(vim.tbl_contains(literal, "description  line one"), vim.inspect(literal))
  truthy(vim.tbl_contains(literal, "             line two"), vim.inspect(literal))

  local folded = markdown.render({ "---", "description: >-", "  line one", "  line two", "---" }, { width = 60, reflow = true })
  truthy(vim.tbl_contains(folded, "description  line one line two"), vim.inspect(folded))

  local comments = markdown.render({ "---", "title: x # c", "tags: # only a comment", 'note: "a # b"', "---" }, { width = 60, reflow = true })
  truthy(vim.tbl_contains(comments, "title  x"), vim.inspect(comments))
  truthy(vim.tbl_contains(comments, "note   a # b"), vim.inspect(comments))
  truthy(not table.concat(comments, "\n"):find("only a comment", 1, true))

  local flow = markdown.render({ "---", 'tags: ["a,b", c]', "---" }, { width = 60, reflow = true })
  truthy(flow[2]:find("\194\160a,b\194\160", 1, true), flow[2])
  truthy(flow[2]:find("\194\160c\194\160", 1, true), flow[2])

  local escapes = markdown.render({ "---", 'title: "a\\nb"', "other: 'it''s'", "tab: \"x\\ty\"", "---" }, { width = 60, reflow = true })
  local all = table.concat(escapes, "\n")
  truthy(all:find("it's", 1, true), all)
  truthy(all:find("x", 1, true) and all:find("y", 1, true), all)
  truthy(all:find("a", 1, true) and all:find("b", 1, true), all)
end)

test("front matter accepts CRLF, a BOM and spaces on the delimiters", function()
  local out = markdown.render({ "---\r", "title: x\r", "---\r", "body\r" }, { width = 60, reflow = true })
  eq({ "Properties", "title  x", "", "body" }, out)
  eq({ "Properties", "title  x", "", "body" }, markdown.render({ "\239\187\191---", "title: x", "---", "body" }, { width = 60, reflow = true }))
  eq({ "Properties", "title  x", "", "body" }, markdown.render({ "--- ", "title: x", "--- ", "body" }, { width = 60, reflow = true }))
  truthy(not table.concat(out, "\n"):find("\r", 1, true))
end)

test("obsidian=false reproduces 64b68bc exactly for # inputs", function()
  local out, marks = markdown.render({ "**a#b**" }, { width = 60, reflow = true, obsidian = false })
  eq({ "a#b" }, out)
  local hl = {}
  for _, m in ipairs(marks) do
    if m.hl then hl[#hl + 1] = m end
  end
  eq(1, #hl)
  eq({ 0, 0, 3, hl = "@markup.strong", priority = 101 }, hl[1])

  eq({ "aaaaaaaaaaaaaaaaaae\204\129", "#b" },
    markdown.render({ "aaaaaaaaaaaaaaaaaae\204\129#b" }, { width = 20, reflow = true, obsidian = false }))
  eq({ "╭───┬───────┬──────╮", "│   │ ####: │ note │", "│   │       │ ]    │", "╰───┴───────┴──────╯" },
    markdown.render({ "||####:|note]|" }, { width = 20, reflow = true, obsidian = false }))
end)

test("tags follow Obsidian's character rules and exclude HTML", function()
  eq("\194\160tag😀\194\160", shown("#tag😀", { obsidian = true }))
  eq("\194\1602024-01\194\160", shown("#2024-01", { obsidian = true }))
  eq("\194\160123-456\194\160", shown("#123-456", { obsidian = true }))
  eq("\194\160123_456\194\160", shown("#123_456", { obsidian = true }))
  eq("#123", shown("#123", { obsidian = true }))
  eq("#- #_ #/", shown("#- #_ #/", { obsidian = true }))
  eq('<a href="#x">', shown('<a href="#x">', { obsidian = true }))
  eq("\194\160tag\194\160.", shown("#tag.", { obsidian = true }))
  eq("\194\160tag\194\160,", shown("#tag,", { obsidian = true }))
end)

test("front matter is only the document's top, not inside quotes or callouts", function()
  local quote = markdown.render({ "> ---", "> title: x", "> ---" }, { width = 60, reflow = true })
  truthy(not vim.tbl_contains(quote, "Properties"), vim.inspect(quote))
  truthy(table.concat(quote, "\n"):find("title: x", 1, true), vim.inspect(quote))

  local callout = markdown.render({ "> [!note]", "> ---", "> title: x", "> ---" }, { width = 60, reflow = true })
  truthy(not vim.tbl_contains(callout, "Properties"), vim.inspect(callout))
  truthy(table.concat(callout, "\n"):find("title: x", 1, true), vim.inspect(callout))
end)

test("a fenced code block inside a callout is not ended by its text", function()
  local out = markdown.render({
    "> [!note] Docs", "> ```", "> [!tip] is a callout", "> ```", "> done",
  }, { width = 60, reflow = true })
  local all = table.concat(out, "\n")
  eq(1, select(2, all:gsub("✎", "")))
  eq(0, select(2, all:gsub("✦", "")))
  truthy(all:find("[!tip] is a callout", 1, true), all)
  truthy(all:find("done", 1, true), all)
end)

test("obsidian=false keeps CRLF and BOM exactly as 64b68bc did", function()
  local function r(lines)
    return markdown.render(lines, { width = 60, reflow = true, obsidian = false })
  end
  eq({ "H", "━", "text" }, r({ "# H\r", "text\r" }))
  eq({ "\239\187\191# H text" }, r({ "\239\187\191# H", "text" }))
  eq({ "────────────────────────────────────────────────────────────", "title: x", "─────────", "body" },
    r({ "---\r", "title: x\r", "---\r", "body\r" }))
  eq({ "\239\187\191--- title: x", "──────────────────" }, r({ "\239\187\191---", "title: x", "---" }))
end)

test("comments are stripped before flow lists and block scalar detection", function()
  local flow = markdown.render({ "---", "tags: [a, b] # end", "---" }, { width = 60, reflow = true })
  truthy(flow[2]:find("\194\160a\194\160", 1, true), flow[2])
  truthy(flow[2]:find("\194\160b\194\160", 1, true), flow[2])
  truthy(not table.concat(flow, "\n"):find("end", 1, true))

  local literal = markdown.render({ "---", "description: | # comment", "  one", "---" }, { width = 60, reflow = true })
  truthy(vim.tbl_contains(literal, "description  one"), vim.inspect(literal))

  local folded = markdown.render({ "---", "description: >- # c", "  one", "  two", "---" }, { width = 60, reflow = true })
  truthy(vim.tbl_contains(folded, "description  one two"), vim.inspect(folded))
end)

test("tags may start with - _ or / when they contain a letter; separators alone are not", function()
  eq("\194\160-foo\194\160", shown("#-foo", { obsidian = true }))
  eq("\194\160_foo\194\160", shown("#_foo", { obsidian = true }))
  eq("\194\160/foo\194\160", shown("#/foo", { obsidian = true }))
  eq("#- #_ #/", shown("#- #_ #/", { obsidian = true }))
  eq("#-2024", shown("#-2024", { obsidian = true }))
  eq("\194\1602024-01\194\160", shown("#2024-01", { obsidian = true }))
end)

test("a < only suppresses tags when it opens HTML", function()
  eq("a < b \194\160tag\194\160", shown("a < b #tag", { obsidian = true }))
  eq("a < b \194\160tag\194\160", shown("`a < b` #tag", { obsidian = true }))
  eq('<a href="#x">', shown('<a href="#x">', { obsidian = true }))
  eq('<!-- #x -->', shown('<!-- #x -->', { obsidian = true }))
end)

test("double-quoted YAML escapes: surrogate pairs, hex, long Unicode and controls", function()
  local function value(v)
    local lines = markdown.render({ "---", v, "---" }, { width = 100, reflow = true })
    pcall(vim.str_utfindex, lines[2])
    return lines[2]:gsub("^title%s+", "")
  end
  eq("😀", value('title: "\\uD83D\\uDE00"'))
  eq("A", value('title: "\\x41"'))
  eq("😀", value('title: "\\U0001F600"'))
  eq("\27", value('title: "\\e"'))
  eq("\239\191\189", value('title: "\\0"'))
  eq("\239\191\189", value('title: "\\uD83D"'))
  eq("\239\191\189", value('title: "\\uDE00"'))
end)

test("a tag pill is moved, never split, when it does not fit the value column", function()
  local lines = { "---", "tags: [a, averylongtag14, b]", "---" }
  for _, width in ipairs({ 20, 40, 60 }) do
    local out, marks = markdown.render(lines, { width = width, reflow = true })
    for _, line in ipairs(out) do
      truthy(vim.fn.strdisplaywidth(line) <= width, ("%d: %q"):format(width, line))
    end
    local all = table.concat(out, "\n")
    truthy(all:find("\194\160averylongtag14\194\160", 1, true), all)
    for _, m in ipairs(marks) do
      if not m.line then
        truthy(m[3] <= #out[m[1] + 1], ("mark past line: %d %d"):format(m[1], m[3]))
      end
    end
  end
end)

test("a long key does not leave a blank row before a moved pill or an empty value", function()
  local out = markdown.render({ "---", "averyverylongpropertykeyname: x", "tags: [aaaaaaaaaaaaaaaaaa]", "---" },
    { width = 20, reflow = true })
  local at
  for i, line in ipairs(out) do
    if line == "tags" or line:match("^tags%s*$") then
      at = i
    end
  end
  truthy(at, vim.inspect(out))
  truthy(out[at + 1] ~= nil and out[at + 1] ~= "", vim.inspect(out))

  local empty = markdown.render({ "---", "averyverylongpropertykeyname: x", "tags:", "---" }, { width = 20, reflow = true })
  for i, line in ipairs(empty) do
    if line:match("^tags%s*$") then
      truthy(empty[i + 1] ~= "", vim.inspect(empty))
    end
  end
end)

test("YAML named escapes in double-quoted values", function()
  local function value(v)
    return markdown.render({ "---", "title: " .. v, "---" }, { width = 100, reflow = true })[2]:gsub("^title%s+", "")
  end
  eq("\194\133", value('"\\N"'))
  eq("\194\160", value('"\\_"'))
  eq("\226\128\168", value('"\\L"'))
  eq("\226\128\169", value('"\\P"'))
end)

test("a pill wider than the window starts at column zero", function()
  local tag = string.rep("x", 24)
  local out = markdown.render({ "---", "tags: [" .. tag .. "]", "---" }, { width = 20, reflow = true })
  local line
  for _, l in ipairs(out) do
    if l:find(tag, 1, true) then
      line = l
    end
  end
  truthy(line and line:sub(1, 2) == "\194\160", vim.inspect(out))
end)

test("char width cache stays bounded past 4096 distinct characters", function()
  local function utf8(cp)
    if cp < 0x800 then
      return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    end
    return string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
  end
  local lines, chars = {}, {}
  for i = 0, 9999 do
    chars[#chars + 1] = utf8(0x4E00 + i)
    if #chars == 100 then
      lines[#lines + 1] = table.concat(chars)
      chars = {}
    end
  end
  if #chars > 0 then
    lines[#lines + 1] = table.concat(chars)
  end
  markdown.render(lines, { width = 80, reflow = true })
  local size = markdown._char_width_cache_size()
  truthy(size > 0, "char width cache was not populated")
  truthy(size <= 4097, ("char width cache grew to %d entries, past its 4096 bound"):format(size))
end)
