# docview.nvim

Open PDFs, Word documents, spreadsheets and slides in Neovim. In kitty, Ghostty or
WezTerm you see the real pages, with their fonts, layout and images, the way a PDF viewer shows them.
Press `<Tab>` for the text version to search, yank or read anywhere else.

`:e report.docx` (or picking the file from any explorer or picker) just works. Viewing
never modifies the file (`:w` is refused); press `i` to edit Word, ODT, RTF and Excel files.

## Page view

Each page is rendered to an image and drawn with [snacks.nvim](https://github.com/folke/snacks.nvim)'s
image support, scrolling line by line like any buffer.

- PDFs need [Ghostscript](https://ghostscript.com), or optionally
  [darkline](https://github.com/anomalyco/darkline), which renders pages in parallel and
  reads text from scanned PDFs with OCR. When installed it is used automatically (see
  `pdf_backend` below); Ghostscript stays the fallback.
- Word, PowerPoint, Excel, OpenDocument and RTF files are first converted to PDF by
  [LibreOffice](https://www.libreoffice.org), which runs invisibly in the background.
- EPUB books have no fixed pages, so they always open as text.

See [Requirements](#requirements) for the install commands.

Converted PDFs and page images are cached (by path, size and modification time), so a
document is only converted once; reopening it is instant. The first pages appear while
the rest are still rendering.

When page images aren't possible (another terminal, missing tools), documents open as text
and `:DocviewInfo` says why.

## Picker previews

In [snacks.nvim](https://github.com/folke/snacks.nvim)'s pickers (LazyVim's `<leader>ff`
and friends) documents preview as their real pages, which you can scroll through with the
picker's preview keys (`<C-f>` / `<C-b>`). Only the pages near what's visible are kept in
the terminal, and rendering stops as soon as you move to another file.

The first time an Office file is previewed, its text shows for the few seconds LibreOffice
takes to convert it; after that it is cached and its pages show at once.

## Editing

Press `i` (or `:DocviewEdit`) in a Word, ODT, RTF or Excel document to edit it. `:w`
saves back to the original file, with the real pages in a split on the right that refresh
on every save. `:e` returns to the viewer (`:e!` drops unsaved edits); `:DocviewToggle` and
`:DocviewReload` are refused while editing, so they can't discard edits.

Editing starts where you were reading: press `i` on page 8 and the cursor lands on that
page's text in the Markdown (found by matching the page's text), with the split showing
page 8.

Markup is hidden while you edit (`**`, `#`, link addresses, …) except on the cursor's line,
and tables are drawn with borders. The text in the buffer stays plain Markdown. See
[Text view](#text-view) for the setting that turns this off.

| Format                   | Edited as | Kept on save                                                                 | Lost on save                                                                                   |
| ------------------------ | --------- | ---------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| `.docx` `.odt`           | Markdown  | Text, headings, lists, bold/italic, links, tables, images, footnotes; fonts, heading styles, margins, headers and footers (the original is the style template) | Comments, tracked changes, text boxes, columns, formatting applied by hand to single words |
| `.rtf`                   | Markdown  | Text and basic formatting                                                    | Fonts and page layout                                                                          |
| `.xlsx`                  | CSV       | Values, formulas (shown as `=SUM(A1:A3)`), sheets (`### Sheet: Name` lines)  | Cell formatting, number formats (dates become numbers), column widths, charts; formulas Excel stores once for a filled range (shared formulas) keep only their values |

`:w notes.md` or `:w data.csv` writes the Markdown/CSV itself; `:w copy.docx` saves a converted copy
(documents as `.docx` `.odt` `.rtf`, spreadsheets as `.xlsx`).

In the CSV, cells holding a comma, a double quote or a line break, starting or ending with
a space, or looking like a `### Sheet:` line are written in double quotes; a quote in the
middle of an unquoted cell is kept as typed. Whole numbers longer than 15 digits (order
or tracking numbers) and numbers with leading zeros are saved as text, so no digits are lost.

Editing Word, ODT and RTF needs [pandoc](https://pandoc.org); editing spreadsheets needs `zip` and `unzip`.
Word files can be edited without `zip` and `unzip`, but their images may then be
duplicated on each save.

## PDF forms

Press `gf` (or `:DocviewForm`) in a PDF (page or text view) to fill its AcroForm fields.
In a PDF's viewer buffers `gf` overrides Vim's built-in go-to-file; change or turn it off
with `keymaps.form`. The form opens in place of the viewer, with the PDF's real pages in a
split on the right, and `:w` writes the changed values back to the same PDF. `:e` returns
to the viewer (`:e!` drops unsaved edits); `:q` and `:e` with unsaved changes are refused.

Fields are ordered by page, then top to bottom and left to right. Each entry shows the
field's label (its tooltip) or its name when it has no label, followed by its value;
multiline fields hold their text on indented lines below the label:

```text
── Page 1 ──
Student Name: Ada
Admission No.: A-1
School: Select
Mentor same as Supervisor?: Select
Skills:
I agree: [ ]
Mode:
── Page 2 ──
Remarks:
  line one
  line two
```

- Checkboxes use `[x]` and `[ ]`; `<CR>` toggles one.
- Combos, lists and radio buttons take a choice's value or displayed text (the value
  written is always the choice's export value). `<CR>` opens a choice picker, and
  completion (`<C-x><C-o>` or `<C-x><C-u>`) offers the choices for the entry under the
  cursor. An editable combo (from the PDF's field flags) also takes free text.
  Multi-select lists are comma-separated; `<CR>` toggles one choice.
- Read-only fields, buttons and signatures are shown but never written; editing one is
  reported as an error and nothing is saved.
- Labels and page headers are part of the layout: entries can't be added, removed or
  renamed (a clear error says so; undo with `u`, or `:e!` to discard and return to the
  viewer).
- Multiline fields with a one-line value show it inline (`Label: value`); several lines
  are written as a block indented by two spaces under `Label:`. You can type the first
  line inline and add an indented block below it: the inline text becomes the first
  line, followed by the block's lines. An unindented line after a block is refused with a
  reminder to indent multi-line text by two spaces.
- Blank (or whitespace-only) lines inside a multiline value are kept as empty lines: a
  blank line belongs to the field when the next non-blank line is indented, otherwise it
  separates entries. Leading and trailing blank lines of a value are trimmed (darkline
  trims a trailing newline too), so an untouched field with blank lines is never reported
  as changed.

Only changed fields are sent, with `darkline form fill --in-place` as an incremental
update, so existing signatures stay intact. The PDF's own scripts (calculations,
formatting, validation) run on save; set `form.scripts = false` to pass `--no-scripts`.
The version being replaced is kept in the document's history (`:DocviewHistory`, see
`edit.backup`). After saving, field values are reloaded from the PDF and the buffer and
preview are redrawn on the entry under the cursor.

Form filling needs [darkline](https://github.com/anomalyco/darkline) (on macOS Ghostscript
or PDFKit are not enough for this). AcroForm fields are supported; XFA forms are not.

Limitations: password fields are shown as `(password, not shown)` and never filled; earlier
versions kept in the document's history can't be filled (restore one from
`:DocviewHistory` first). List values: single-select lists never split on commas, and a
multi-select list first tries the whole text as one choice before splitting on commas, so
a choice containing a comma works on its own but can't be combined with other choices in
the same comma-separated value. The preview split follows `edit.preview`.

## Markdown files

`.md` files get the same look while staying ordinary files you edit and save:

- headings with a rule under them, chips for inline code;
- code blocks in a box with their language, and a prompt before each command of shell blocks;
- tables with borders; one too long for the window is drawn with its text wrapped in the cells,
  and shows its source while the cursor is in it;
- checkboxes, nested bullets, quotes, GitHub's callouts (`> [!NOTE]`) and horizontal rules;
- link addresses, `**` and the like, and HTML tags hidden except on the cursor's line.

Previews in snacks.nvim's pickers look the same (with `picker.enabled`); for a search result,
the line that matched is left as Neovim shows it (link addresses stay hidden), and a table
with the match in it shows its source.

`:DocviewToggle` switches a file between this and its plain source, and
`markdown_files = false` turns it off for all. It stays out of the way when
render-markdown.nvim or markview.nvim is loaded, in diffs, and in files over 10,000 lines.
Neovim 0.10 can't hide whole lines, so there long tables and code fences stay as they are.

The colours come from your theme; set `DocviewBorder`, `DocviewCodeLabel`, `DocviewPrompt`,
`DocviewInlineCode` or `DocviewCode` (code blocks in Neovim 0.10) to change them.

## Obsidian reading view

Markdown is laid out like Obsidian's reading view: YAML front matter becomes a
**Properties** panel (keys in a dim column, `tags` as pills), callouts (`> [!tip]`)
get an icon, colour and tinted background for all Obsidian types and aliases,
`[[wiki links]]` and embeds show their display text, inline `#tags` become pills,
and H1/H2 headings get a bold face and space above them. GitHub's
`NOTE`/`TIP`/`IMPORTANT`/`WARNING`/`CAUTION` keep their colours. Set
`markdown.obsidian = false` for the previous plain rendering, byte-for-byte, and
`markdown.icons = "nerd"` for Nerd Font callout icons. Edit mode still shows the
Markdown itself (with its markup concealed except on the cursor line).

Known limits: the Properties panel implements the common YAML (mappings,
lists, block scalars, quoted scalars, one-line flow lists) but not every YAML
edge case; see `:help docview-markdown`. Tag character rules accept emoji and CJK
punctuation; a Unicode space before `#` keeps it literal.

New highlight groups (all `default = true`, linked to existing ones unless a
theme defines them): `DocviewProperty`, `DocviewPropertyKey`,
`DocviewPropertyValue`, `DocviewTag`, `DocviewWikiLink`, `DocviewHeadingBold`,
`DocviewCalloutNote`, `DocviewCalloutTip`, `DocviewCalloutImportant`,
`DocviewCalloutWarning`, `DocviewCalloutCaution`, and their `…Bg` background
groups.

## Version history

Every save keeps the version it replaces, in a history per document
(`~/.local/share/nvim/docview/backups/`). Saving without changes adds nothing.

`gh` in a document (or `:DocviewHistory [file]`) lists its versions, newest first, with
a preview of each version's pages or text:

| Key in the list | Action                                                         |
| --------------- | -------------------------------------------------------------- |
| `<CR>`          | Open that version beside the document (read-only)              |
| `<C-e>`         | Compare its text with the current version, side by side        |
| `<C-o>`         | Restore it; the current version is kept in the history first   |

Restoring is refused while the document has unsaved edits. Set `edit.backup = "session"`
to keep only the version from before each editing session instead of one per save. The
history follows the document's path: if you move or rename a document, its earlier
versions stay under the old path.

## Cache

Page images and converted PDFs are kept in `~/.cache/nvim/docview` and cleaned up
automatically a few seconds after Neovim starts:

- a document's old versions are deleted as soon as it is rendered again after a change,
  and versions of deleted or changed documents at the next cleanup;
- documents not opened or previewed for 30 days are deleted;
- sharper renders made while zoomed in are deleted after a day;
- above 1 GB in total, the least recently used documents go first;
- version history: the newest 20 versions per document are kept, none older than 90 days.

Documents on screen and documents being edited are never touched. `:DocviewClearCache`
runs the cleanup now and reports what it freed; `:DocviewClearCache!` also deletes
everything else in the cache.

## Text view

| Format              | Converters, in order of preference                  |
| ------------------- | --------------------------------------------------- |
| `.pdf`              | `darkline` → `pdftotext` → `mutool` → macOS PDFKit (built in) |
| `.docx`             | `pandoc` → `textutil` (macOS) → built-in reader → LibreOffice |
| `.doc`              | `textutil` → `antiword` → `catdoc` → LibreOffice    |
| `.odt` `.rtf`       | `pandoc` → `textutil` → LibreOffice                 |
| `.epub`             | `pandoc`                                            |
| `.pptx` `.xlsx`     | built-in reader (needs only `unzip`)                |

On macOS everything except `.epub` works with no installs; pandoc and poppler give
Markdown output for Word documents and layout-preserving PDF text.

With [darkline](https://github.com/anomalyco/darkline) installed (and `pdf_backend` not
`"ghostscript"`), the text view takes PDF text from it first: scanned pages get OCR text
(Apple Vision on macOS; PP-OCR models on Linux), and columns stay aligned when `pdf_layout`
is on. OCR is for the text view only; the page view's edit mode reads page anchors without
it. darkline keeps its OCR results in its own cache folder, so reopening a scanned PDF is
instant; docview itself caches no text.

`<Tab>` switches to the text (it also opens when pages can't be shown). Word, ODT, RTF and EPUB
documents are laid out like the document: headings, lists, quotes and links without their
markup, and tables with borders. Everything is wrapped to the window, long table cells
too, and laid out again when the window changes size:

```
╭─────────┬───────┬──────────────────────────╮
│ Item    │ Price │ Notes                    │
╞═════════╪═══════╪══════════════════════════╡
│ Apples  │  1.20 │ Long cells wrap inside   │
│         │       │ their column             │
├─────────┼───────┼──────────────────────────┤
│ Pears   │ 12.50 │ • lists and paragraphs   │
│         │       │ • stay in their cell     │
╰─────────┴───────┴──────────────────────────╯
```

`]]` and `[[` go to the next and previous heading, and `gx` opens the link under the cursor
(Neovim 0.11 or newer). This needs no other plugin or tool; `style_markdown = false` shows
the Markdown itself instead.

## Requirements

Neovim 0.10 or newer, and for the page view [snacks.nvim](https://github.com/folke/snacks.nvim)
in kitty, Ghostty or WezTerm. Everything else is optional: missing tools make documents
open as text, and `:checkhealth docview` (or the message in the document) says what to
install on your system.

| System          | Everything                                                                                 |
| --------------- | ------------------------------------------------------------------------------------------ |
| macOS           | `brew install ghostscript pandoc poppler && brew install --cask libreoffice`                 |
| Debian / Ubuntu | `sudo apt install ghostscript libreoffice pandoc poppler-utils antiword zip unzip`         |
| Fedora          | `sudo dnf install ghostscript libreoffice pandoc-cli poppler-utils antiword zip unzip`     |
| Arch            | `sudo pacman -S ghostscript libreoffice-fresh pandoc-cli poppler antiword zip unzip`       |
| openSUSE        | `sudo zypper install ghostscript libreoffice pandoc-cli poppler-tools zip unzip`           |

LibreOffice is found as `soffice` or `libreoffice`, under `/opt/libreofficeX.Y` when
installed from libreoffice.org (the newest version wins), or as the macOS app. When pandoc,
antiword or catdoc are missing or can't read a file, LibreOffice also supplies the text of
Word, ODT and RTF documents. With poppler installed, `pdfinfo` counts the pages of a PDF;
otherwise Ghostscript does, in its `-dSAFER` sandbox.

[darkline](https://github.com/anomalyco/darkline) is optional; it renders pages faster,
recognises text in scanned PDFs, and is needed to fill PDF form fields (`:DocviewForm`).
Install it with:

```sh
curl -fsSL https://anoma.ly/release/darkline/cli/stable/install-sh | sh
```

OCR uses Apple Vision on macOS. On Linux it needs PP-OCR models, looked for in
`$READER_OCR_MODELS` or `~/.cache/reader-ocr/models`.

Tested on Debian 13 and Ubuntu 22.04. Older distributions work with some limits:

- pandoc before 2.14.2 (Ubuntu 22.04 has 2.9) can't read RTF, so RTF text comes from
  LibreOffice and RTF files can't be edited; a newer pandoc from
  [pandoc.org](https://pandoc.org/installing.html) fixes both.
- LibreOffice 7.3 (Ubuntu 22.04) crashed converting PowerPoint files to pages on ARM in
  testing; those open as text instead.

On Linux, LibreOffice from Snap may fail to convert documents, because Snap apps can't
write to the hidden cache folder docview uses; the distribution's own package works.
Windows isn't supported yet.

## Install

lazy.nvim (keep it un-lazy; it only registers autocmds at startup):

```lua
{ "sxeptical/docview.nvim", lazy = false, dependencies = { "folke/snacks.nvim" }, opts = {} }
```

Without a plugin manager: `vim.opt.rtp:prepend("~/path/to/docview.nvim")`.

Everything in this README is also in `:help docview`.

## Usage

| Key / command          | Action                                             |
| ---------------------- | -------------------------------------------------- |
| `i`                    | Edit the document (`:DocviewEdit`)                 |
| `gf`                   | Fill PDF form fields (`:DocviewForm`)              |
| `gh`                   | Earlier versions (`:DocviewHistory`)               |
| `<Tab>`                | Switch between pages and text (`:DocviewToggle`)   |
| `]p` / `[p`            | Next / previous page (takes a count)               |
| `gp`                   | Go to page N; `gp` alone asks (`:DocviewPage`)     |
| `+` / `-` / `=`        | Zoom in / out / fit to window (page view)          |
| `gO`                   | Open the file in its default app (`:DocviewOpen`)  |
| `:DocviewReload`       | Re-convert (e.g. after the file changed)           |
| `:DocviewInfo`         | Show which converter was used                      |
| `:DocviewClearCache`   | Clean up old cached pages and backups now          |
| `:DocviewClearCache!`  | Also delete all cached pages and PDFs not in use   |
| `:checkhealth docview` | See what is installed                              |

## Options

```lua
require("docview").setup({
  extensions = { "pdf", "docx", "doc", "odt", "rtf", "epub", "pptx", "xlsx" },
  view = "pages", -- or "text" to open documents as text by default
  pages = {
    dpi = 180, -- render resolution; higher is sharper but slower
    max_width = 100, -- widest a page is drawn, in columns, at zoom 1
    chunk_size = 6, -- pages rendered per batch
    jobs = 3, -- render processes at once (Ghostscript or darkline)
    threads = 2, -- darkline worker threads per render (0 = one per CPU core)
  },
  picker = {
    enabled = true, -- preview documents in snacks.nvim's picker
    pages = true, -- show pages instead of text in previews
  },
  cache = {
    auto_clean = true, -- clean up shortly after startup
    max_age_days = 30, -- documents not opened for this long
    max_size_mb = 1024, -- beyond this, least recently used documents go first
    zoom_age_days = 1, -- sharper renders made while zoomed in
    backups_keep = 20, -- earlier versions kept per document
    backups_max_age_days = 90,
  },
  edit = {
    preview = true, -- real pages in a split while editing, refreshed on save
    backup = "save", -- keep the replaced version on every save, or "session": once per editing session
  },
  form = {
    scripts = true, -- run the PDF's JavaScript on save (false passes --no-scripts)
  },
  pdf_layout = true, -- pdftotext -layout keeps columns and tables aligned (text view)
  pdf_backend = "auto", -- "auto"/"darkline": darkline if installed; "ghostscript": never (unknown warns, acts as "auto")
  pdf_ocr = true, -- darkline recognises text in scanned PDFs (text view)
  -- pandoc_args = { "--to=gfm", … }, -- pandoc's options for the text view
  style_markdown = true, -- lay out the text view like the document, hide markup while editing
  markdown_files = true, -- the same look in .md files
  markdown = {
    obsidian = true, -- Obsidian reading view: properties, callouts, wiki links, tags
    icons = "unicode", -- callout icons: "unicode" or "nerd"
  },
  timeout = 60000, -- ms before a converter (also LibreOffice and Ghostscript for pages) is given up on
  keymaps = { -- false disables one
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
})
```

## Development

`make test` runs the tests in a headless Neovim (`nvim --headless -u NONE -l tests/run.lua`);
tests that need Ghostscript, pandoc or zip are skipped when those aren't installed.
