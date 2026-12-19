-- PDF form filling: shows an AcroForm's fields as a small editable buffer and writes
-- the changed values back with darkline's `form fill --in-place`, which appends an
-- incremental update (existing signatures stay valid). The PDF's own JavaScript runs on
-- save unless `form.scripts = false`. XFA-only forms aren't supported.
local M = {}

local api = vim.api
local fn = vim.fn

local function config()
  return require("docview").config
end

local function notify(msg, level)
  vim.notify("docview: " .. msg, level or vim.log.levels.INFO)
end

-- Error-level notifications use an error echo in the default vim.notify; inside a
-- BufWriteCmd autocmd that taints the :write command as failed (Vim(append): ...).
-- Report save errors on the next event-loop tick instead so :w stays a normal command
-- and the error is a normal notification.
local function notify_later(msg, level)
  local lvl = level or vim.log.levels.INFO
  vim.schedule(function()
    notify(msg, lvl)
  end)
end

local function darkline()
  return require("docview.darkline")
end

---@class docview.FormField
---@field name string
---@field type string
---@field display_label string
---@field initial_ui string
---@field initial_json any
---@field page? number
---@field x? number
---@field y? number
---@field editable? boolean
---@field multi? boolean
---@field choice_list table[]
---@field index number position in the form buffer (1-based)

---@class docview.FormSession
---@field source string
---@field fields docview.FormField[]
---@field places table<string, number>
---@field preview? number
---@field preview_page number
---@field backup? string
---@field saving boolean
---@field job? vim.SystemObj
---@field viewer number
---@field viewer_view table
---@field viewer_view_name "pages"|"text"
---@field prev_bufhidden string
---@field viewer_dirty boolean

---@type table<number, docview.FormSession>
M.sessions = {}

local group = api.nvim_create_augroup("docview.form", { clear = true })
local ns = api.nvim_create_namespace("docview.form")

local is_page_header = function(line)
  return line:match("^── Page %d+ ──$") ~= nil
end

local function is_blank_line(line)
  return line:match("^%s*$") ~= nil
end

local function is_writable(f)
  local t = f.type
  return t == "text" or t == "multiline" or t == "combo" or t == "list" or t == "checkbox" or t == "radio"
end

local function is_multiline(f)
  return f.type == "multiline" or f.multiline == true
end

local function normalize_newlines(s)
  if s:find("\r", 1, true) then
    return (s:gsub("\r\n?", "\n"))
  end
  return s
end

local function clean_label(s)
  if type(s) ~= "string" then
    return ""
  end
  return vim.trim((s:gsub("[\r\n\t]", " ")))
end

local function value_lines(value)
  local lines = {}
  if value == "" then
    return lines
  end
  local start = 1
  while true do
    local nl = value:find("\n", start, true)
    if not nl then
      lines[#lines + 1] = value:sub(start)
      break
    end
    lines[#lines + 1] = value:sub(start, nl - 1)
    start = nl + 1
  end
  return lines
end

-- Leading and trailing blank lines of a multiline value aren't shown or kept; internal
-- blank lines stay (as empty lines), and whitespace-only lines become empty. darkline
-- trims a trailing newline anyway, so this keeps an untouched field from looking edited.
local function normalize_multiline(value)
  if value == "" then
    return ""
  end
  local lines = value_lines(value)
  local first, last = 1, #lines
  while first <= last and lines[first]:match("^%s*$") do
    first = first + 1
  end
  while last >= first and lines[last]:match("^%s*$") do
    last = last - 1
  end
  if first > last then
    return ""
  end
  local kept = {}
  for i = first, last do
    kept[#kept + 1] = lines[i]:match("^%s*$") and "" or lines[i]
  end
  return table.concat(kept, "\n")
end

local function choice_list(f)
  local out = {}
  if type(f.choices) == "table" and #f.choices > 0 then
    for _, c in ipairs(f.choices) do
      local export = c.export ~= nil and tostring(c.export) or tostring(c.display or "")
      local display = c.display ~= nil and tostring(c.display) or export
      out[#out + 1] = { export = export, display = display }
    end
  elseif type(f.options) == "table" then
    for _, value in ipairs(f.options) do
      local s = tostring(value)
      out[#out + 1] = { export = s, display = s }
    end
  end
  return out
end

local function lookup_choice(f, text)
  local choices = f.choice_list or {}
  for _, c in ipairs(choices) do
    if c.export == text then
      return c.export
    end
  end
  for _, c in ipairs(choices) do
    if c.display == text then
      return c.export
    end
  end
end

local function options_text(f)
  local parts = {}
  for _, c in ipairs(f.choice_list or {}) do
    parts[#parts + 1] = c.display ~= "" and c.display or c.export
  end
  return table.concat(parts, ", ")
end

-- A list box's edited text as export values. Single-select lists never split on commas.
-- Multi-select lists first try the whole text as one choice (so a choice containing a
-- comma works on its own), then split on commas. Returns nil and the bad part when
-- `strict` and a part isn't a choice.
local function list_exports(f, ui, strict)
  if vim.trim(ui) == "" then
    return {}
  end
  local whole = lookup_choice(f, ui) or lookup_choice(f, vim.trim(ui))
  if f.multi ~= true or whole then
    if whole then
      return { whole }
    end
    if strict then
      return nil, vim.trim(ui)
    end
    return { vim.trim(ui) }
  end
  local exports = {}
  for part in (ui .. ","):gmatch("(.-),") do
    local p = vim.trim(part)
    if p ~= "" then
      local exp = lookup_choice(f, p)
      if exp then
        exports[#exports + 1] = exp
      elseif strict then
        return nil, p
      else
        exports[#exports + 1] = p
      end
    end
  end
  return exports
end

-- What a field's value looks like in the form buffer, from its darkline forms JSON value.
local function initial_ui(f, value)
  if f.password then
    return "(password, not shown)"
  end
  local t = f.type
  if t == "text" or t == "multiline" then
    return type(value) == "string" and normalize_newlines(value) or ""
  elseif t == "checkbox" then
    local checked = f.checked
    if type(checked) ~= "boolean" then
      checked = type(value) == "string" and value ~= "" and value ~= "Off"
    end
    return checked and "[x]" or "[ ]"
  elseif t == "radio" then
    if f.checked == false then
      return ""
    end
    if type(value) == "string" and value ~= "" and value ~= "Off" then
      return value
    end
    return ""
  elseif t == "combo" then
    return type(value) == "string" and value or ""
  elseif t == "list" then
    if type(value) == "table" then
      local parts = {}
      for i, v in ipairs(value) do
        parts[i] = tostring(v)
      end
      return table.concat(parts, ", ")
    end
    return type(value) == "string" and value or ""
  elseif t == "button" then
    return "(button)"
  elseif t == "signature" then
    return "(signature)"
  end
  if type(value) == "string" then
    return value
  end
  return ""
end

-- The JSON value darkline's `form fill --json-values` takes for a buffer value. Returns
-- nil and an error message for a value that doesn't fit the field.
local function convert(f, ui)
  local t = f.type
  local label = f.display_label
  if t == "text" or t == "multiline" then
    return ui
  elseif t == "checkbox" then
    local v = vim.trim(ui)
    if v == "[x]" then
      return true
    elseif v == "[ ]" then
      return false
    end
    return nil, ("%s: a checkbox is [x] or [ ]"):format(label)
  elseif t == "radio" then
    if ui == "" then
      return ""
    end
    local exp = lookup_choice(f, ui)
    if not exp then
      return nil, ("%s: choose one of %s (or leave it empty)"):format(label, options_text(f))
    end
    return exp
  elseif t == "combo" then
    if ui == "" then
      return ""
    end
    local exp = lookup_choice(f, ui)
    if exp then
      return exp
    end
    if f.editable == true then
      return ui
    end
    return nil, ("%s: choose one of %s (or leave it empty)"):format(label, options_text(f))
  elseif t == "list" then
    local exports, bad = list_exports(f, ui, true)
    if not exports then
      if f.multi ~= true then
        return nil, ("%s: choose one of %s"):format(label, options_text(f))
      end
      return nil, ("%s: %q is not a choice (%s)"):format(label, bad or ui, options_text(f))
    end
    if #exports == 0 then
      return {}
    end
    if #exports == 1 then
      return exports[1]
    end
    return exports
  end
  return nil, ("%s can't be filled"):format(label)
end

local function cannot_edit(f)
  local label = f.display_label
  if f.type == "button" then
    return ("%s is a button and can't be filled"):format(label)
  elseif f.type == "signature" then
    return ("%s is a signature field and can't be filled"):format(label)
  elseif is_writable(f) and f.read_only then
    return ("%s is read-only"):format(label)
  end
  return ("%s can't be filled"):format(label)
end

--- Turns a `darkline forms --json` document into the ordered fields the form buffer
--- shows: by widget page, then top to bottom, then left to right. `flags` optionally maps
--- field names to their raw `/Ff` flags (from `darkline annotations --json`), which carry
--- the editable-combo and multi-select bits that `forms` leaves out.
function M.prepare(doc, flags)
  local fields = {}
  flags = flags or {}
  for _, raw in ipairs(type(doc.fields) == "table" and doc.fields or {}) do
    local f = {}
    for k, v in pairs(raw) do
      f[k] = v
    end
    f.name = tostring(raw.name or "")
    f.type = tostring(raw.type or "unknown")
    f.multiline = raw.multiline == true
    f.password = raw.password == true
    f.read_only = raw.read_only == true or f.password
    if raw.editable ~= nil then
      f.editable = raw.editable == true
    end
    if raw.multi ~= nil then
      f.multi = raw.multi == true
    elseif type(raw.value) == "table" then
      f.multi = true
    end
    local ff = f.name ~= "" and flags[f.name] or nil
    if type(ff) == "number" then
      -- PDF field flags: bit 19 (/Edit) on combos, bit 22 (/MultiSelect) on lists.
      if f.type == "combo" and raw.editable == nil then
        f.editable = math.floor(ff / 262144) % 2 == 1
      elseif f.type == "list" and f.multi == nil then
        f.multi = math.floor(ff / 2097152) % 2 == 1
      end
    end
    local label = clean_label(raw.label)
    if label == "" then
      label = clean_label(f.name)
    end
    if label == "" then
      label = "(unnamed)"
    end
    f.display_label = label
    f.choice_list = choice_list(raw)

    local widget
    for _, w in ipairs(type(raw.widgets) == "table" and raw.widgets or {}) do
      if tonumber(w.page) then
        widget = w
        break
      end
    end
    if widget then
      f.page = tonumber(widget.page)
      local rect = type(widget.rect) == "table" and widget.rect or {}
      f.x = tonumber(rect[1]) or 0
      f.y = tonumber(rect[2]) or 0
      if widget.read_only == true then
        f.read_only = true
      end
    end
    -- A newline in a supposedly single-line text value is shown and edited as multiline
    -- text (writing it as one line would split the entry).
    if f.type == "text" and type(raw.value) == "string" and raw.value:find("[\r\n]") then
      f.multiline = true
    end
    f.initial_ui = initial_ui(f, raw.value)
    if is_multiline(f) then
      f.initial_ui = normalize_multiline(f.initial_ui)
    end
    f.initial_json = nil
    if is_writable(f) or f.read_only then
      local value, err = convert(f, f.initial_ui)
      f.initial_json = err and raw.value or value
    end
    fields[#fields + 1] = f
  end
  table.sort(fields, function(a, b)
    if a.page ~= b.page then
      if not a.page then
        return false
      end
      if not b.page then
        return true
      end
      return a.page < b.page
    end
    if a.page then
      if a.y ~= b.y then
        return a.y < b.y
      end
      if a.x ~= b.x then
        return a.x < b.x
      end
    end
    return a.name < b.name
  end)
  for i, f in ipairs(fields) do
    f.index = i
  end
  return fields
end

--- The form buffer lines for `fields`, and where each field's entry starts ({name: lnum}).
function M.render(fields)
  local lines, places = {}, {}
  local page
  for _, f in ipairs(fields) do
    if f.page and f.page ~= page then
      if #lines > 0 then
        lines[#lines + 1] = ""
      end
      lines[#lines + 1] = ("── Page %d ──"):format(f.page)
      page = f.page
    end
    local prefix = f.display_label .. ":"
    places[f.name] = #lines + 1
    if is_multiline(f) then
      local value = normalize_multiline(f.initial_ui)
      if value == "" then
        lines[#lines + 1] = prefix
      elseif not value:find("\n", 1, true) then
        -- One line fits inline; several lines use an indented block below the label.
        lines[#lines + 1] = prefix .. " " .. value
      else
        lines[#lines + 1] = prefix
        for _, line in ipairs(value_lines(value)) do
          -- Blank lines are truly empty so 'trim trailing whitespace on save' is a no-op.
          lines[#lines + 1] = line == "" and "" or ("  " .. line)
        end
      end
    elseif f.initial_ui ~= "" then
      lines[#lines + 1] = prefix .. " " .. f.initial_ui
    else
      lines[#lines + 1] = prefix
    end
  end
  return lines, places
end

--- Parses the form buffer text back into each field's edited value (`{name: text}`),
--- and where each entry starts. Entries must stay in order with their labels intact;
--- added, deleted or renamed entry lines are refused rather than guessed at.
function M.parse(lines, fields)
  local values, places = {}, {}
  local i, n = 1, #lines
  local prev_f
  local function indent_hint()
    if prev_f and is_multiline(prev_f) then
      return "; to continue a multi-line field, indent multi-line text by two spaces"
    end
    return ""
  end
  for _, f in ipairs(fields) do
    while i <= n and (is_blank_line(lines[i]) or is_page_header(lines[i])) do
      i = i + 1
    end
    if i > n then
      return nil, ("line %d: missing the entry for %s (undo with u, or :e! to discard and return to the viewer)"):format(i, f.display_label)
    end
    local line = lines[i]
    local prefix = f.display_label .. ":"
    if line ~= prefix and line:sub(1, #prefix + 1) ~= prefix .. " " then
      return nil,
        ("line %d: expected %q; entry labels can't be added, removed or changed (undo with u, or :e! to discard)%s"):format(
          i,
          prefix,
          indent_hint()
        )
    end
    places[f.name] = i
    local rest = line == prefix and "" or line:sub(#prefix + 2)
    i = i + 1
    if is_multiline(f) then
      local block = {}
      while i <= n do
        local bline = lines[i]
        if bline:sub(1, 2) == "  " then
          block[#block + 1] = bline:sub(3)
          i = i + 1
        elseif is_blank_line(bline) then
          -- A blank line belongs to the block when the next non-blank line is indented;
          -- otherwise it is a separator (between entries or before a page header).
          local j = i
          while j <= n and is_blank_line(lines[j]) do
            j = j + 1
          end
          if j <= n and lines[j]:sub(1, 2) == "  " then
            for _ = i, j - 1 do
              block[#block + 1] = ""
            end
            i = j
          else
            break
          end
        else
          break
        end
      end
      -- Text on the label line is the first line; an indented block below adds the rest.
      local combined
      if rest ~= "" and #block > 0 then
        combined = rest .. "\n" .. table.concat(block, "\n")
      elseif rest ~= "" then
        combined = rest
      else
        combined = table.concat(block, "\n")
      end
      values[f.name] = normalize_multiline(combined)
    else
      values[f.name] = rest
    end
    prev_f = f
  end
  while i <= n do
    local line = lines[i]
    if not is_blank_line(line) and not is_page_header(line) then
      return nil,
        ("line %d: unexpected line %q (entry labels can't be added or changed; undo with u, or :e! to discard)%s"):format(
          i,
          line,
          indent_hint()
        )
    end
    i = i + 1
  end
  return values, places
end

--- Checks edited `values` against `fields` and returns the changed values as darkline's
--- `--json-values` object (also as the encoded JSON in `M.encode`). Read-only fields,
--- buttons and signatures are refused if edited.
function M.validate(fields, values, places)
  local changed = {}
  for _, f in ipairs(fields) do
    local ui = values[f.name]
    local where = places and places[f.name] and ("line %d: "):format(places[f.name]) or ""
    if ui == nil then
      return nil, where .. ("missing the entry for %s"):format(f.display_label)
    end
    if not is_writable(f) or f.read_only then
      if ui ~= f.initial_ui then
        return nil, where .. cannot_edit(f)
      end
    elseif ui ~= f.initial_ui then
      -- Only an edited value is validated: a loaded value that isn't in the choices
      -- anymore (a stale /V) must not stop other fields from being saved.
      local target, err = convert(f, ui)
      if err then
        return nil, where .. err
      end
      if not vim.deep_equal(target, f.initial_json) then
        changed[f.name] = target
      end
    end
  end
  return changed
end

local function encode_json_value(value)
  local kind = type(value)
  if kind == "string" then
    return vim.json.encode(value)
  elseif kind == "boolean" then
    return value and "true" or "false"
  elseif kind == "table" then
    local parts = {}
    for i, item in ipairs(value) do
      parts[i] = vim.json.encode(tostring(item))
    end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  return vim.json.encode(value)
end

--- JSON object text for changed values. Written by hand because an empty Lua table is
--- encoded as `{}` by vim.json.encode, while a cleared list box needs `[]`.
function M.encode(changes)
  local names = {}
  for name in pairs(changes) do
    names[#names + 1] = name
  end
  table.sort(names)
  local parts = {}
  for i, name in ipairs(names) do
    parts[i] = vim.json.encode(name) .. ":" .. encode_json_value(changes[name])
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function error_message(r)
  if r.code == 124 then
    return ("timed out after %d s"):format(math.floor(config().timeout / 1000))
  end
  if (r.signal or 0) ~= 0 then
    return ("killed by signal %d"):format(r.signal)
  end
  local raw = vim.trim(r.stderr or "")
  if raw ~= "" then
    local ok, obj = pcall(vim.json.decode, raw)
    if ok and type(obj) == "table" and type(obj.error) == "table" then
      local e = obj.error
      local msg = e.message and tostring(e.message) or e.code and tostring(e.code) or raw
      if e.hint ~= nil and tostring(e.hint) ~= "" then
        msg = msg .. " (" .. tostring(e.hint) .. ")"
      end
      return msg
    end
    return raw
  end
  return "darkline exited with code " .. tostring(r.code)
end

local function parse_forms(r)
  if r.code ~= 0 or (r.signal or 0) ~= 0 then
    return nil, error_message(r)
  end
  local ok, doc = pcall(vim.json.decode, r.stdout or "")
  if not ok or type(doc) ~= "table" then
    return nil, "could not read darkline's forms output"
  end
  if type(doc.error) == "table" then
    return nil, error_message({ code = 1, signal = 0, stderr = r.stdout })
  end
  return doc
end

local function read_forms(path)
  local ok, obj = pcall(vim.system, { "darkline", "forms", path, "--json", "-q" }, { text = true })
  if not ok then
    return nil, tostring(obj)
  end
  local ok_wait, r = pcall(obj.wait, obj, config().timeout)
  if not ok_wait then
    return nil, tostring(r)
  end
  return parse_forms(r)
end

local function read_forms_async(path, cb)
  local argv = { "darkline", "forms", path, "--json", "-q" }
  local ok, err = pcall(vim.system, argv, { text = true, timeout = config().timeout }, function(r)
    vim.schedule(function()
      local doc, msg = parse_forms(r)
      cb(doc, msg)
    end)
  end)
  if not ok then
    vim.schedule(function()
      cb(nil, tostring(err))
    end)
  end
end

-- Raw field flags from `darkline annotations --json`: `/Ff` on each widget annotation.
-- Best-effort: nil when the command fails, and forms JSON flags remain the fallback.
local function read_field_flags(path)
  local ok, obj = pcall(vim.system, { "darkline", "annotations", path, "--json", "-q" }, { text = true })
  if not ok then
    return nil
  end
  local ok_wait, r = pcall(obj.wait, obj, config().timeout)
  if not ok_wait or r.code ~= 0 or (r.signal or 0) ~= 0 then
    return nil
  end
  local ok_decode, doc = pcall(vim.json.decode, r.stdout or "")
  if not ok_decode or type(doc) ~= "table" or type(doc.annotations) ~= "table" then
    return nil
  end
  local flags = {}
  for _, a in ipairs(doc.annotations) do
    local raw = type(a) == "table" and a.raw or nil
    if type(raw) == "table" and type(raw.Ff) == "number" then
      local name = a.field
      if type(name) ~= "string" and type(raw.T) == "string" then
        name = raw.T
      end
      if type(name) == "string" and name ~= "" and flags[name] == nil and (raw.FT == "/Ch" or raw.FT == nil) then
        flags[name] = raw.Ff
      end
    end
  end
  return flags
end

local function hint(f)
  local text
  if f.type == "combo" then
    text = "choices: " .. options_text(f)
    if f.editable == true then
      text = text .. " (or any text)"
    end
  elseif f.type == "list" then
    text = "choices: " .. options_text(f)
    if f.multi == true then
      text = text .. " (comma-separated)"
    end
  elseif f.type == "radio" then
    text = "choices: " .. options_text(f)
  end
  return text
end

local function is_marked_read_only(f)
  return f.read_only or not is_writable(f)
end

-- Extmarks on each entry's header line: id is the field's index (kept up to date by
-- Neovim when lines move), highlighting its label and showing its hints after the line.
local function apply_marks(buf, fields, places)
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, f in ipairs(fields) do
    local lnum = places[f.name]
    if lnum and lnum >= 1 then
      local chunks = {}
      local h = hint(f)
      if h then
        chunks[#chunks + 1] = { "  " .. h, "Comment" }
      end
      if is_marked_read_only(f) then
        chunks[#chunks + 1] = { "  (read-only)", "Comment" }
      end
      local opts = { id = f.index, end_col = #f.display_label + 1, hl_group = "Title" }
      if #chunks > 0 then
        opts.virt_text = chunks
        opts.virt_text_pos = "eol"
      end
      api.nvim_buf_set_extmark(buf, ns, lnum - 1, 0, opts)
    end
  end
end

-- The entry lines as they are now (header line per field), or nil when the buffer has
-- structural damage.
local function parsed_buffer(buf, fields)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local values, places = M.parse(lines, fields)
  if not values then
    return nil
  end
  return values, places, lines
end

-- The field whose entry is on or above `lnum` (by default the cursor's line), or nil on
-- page headers, blank separators and before the first entry.
local function entry_field(buf, fields, lnum)
  if not lnum then
    local win = fn.bufwinid(buf)
    if win == -1 then
      return nil
    end
    lnum = api.nvim_win_get_cursor(win)[1]
  end
  local _, places, lines = parsed_buffer(buf, fields)
  if not places then
    return nil
  end
  local best
  for _, f in ipairs(fields) do
    local p = places[f.name]
    if p and p <= lnum and (not best or p > best.p) then
      best = { p = p, f = f }
    end
  end
  if not best then
    return nil
  end
  if best.p < lnum then
    if not is_multiline(best.f) then
      return nil
    end
    local k, n, block_end = best.p + 1, #lines, best.p
    while k <= n do
      local line = lines[k]
      if line:sub(1, 2) == "  " then
        block_end = k
        k = k + 1
      elseif is_blank_line(line) then
        local j = k
        while j <= n and is_blank_line(lines[j]) do
          j = j + 1
        end
        if j <= n and lines[j]:sub(1, 2) == "  " then
          k = j
        else
          break
        end
      else
        break
      end
    end
    if lnum > block_end then
      return nil
    end
  end
  return best.f
end

local function header_row(buf, fields, f)
  local _, places = parsed_buffer(buf, fields)
  return places and places[f.name] and (places[f.name] - 1) or nil
end

local function current_value(buf, fields, f)
  local row = header_row(buf, fields, f)
  if not row then
    return ""
  end
  local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  local prefix = f.display_label .. ":"
  if line == prefix then
    return ""
  elseif line:sub(1, #prefix + 1) == prefix .. " " then
    return line:sub(#prefix + 2)
  end
  return ""
end

local function set_value(buf, s, f, ui)
  if not vim.bo[buf].modifiable then
    return
  end
  local _, places = parsed_buffer(buf, s.fields)
  local row = places and places[f.name] and (places[f.name] - 1)
  if not row then
    return
  end
  local prefix = f.display_label .. ":"
  local line = ui ~= "" and (prefix .. " " .. ui) or prefix
  api.nvim_buf_set_lines(buf, row, row + 1, false, { line })
  apply_marks(buf, s.fields, places)
end

local function on_enter()
  local buf = api.nvim_get_current_buf()
  local s = M.sessions[buf]
  if not s then
    return
  end
  local f = entry_field(buf, s.fields)
  if not f then
    api.nvim_feedkeys(vim.keycode("<CR>"), "n", false)
    return
  end
  if not is_writable(f) or f.read_only then
    return notify(cannot_edit(f), vim.log.levels.WARN)
  end
  if s.saving or not vim.bo[buf].modifiable then
    return notify("still saving; try again in a moment", vim.log.levels.WARN)
  end
  local t = f.type
  if t == "checkbox" then
    set_value(buf, s, f, current_value(buf, s.fields, f) == "[x]" and "[ ]" or "[x]")
  elseif t == "combo" or t == "list" or t == "radio" then
    local items = f.choice_list or {}
    if #items == 0 then
      return notify(("%s has no choices"):format(f.display_label), vim.log.levels.WARN)
    end
    vim.ui.select(items, {
      prompt = f.display_label .. ":",
      format_item = function(c)
        return c.display
      end,
    }, function(choice)
      if not choice or not api.nvim_buf_is_valid(buf) or M.sessions[buf] ~= s or s.saving or not vim.bo[buf].modifiable then
        return
      end
      if not header_row(buf, s.fields, f) then
        return
      end
      if t == "list" and f.multi == true then
        local current = list_exports(f, current_value(buf, s.fields, f), false) or {}
        local parts, have = {}, false
        for _, exp in ipairs(current) do
          if exp == choice.export then
            have = true
          else
            parts[#parts + 1] = exp
          end
        end
        if not have then
          parts[#parts + 1] = choice.export
        end
        set_value(buf, s, f, table.concat(parts, ", "))
      else
        set_value(buf, s, f, choice.export)
      end
    end)
  else
    api.nvim_feedkeys(vim.keycode("<CR>"), "n", false)
  end
end

local function choice_starts_with(f, text)
  for _, c in ipairs(f.choice_list or {}) do
    if vim.startswith(c.display, text) or vim.startswith(c.export, text) then
      return true
    end
  end
  return false
end

--- Completion (omnifunc/completefunc) for a choice field under the cursor.
function M.omnifunc(findstart, base)
  local buf = api.nvim_get_current_buf()
  local s = M.sessions[buf]
  local f = s and entry_field(buf, s.fields)
  local choice = f and not f.read_only and (f.type == "combo" or f.type == "list" or f.type == "radio")
  if findstart == 1 then
    if not choice then
      return -3
    end
    local win = api.nvim_get_current_win()
    local pos = api.nvim_win_get_cursor(win)
    local row, col = pos[1] - 1, pos[2]
    local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
    local prefix = f.display_label .. ":"
    local start
    if line == prefix then
      -- "Label:" without a trailing space: the value starts after the colon. Normal-mode
      -- cursor positions can't sit past the last byte, so accept the colon too.
      if col >= #prefix then
        start = #prefix
      elseif col == #prefix - 1 then
        start = #prefix
      else
        return -3
      end
    elseif line:sub(1, #prefix + 1) == prefix .. " " then
      start = #prefix + 1
    else
      return -3
    end
    if f.type == "list" and f.multi == true and col > start then
      -- Multi-select lists first try the whole value as one choice (which may contain
      -- commas), and only split at the last comma when that isn't a choice prefix.
      local typed = line:sub(start + 1, col)
      if typed:find(",", 1, true) and not choice_starts_with(f, typed) then
        local comma = typed:match(".*(),")
        if comma then
          start = start + comma
          while line:sub(start + 1, start + 1) == " " do
            start = start + 1
          end
        end
      end
    end
    if col < start and not (line == prefix and col == #prefix - 1) then
      return -3
    end
    return start
  end
  local matches = {}
  if not choice then
    return matches
  end
  local row = api.nvim_win_get_cursor(0)[1] - 1
  local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  -- "Label:" has no trailing space yet; prepend one to the inserted word so the line
  -- stays "Label: value" and parses on save.
  local need_space = line == (f.display_label .. ":")
  for _, c in ipairs(f.choice_list or {}) do
    if vim.startswith(c.display, base) or vim.startswith(c.export, base) then
      matches[#matches + 1] = need_space and { word = " " .. c.display, abbr = c.display } or c.display
    end
  end
  return matches
end

local function close_preview(s)
  local p = s.preview
  if p and api.nvim_buf_is_valid(p) then
    require("docview.pages").stop(p)
    pcall(api.nvim_buf_delete, p, { force = true })
  end
  s.preview = nil
end

local function cleanup(buf)
  local s = M.sessions[buf]
  if not s then
    return nil
  end
  s.saving = false
  M.sessions[buf] = nil
  api.nvim_clear_autocmds({ group = group, buffer = buf })
  close_preview(s)
  return s
end

--- Leaves form mode, closing the preview; the caller shows the viewer again.
function M.stop(buf)
  local s = cleanup(buf)
  if s and s.viewer and api.nvim_buf_is_valid(s.viewer) then
    vim.bo[s.viewer].bufhidden = s.prev_bufhidden or ""
  end
end

--- `:e` / `:e!` in a form buffer returns to the viewer (Neovim refuses a modified `:e`
--- with E37 first, so only :e! gets here with unsaved edits). `opts.no_render` leaves
--- re-rendering the viewer to the caller (history restore renders it once afterwards).
function M.return_to_viewer(buf, opts)
  local s = M.sessions[buf]
  if not s then
    return
  end
  local win = fn.bufwinid(buf)
  if win == -1 then
    win = api.nvim_get_current_win()
  end
  cleanup(buf)
  local viewer, fresh = s.viewer, false
  if not (viewer and api.nvim_buf_is_valid(viewer) and vim.b[viewer].docview and vim.b[viewer].docview.view == s.viewer_view_name) then
    viewer = api.nvim_create_buf(false, true)
    pcall(api.nvim_buf_set_name, viewer, s.source)
    fresh = true
  end
  if api.nvim_win_is_valid(win) then
    api.nvim_win_set_buf(win, viewer)
  end
  if api.nvim_buf_is_valid(viewer) then
    vim.bo[viewer].bufhidden = s.prev_bufhidden or ""
    if s.viewer_view and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == viewer then
      api.nvim_win_call(win, function()
        pcall(fn.winrestview, s.viewer_view)
      end)
    end
  end
  if api.nvim_buf_is_valid(buf) then
    pcall(api.nvim_buf_delete, buf, { force = true })
  end
  if fresh or s.viewer_dirty then
    if opts and opts.no_render then
      if fresh and api.nvim_buf_is_valid(viewer) then
        vim.b[viewer].docview = { source = s.source, view = s.viewer_view_name }
      end
    else
      require("docview").render(viewer, s.source, s.viewer_view_name, function()
        if s.viewer_view and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == viewer then
          api.nvim_win_call(win, function()
            pcall(fn.winrestview, s.viewer_view)
          end)
        end
      end)
    end
  end
  return viewer
end

api.nvim_create_autocmd("BufReadCmd", {
  group = group,
  pattern = "docview-form://*",
  desc = "docview: return from a form to the viewer",
  callback = function(ev)
    M.return_to_viewer(ev.buf)
  end,
})

-- The page under the viewer's cursor, from its "── Page N of M ──" headers.
local function viewer_page(buf)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local lnum = api.nvim_win_get_cursor(0)[1]
  for i = math.min(lnum, #lines), 1, -1 do
    local page = lines[i]:match("^%s*── Page (%d+) of %d+ ──")
    if page then
      return tonumber(page)
    end
  end
end

--- Refreshes any viewer buffers showing `source` (after the PDF changed on disk).
--- Skips `skip_hidden` when it isn't in a window (the form's own hidden viewer is
--- re-rendered from the warm cache on return instead of duplicating preview renders).
local function refresh_viewers(source, form_buf, skip_hidden)
  for _, b in ipairs(api.nvim_list_bufs()) do
    if b ~= form_buf and api.nvim_buf_is_valid(b) then
      local st = vim.b[b].docview
      if type(st) == "table" and st.source == source and (st.view == "pages" or st.view == "text") then
        local win = fn.bufwinid(b)
        if not (b == skip_hidden and win == -1) then
          local view = st.view
          local pos = win ~= -1 and api.nvim_win_call(win, fn.winsaveview) or nil
          require("docview").render(b, source, view, function()
            if pos and win ~= -1 and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == b then
              api.nvim_win_call(win, function()
                pcall(fn.winrestview, pos)
              end)
            end
          end)
        end
      end
    end
  end
end

local function refresh_form_preview(buf, s)
  local f = entry_field(buf, s.fields)
  local page = f and f.page or nil
  if s.preview and api.nvim_buf_is_valid(s.preview) then
    if page then
      s.preview_page = page
    end
    require("docview.edit").refresh_preview(s.source, s.preview, page or s.preview_page)
  end
end

--- Moves the preview to the page of the entry under the cursor (on CursorHold).
function M.sync_preview(buf)
  local s = M.sessions[buf]
  if not s or not s.preview or not api.nvim_buf_is_valid(s.preview) then
    return
  end
  local f = entry_field(buf, s.fields)
  if not f or not f.page or s.preview_page == f.page then
    return
  end
  s.preview_page = f.page
  require("docview.edit").refresh_preview(s.source, s.preview, f.page)
end

--- Parses the buffer, validates it and, when something changed, fills the PDF with
--- darkline (in the background) as an incremental update. Called from BufWriteCmd.
function M.save(buf, target)
  local s = M.sessions[buf]
  if not s then
    return
  end
  local bname = api.nvim_buf_get_name(buf)
  if target and target ~= "" and target ~= bname and target ~= "docview-form://" .. s.source then
    local full = fn.fnamemodify(target, ":p")
    if full ~= s.source then
      return notify_later("not saved: a form can only be saved to the PDF it came from", vim.log.levels.ERROR)
    end
  end
  if s.saving then
    return notify("still saving; try again in a moment", vim.log.levels.WARN)
  end

  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local values, places = M.parse(lines, s.fields)
  if not values then
    return notify_later("not saved: " .. tostring(places), vim.log.levels.ERROR)
  end
  local changed, verr = M.validate(s.fields, values, places)
  if verr then
    return notify_later("not saved: " .. verr, vim.log.levels.ERROR)
  end
  if next(changed) == nil then
    vim.bo[buf].modified = false
    return notify("no changes to save")
  end

  local cfg = config()
  local every = cfg.edit.backup ~= "session"
  if every or not s.backup then
    local saved, berr = require("docview.history").backup(s.source)
    if not saved then
      return notify_later("not saved: could not keep the previous version: " .. tostring(berr), vim.log.levels.ERROR)
    end
    if not s.backup then
      notify("previous version kept in its history (:DocviewHistory)")
    end
    s.backup = saved
  end

  local tmp = fn.tempname()
  local okw, wres = pcall(fn.writefile, { M.encode(changed) }, tmp)
  if not okw or wres ~= 0 then
    fn.delete(tmp)
    return notify_later(
      "not saved: could not write the values file: " .. tostring(okw and "writefile failed" or wres),
      vim.log.levels.ERROR
    )
  end
  -- Field values can be personal; keep the temporary file private.
  local okc, chmod_ok, chmod_err = pcall(vim.uv.fs_chmod, tmp, 384)
  if not okc or not chmod_ok then
    fn.delete(tmp)
    return notify_later(
      "not saved: could not set permissions on the values file: " .. tostring(okc and chmod_err or chmod_ok),
      vim.log.levels.ERROR
    )
  end

  local argv = { "darkline", "form", "fill", s.source, "--json-values", tmp, "--in-place", "--json", "-q" }
  if cfg.form and cfg.form.scripts == false then
    argv[#argv + 1] = "--no-scripts"
  end

  s.saving = true
  vim.bo[buf].modifiable = false

  local function unlock()
    s.saving = false
    s.job = nil
    if api.nvim_buf_is_valid(buf) then
      vim.bo[buf].modifiable = true
    end
  end

  local function on_filled(r)
    vim.schedule(function()
      local ok, err = pcall(function()
        pcall(fn.delete, tmp)
        local current = M.sessions[buf] == s
        if r == nil then
          if current then
            unlock()
          end
          return notify("not saved: could not run darkline", vim.log.levels.ERROR)
        end
        if r.code ~= 0 or (r.signal or 0) ~= 0 then
          if current then
            unlock()
          end
          return notify("not saved: " .. error_message(r), vim.log.levels.ERROR)
        end
        if not current then
          -- The form buffer was wiped while its save was in flight (for example with
          -- :bd! or :bwipeout!). The PDF was still written, so refresh any viewer left
          -- open and say so.
          refresh_viewers(s.source, buf)
          return notify("saved " .. fn.fnamemodify(s.source, ":~:."))
        end
        local win = fn.bufwinid(buf)
        local old_lnum, old_col
        if win ~= -1 then
          local pos = api.nvim_win_get_cursor(win)
          old_lnum, old_col = pos[1], pos[2]
        end
        local old_field = old_lnum and entry_field(buf, s.fields, old_lnum) or nil
        local keep_name = old_field and old_field.name or nil
        read_forms_async(s.source, function(doc, rerr)
          local ok_reload, reload_err = pcall(function()
            if M.sessions[buf] ~= s then
              refresh_viewers(s.source, buf)
              return notify("saved " .. fn.fnamemodify(s.source, ":~:."))
            end
            local new_fields
            if doc then
              new_fields = M.prepare(doc, s.flags)
            end
            if not new_fields or #new_fields == 0 then
              unlock()
              if api.nvim_buf_is_valid(buf) then
                vim.bo[buf].modified = false
              end
              refresh_form_preview(buf, s)
              local hidden = s.viewer and api.nvim_buf_is_valid(s.viewer) and fn.bufwinid(s.viewer) == -1
              refresh_viewers(s.source, buf, hidden and s.viewer or nil)
              s.viewer_dirty = hidden == true
              return notify(
                ("saved %s, but could not reload its fields: %s; :e! returns to the viewer")
                  :format(fn.fnamemodify(s.source, ":~:."), tostring(rerr or "the form now has no fields")),
                vim.log.levels.WARN
              )
            end
            local newlines, newplaces = M.render(new_fields)
            if api.nvim_buf_is_valid(buf) then
              vim.bo[buf].modifiable = true
              api.nvim_buf_set_lines(buf, 0, -1, false, newlines)
            end
            s.fields, s.places = new_fields, newplaces
            apply_marks(buf, new_fields, newplaces)
            if api.nvim_buf_is_valid(buf) then
              vim.bo[buf].modified = false
            end
            unlock()
            local target_lnum = keep_name and newplaces[keep_name] or old_lnum or 1
            target_lnum = math.max(1, math.min(#newlines, target_lnum))
            if win ~= -1 and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
              local line = newlines[target_lnum] or ""
              api.nvim_win_set_cursor(win, { target_lnum, math.min(old_col or 0, #line) })
            end
            refresh_form_preview(buf, s)
            local hidden = s.viewer and api.nvim_buf_is_valid(s.viewer) and fn.bufwinid(s.viewer) == -1
            refresh_viewers(s.source, buf, hidden and s.viewer or nil)
            s.viewer_dirty = hidden == true
            notify("saved " .. fn.fnamemodify(s.source, ":~:."))
          end)
          if not ok_reload then
            if M.sessions[buf] == s then
              unlock()
            end
            notify("could not finish saving: " .. tostring(reload_err), vim.log.levels.ERROR)
          end
        end)
      end)
      if not ok then
        if M.sessions[buf] == s then
          unlock()
        end
        notify("could not finish saving: " .. tostring(err), vim.log.levels.ERROR)
      end
    end)
  end

  local ok, obj = pcall(vim.system, argv, { text = true, timeout = cfg.timeout }, on_filled)
  if not ok then
    fn.delete(tmp)
    unlock()
    return notify_later("not saved: " .. tostring(obj), vim.log.levels.ERROR)
  end
  s.job = obj
end

--- Opens the PDF form of the current document in a form buffer, with the real pages
--- of the PDF in a preview split on the right.
function M.open(opts)
  local buf = api.nvim_get_current_buf()
  local state = vim.b[buf].docview
  if not state then
    return notify("not a docview buffer", vim.log.levels.WARN)
  end
  if state.view == "edit" then
    return notify("can't fill a form while editing; :w saves, :e returns to the viewer (:e! drops unsaved edits)", vim.log.levels.WARN)
  elseif state.view == "preview" then
    return notify("can't fill a form in the edit preview; it refreshes on every :w", vim.log.levels.WARN)
  elseif state.view == "form" then
    return notify("already filling a form; :w saves it, :e returns to the viewer (:e! drops unsaved changes)", vim.log.levels.WARN)
  elseif state.view ~= "pages" and state.view ~= "text" then
    return notify("not a document buffer", vim.log.levels.WARN)
  end
  local source = state.source
  if fn.fnamemodify(source, ":e"):lower() ~= "pdf" then
    return notify("form filling is PDF-only for now", vim.log.levels.WARN)
  end
  if vim.startswith(source, require("docview.history").root() .. "/") then
    return notify("this is an earlier version; restore it from :DocviewHistory to edit it", vim.log.levels.WARN)
  end
  if not darkline().usable() then
    if fn.executable("darkline") == 1 and darkline().backend() == "ghostscript" then
      return notify('form filling needs darkline, and pdf_backend = "ghostscript" turns it off', vim.log.levels.WARN)
    end
    return notify("form filling needs darkline (" .. require("docview.install").hint("darkline") .. ")", vim.log.levels.WARN)
  end
  for _, b in ipairs(api.nvim_list_bufs()) do
    local st = api.nvim_buf_is_valid(b) and vim.b[b].docview or nil
    if type(st) == "table" and st.view == "form" and st.source == source and M.sessions[b] then
      local win = fn.bufwinid(b)
      if win ~= -1 then
        api.nvim_set_current_win(win)
      else
        api.nvim_win_set_buf(0, b)
      end
      return
    end
  end

  local doc, derr = read_forms(source)
  if not doc then
    return notify("could not read form fields: " .. tostring(derr), vim.log.levels.ERROR)
  end
  local count = tonumber(doc.count)
  if not count then
    count = type(doc.fields) == "table" and #doc.fields or 0
  end
  if count == 0 then
    if doc.xfa then
      return notify("XFA forms aren't supported (AcroForm form fields only)", vim.log.levels.WARN)
    end
    return notify("no form fields", vim.log.levels.WARN)
  end
  if doc.xfa then
    notify("this PDF has an XFA form; only its AcroForm fields can be filled", vim.log.levels.WARN)
  end
  local needs_flags = false
  for _, raw in ipairs(type(doc.fields) == "table" and doc.fields or {}) do
    if raw.type == "combo" or raw.type == "list" then
      needs_flags = true
      break
    end
  end
  local flags = needs_flags and read_field_flags(source) or nil
  local fields = M.prepare(doc, flags)
  if #fields == 0 then
    if doc.xfa then
      return notify("XFA forms aren't supported (AcroForm form fields only)", vim.log.levels.WARN)
    end
    return notify("no form fields", vim.log.levels.WARN)
  end
  -- darkline fills fields by name, so two fields sharing a name could not be filled
  -- separately.
  local seen_names = {}
  for _, f in ipairs(fields) do
    if seen_names[f.name] then
      local shown = f.name ~= "" and f.name or "(unnamed)"
      return notify(('cannot fill form: more than one field is named "%s"'):format(shown), vim.log.levels.ERROR)
    end
    seen_names[f.name] = true
  end

  local page = (opts and opts.page) or viewer_page(buf)
  local target
  if page then
    for _, f in ipairs(fields) do
      if f.page == page then
        target = f
        break
      end
    end
    if not target then
      for _, f in ipairs(fields) do
        if f.page and f.page > page then
          target = f
          break
        end
      end
    end
  end
  target = target or fields[1]

  local lines, places = M.render(fields)
  local viewstate = fn.winsaveview()
  local prev_bufhidden = vim.bo[buf].bufhidden
  local win = api.nvim_get_current_win()

  -- Build and populate the form buffer first: a failure here leaves the viewer alone.
  local fbuf = api.nvim_create_buf(false, false)
  local torn = false
  local function discard_fbuf()
    pcall(api.nvim_clear_autocmds, { group = group, buffer = fbuf })
    if api.nvim_buf_is_valid(fbuf) then
      pcall(api.nvim_buf_delete, fbuf, { force = true })
    end
  end
  local function fail_open(msg)
    local fs = M.sessions[fbuf]
    if fs then
      M.sessions[fbuf] = nil
      close_preview(fs)
    end
    if torn and api.nvim_buf_is_valid(buf) then
      if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == fbuf then
        pcall(api.nvim_win_set_buf, win, buf)
      elseif api.nvim_get_current_buf() == fbuf then
        pcall(api.nvim_win_set_buf, 0, buf)
      end
      vim.bo[buf].bufhidden = prev_bufhidden
    end
    discard_fbuf()
    if torn and api.nvim_buf_is_valid(buf) then
      if state.view == "pages" then
        require("docview").render(buf, source, state.view, function()
          if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
            api.nvim_win_call(win, function()
              pcall(fn.winrestview, viewstate)
            end)
          end
        end)
      elseif api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
        api.nvim_win_call(win, function()
          pcall(fn.winrestview, viewstate)
        end)
      end
    end
    return notify(msg, vim.log.levels.ERROR)
  end

  local ok_build, build_err = pcall(function()
    local ok_name, name_err = pcall(api.nvim_buf_set_name, fbuf, "docview-form://" .. source)
    if not ok_name then
      error("could not open the form buffer: " .. tostring(name_err), 0)
    end
    local undolevels = vim.bo[fbuf].undolevels
    vim.bo[fbuf].undolevels = -1
    api.nvim_buf_set_lines(fbuf, 0, -1, false, lines)
    vim.bo[fbuf].undolevels = undolevels
    vim.bo[fbuf].buftype = "acwrite"
    vim.bo[fbuf].bufhidden = "wipe"
    vim.bo[fbuf].swapfile = false
    vim.bo[fbuf].modifiable = true
    vim.bo[fbuf].filetype = "docviewform"
    vim.bo[fbuf].modified = false
    vim.b[fbuf].docview = { source = source, view = "form", converter = "darkline forms" }
    vim.bo[fbuf].omnifunc = "v:lua.require'docview.form'.omnifunc"
    vim.bo[fbuf].completefunc = "v:lua.require'docview.form'.omnifunc"
    apply_marks(fbuf, fields, places)
  end)
  if not ok_build then
    return fail_open(tostring(build_err))
  end

  ---@type docview.FormSession
  local s = {
    source = source,
    fields = fields,
    flags = flags,
    places = places,
    preview = nil,
    preview_page = target.page or page or 1,
    backup = nil,
    saving = false,
    viewer = buf,
    viewer_view = viewstate,
    viewer_view_name = state.view,
    prev_bufhidden = prev_bufhidden,
    viewer_dirty = state.view == "pages",
  }
  local ok_start, start_err = pcall(function()
    require("docview.pages").stop(buf)
    torn = true
    vim.bo[buf].bufhidden = "hide"
    M.sessions[fbuf] = s
    api.nvim_win_set_buf(win, fbuf)
    vim.keymap.set("n", "<CR>", on_enter, { buffer = fbuf, silent = true, desc = "Fill or toggle a form field" })
    api.nvim_create_autocmd("BufWriteCmd", {
      group = group,
      buffer = fbuf,
      callback = function(ev)
        M.save(fbuf, ev.file)
      end,
    })
    api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
      group = group,
      buffer = fbuf,
      callback = function()
        M.stop(fbuf)
      end,
    })
    api.nvim_create_autocmd("CursorHold", {
      group = group,
      buffer = fbuf,
      callback = function()
        M.sync_preview(fbuf)
      end,
    })
    local start = places[target.name] or 1
    api.nvim_win_set_cursor(win, { start, 0 })
    vim.cmd("normal! zz")
    s.preview = require("docview.edit").open_preview(source, fbuf, s.preview_page)
  end)
  if not ok_start then
    M.sessions[fbuf] = nil
    close_preview(s)
    return fail_open("could not open the form buffer: " .. tostring(start_err))
  end
  notify(("filling %s: :w saves the PDF, :e returns to the viewer (:e! drops changes); <CR> picks a choice")
    :format(fn.fnamemodify(source, ":t")))
end

return M
