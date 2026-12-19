local docview = require("docview")
local form = require("docview.form")

local function widget(page, x, y, w, h, extra)
  local t = { page = page, rect = { x, y, x + w, y + h }, flags = 4 }
  for k, v in pairs(extra or {}) do
    t[k] = v
  end
  return t
end

local function field(name, kind, opts)
  local f = {
    name = name,
    type = kind,
    options = {},
    choices = {},
    selected = {},
    read_only = false,
    required = false,
    no_export = false,
    multiline = false,
    password = false,
    comb = false,
    actions = {},
    widgets = {},
  }
  for k, v in pairs(opts or {}) do
    f[k] = v
  end
  return f
end

local function forms_doc(fields, extra)
  local doc = {
    schema = "reader.forms/1",
    file = "/tmp/form.pdf",
    count = #fields,
    xfa = false,
    need_appearances = false,
    signatures_exist = false,
    fields = fields,
  }
  for k, v in pairs(extra or {}) do
    doc[k] = v
  end
  return doc
end

local function sample_doc()
  return forms_doc({
    field("name", "text", {
      value = "Ada",
      label = "Student Name",
      widgets = { widget(1, 60, 60, 200, 20) },
    }),
    field("admission", "text", {
      value = "A-1",
      label = "Admission No.",
      read_only = true,
      widgets = { widget(1, 60, 90, 200, 20, { read_only = true }) },
    }),
    field("school", "combo", {
      value = "Select",
      options = { "Select", "Alpha", "Beta" },
      label = "School",
      choices = {
        { export = "Select", display = "Select" },
        { export = "Alpha", display = "Alpha" },
        { export = "Beta", display = "Beta" },
      },
      widgets = { widget(1, 60, 120, 200, 20) },
    }),
    field("mentor", "combo", {
      value = "Select",
      options = { "Select", "yes", "no" },
      label = "Mentor same as Supervisor?",
      choices = {
        { export = "Select", display = "Select" },
        { export = "yes", display = "Yes" },
        { export = "no", display = "No" },
      },
      widgets = { widget(1, 60, 150, 200, 20) },
    }),
    field("free", "combo", {
      value = "a",
      options = { "a", "b" },
      label = "Editable combo",
      editable = true,
      choices = {
        { export = "a", display = "Alpha" },
        { export = "b", display = "Beta" },
      },
      widgets = { widget(1, 60, 170, 200, 20) },
    }),
    field("skills", "list", {
      value = { "Lua", "PDF" },
      options = { "Lua", "Neovim", "PDF" },
      label = "Skills",
      multi = true,
      choices = {
        { export = "Lua", display = "Lua" },
        { export = "Neovim", display = "Neovim" },
        { export = "PDF", display = "PDF" },
      },
      widgets = { widget(1, 60, 200, 200, 60) },
    }),
    field("day", "list", {
      value = "Mon",
      options = { "Mon", "Tue", "Wed" },
      label = "Day",
      widgets = { widget(1, 300, 200, 100, 60) },
    }),
    field("agree", "checkbox", {
      value = "Off",
      checked = false,
      options = { "Yes" },
      label = "I agree",
      widgets = { widget(1, 60, 280, 15, 15, { on_state = "Yes", state = "Off" }) },
    }),
    field("married", "checkbox", {
      value = "Yes",
      checked = true,
      options = { "Yes" },
      label = "Married",
      widgets = { widget(2, 60, 60, 15, 15, { on_state = "Yes", state = "Yes" }) },
    }),
    field("mode", "radio", {
      value = "Online",
      checked = true,
      options = { "Online", "In person" },
      label = "Mode",
      widgets = {
        widget(1, 60, 320, 15, 15, { on_state = "Online", state = "Online" }),
        widget(1, 160, 320, 15, 15, { on_state = "In person", state = "Off" }),
      },
    }),
    field("remarks", "text", {
      value = "line1\n\n  indented\nünïcode",
      default = "line1\n\n  indented\nünïcode",
      multiline = true,
      label = "Remarks",
      widgets = { widget(2, 60, 100, 300, 80) },
    }),
    field("refl", "text", {
      multiline = true,
      label = "Label: with colon",
      widgets = { widget(2, 60, 200, 300, 80) },
    }),
    field("btn", "button", {
      widgets = { widget(2, 400, 100, 60, 20) },
    }),
    field("sig", "signature", {
      label = "Sign here",
      signed = false,
      widgets = { widget(2, 400, 150, 100, 30) },
    }),
  })
end

local function clone(t)
  return vim.deepcopy(t)
end

local function with_config(overrides, fn)
  local old = docview.config
  docview.config = vim.tbl_deep_extend("force", {}, old, overrides or {})
  local ok, err = pcall(fn)
  docview.config = old
  if not ok then
    error(err, 0)
  end
end

local function read(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local data = fd:read("*a")
  fd:close()
  return data
end

local function write(path, data)
  local fd = assert(io.open(path, "wb"))
  fd:write(data)
  fd:close()
end

local function fake_viewer(path, view)
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(b)
  vim.b[b].docview = { source = path, view = view or "text" }
  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "viewer text" })
  return b
end

-- Runs `fn()` with config overrides and stubbed executable/system, restoring all.
-- `system(cmd)` returns (true, result) to fake a command, or nil to run it for real.
local function with_env(opts, fn)
  local old_exec, old_system, old_cfg = vim.fn.executable, vim.system, docview.config
  local cfg = vim.tbl_deep_extend("force", {}, old_cfg, opts.config or {})
  docview.config = cfg
  if opts.bins then
    vim.fn.executable = function(bin)
      local v = opts.bins[bin]
      if v ~= nil then
        if type(v) == "number" then
          return v
        end
        return v and 1 or 0
      end
      return old_exec(bin)
    end
  end
  if opts.system then
    vim.system = function(cmd, sys_opts, on_exit)
      local handled, res = opts.system(cmd, sys_opts, on_exit)
      if handled then
        res = res or { code = 0, signal = 0, stdout = "", stderr = "" }
        if on_exit then
          on_exit(res)
        end
        return {
          wait = function()
            return res
          end,
          kill = function() end,
        }
      end
      return old_system(cmd, sys_opts, on_exit)
    end
  end
  local ok, err = pcall(fn)
  docview.config, vim.fn.executable, vim.system = old_cfg, old_exec, old_system
  if not ok then
    error(err, 0)
  end
end

local function fake_darkline(state)
  return function(cmd, _, on_exit)
    if cmd[1] ~= "darkline" then
      return false
    end
    if cmd[2] == "forms" then
      return true, { code = 0, signal = 0, stdout = vim.json.encode(state.doc), stderr = "" }
    elseif cmd[2] == "annotations" then
      local ann = state.annotations or { schema = "reader.annotations/1", count = 0, annotations = {} }
      return true, { code = 0, signal = 0, stdout = vim.json.encode(ann), stderr = "" }
    elseif cmd[2] == "form" and cmd[3] == "fill" then
      local values, values_path
      for i, arg in ipairs(cmd) do
        if arg == "--json-values" then
          values_path = cmd[i + 1]
          values = table.concat(vim.fn.readfile(values_path), "\n")
        end
      end
      state.tmp_path = values_path
      local tmp_stat = values_path and vim.uv.fs_stat(values_path)
      state.tmp_mode = tmp_stat and tmp_stat.mode
      state.calls[#state.calls + 1] = { argv = cmd, values = values }
      if state.fail then
        local res = state.fail
        if type(res) == "function" then
          res = res(cmd, values)
        end
        return true, res
      end
      if state.after_fill and on_exit then
        state.doc = state.after_fill(state.doc, vim.json.decode(values))
      end
      return true, { code = 0, signal = 0, stdout = '{"schema":"reader.write/1"}', stderr = "" }
    end
    return false
  end
end

test("form fields are ordered by widget page, then top-to-bottom, left-to-right", function()
  local doc = forms_doc({
    field("late", "text", { widgets = { widget(2, 10, 10, 50, 10) } }),
    field("bottom", "text", { widgets = { widget(1, 10, 200, 50, 10) } }),
    field("right", "text", { widgets = { widget(1, 200, 50, 50, 10) } }),
    field("left", "text", { widgets = { widget(1, 50, 50, 50, 10) } }),
    field("top", "text", { widgets = { widget(1, 100, 10, 50, 10) } }),
    field("nowidget", "text", { value = "calc" }),
  })
  local fields = form.prepare(doc)
  local names = {}
  for _, f in ipairs(fields) do
    names[#names + 1] = f.name
  end
  eq({ "top", "left", "right", "bottom", "late", "nowidget" }, names)
  -- No widget: shown, and editable text without a page.
  eq(nil, fields[6].page)
end)

test("form prepare reads editable and multi-select flags from annotations raw /Ff", function()
  local doc = forms_doc({
    field("editable", "combo", {
      value = "a",
      options = { "a", "b" },
      label = "Editable",
      widgets = { widget(1, 10, 10, 50, 20) },
    }),
    field("strict", "combo", {
      value = "a",
      options = { "a", "b" },
      label = "Strict",
      widgets = { widget(1, 10, 40, 50, 20) },
    }),
    field("multi", "list", {
      value = "X",
      options = { "X", "Y" },
      label = "Multi",
      widgets = { widget(1, 10, 70, 50, 40) },
    }),
    field("single", "list", {
      value = "X",
      options = { "X", "Y" },
      label = "Single",
      widgets = { widget(1, 10, 120, 50, 40) },
    }),
  })
  local fields = form.prepare(doc, {
    editable = 131072 + 262144, -- /Combo + /Edit
    strict = 131072,
    multi = 2097152, -- /MultiSelect
    single = 0,
  })
  local by = {}
  for _, f in ipairs(fields) do
    by[f.name] = f
  end
  eq(true, by.editable.editable)
  eq(false, by.strict.editable)
  eq(true, by.multi.multi)
  eq(false, by.single.multi)
  -- A strict combo refuses free text; a multi list accepts several choices.
  local elines = form.render(fields)
  local evals = truthy(form.parse(elines, fields))
  evals.editable = "free text"
  evals.multi = "X, Y"
  evals.single = "X"
  local changed, err = form.validate(fields, evals)
  eq(nil, err)
  eq({ editable = "free text", multi = { "X", "Y" } }, changed)
  evals.strict = "free text"
  local _, serr = form.validate(fields, evals)
  truthy(serr and serr:find("choose one of", 1, true), tostring(serr))
  evals.strict = "a"
  evals.single = "X, Y"
  local _, lerr = form.validate(fields, evals)
  truthy(lerr and lerr:find("choose one of", 1, true), tostring(lerr))
end)

test("form buffer lines parse back to the same values (duplicates, colons, multiline, unicode)", function()
  local fields = form.prepare(sample_doc())
  local lines, places = form.render(fields)
  -- Duplicate labels are kept apart by their position in the buffer.
  local dup = form.prepare(forms_doc({
    field("first", "text", { label = "Name", value = "one", widgets = { widget(1, 10, 10, 50, 10) } }),
    field("second", "text", { label = "Name", value = "two", widgets = { widget(1, 10, 30, 50, 10) } }),
    field("colon", "text", { label = "Time: Start", value = "9:00", widgets = { widget(1, 10, 50, 50, 10) } }),
  }))
  local dlines = form.render(dup)
  eq({
    "── Page 1 ──",
    "Name: one",
    "Name: two",
    "Time: Start: 9:00",
  }, dlines)
  local dvalues = truthy(form.parse(dlines, dup))
  eq({ first = "one", second = "two", colon = "9:00" }, dvalues)

  eq("Label: with colon:", lines[places["refl"]])
  eq("  line1", lines[places["remarks"] + 1])
  eq("", lines[places["remarks"] + 2])
  eq("    indented", lines[places["remarks"] + 3])
  eq("  ünïcode", lines[places["remarks"] + 4])
  eq("Admission No.: A-1", lines[places["admission"]])
  eq("I agree: [ ]", lines[places["agree"]])
  eq("Married: [x]", lines[places["married"]])
  eq("Mode: Online", lines[places["mode"]])
  eq("Editable combo: a", lines[places["free"]])
  eq("btn: (button)", lines[places["btn"]])
  eq("Sign here: (signature)", lines[places["sig"]])

  local values, parsed_places = form.parse(lines, fields)
  truthy(values)
  eq(places, parsed_places)
  for _, f in ipairs(fields) do
    eq(f.initial_ui, values[f.name], f.name)
  end
  local changed, err = form.validate(fields, values, parsed_places)
  eq(nil, err)
  eq({}, changed)
  eq("{\"skills\":[\"Lua\",\"PDF\"]}", form.encode({ skills = { "Lua", "PDF" } }))
end)

test("multiline values keep internal blank lines and survive trailing-whitespace stripping", function()
  local doc = forms_doc({
    field("remarks", "text", {
      label = "Remarks",
      multiline = true,
      value = "Met weekly.\n\nGood progress: on track.",
      widgets = { widget(1, 10, 10, 100, 40) },
    }),
    field("more", "text", {
      label = "More",
      multiline = true,
      value = "one\n\n\ntwo",
      widgets = { widget(1, 10, 60, 100, 40) },
    }),
    field("padded", "text", {
      label = "Padded",
      multiline = true,
      value = "\n\nLeading and trailing\n\n",
      widgets = { widget(1, 10, 110, 100, 40) },
    }),
    field("after", "text", {
      label = "After",
      value = "ok",
      widgets = { widget(1, 10, 160, 100, 20) },
    }),
  })
  local fields = form.prepare(doc)
  eq("Met weekly.\n\nGood progress: on track.", fields[1].initial_ui)
  eq("one\n\n\ntwo", fields[2].initial_ui)
  eq("Leading and trailing", fields[3].initial_ui)

  local lines, places = form.render(fields)
  eq("Met weekly.", lines[places.remarks + 1]:sub(3))
  eq("", lines[places.remarks + 2])
  eq("  Good progress: on track.", lines[places.remarks + 3])
  eq("  one", lines[places.more + 1])
  eq("", lines[places.more + 2])
  eq("", lines[places.more + 3])
  eq("  two", lines[places.more + 4])
  eq("Leading and trailing", lines[places.padded]:match("^Padded: (.+)$"))
  eq("After: ok", lines[places.after])
  for _, line in ipairs(lines) do
    truthy(not line:match("^%s+$"), "rendered a whitespace-only line: " .. vim.inspect(line))
  end

  -- What a 'trim trailing whitespace on save' BufWritePre leaves behind changes nothing.
  local stripped = vim.tbl_map(function(line)
    return (line:gsub("%s+$", ""))
  end, lines)
  local values = truthy(form.parse(stripped, fields))
  eq("Met weekly.\n\nGood progress: on track.", values.remarks)
  eq("one\n\n\ntwo", values.more)
  eq("Leading and trailing", values.padded)
  eq("ok", values.after)
  local changed, err = form.validate(fields, values, places)
  eq(nil, err)
  eq({}, changed, "an untouched multiline field with blank lines was reported changed")

  -- User-typed blank and whitespace-only lines between indented lines belong to the
  -- block; leading/trailing blank lines are trimmed; blank separators are skipped.
  local hand_fields = form.prepare(forms_doc({
    field("remarks", "text", {
      label = "Remarks",
      multiline = true,
      widgets = { widget(1, 10, 10, 100, 40) },
    }),
    field("after", "text", {
      label = "After",
      value = "ok",
      widgets = { widget(1, 10, 60, 100, 20) },
    }),
  }))
  local hand = {
    "── Page 1 ──",
    "Remarks:",
    "",
    "   ",
    "  first",
    "",
    "   ",
    "",
    "  second",
    "",
    "   ",
    "After: ok",
  }
  local hvalues, hplaces = form.parse(hand, hand_fields)
  truthy(hvalues, tostring(hplaces))
  eq(2, hplaces.remarks)
  eq("first\n\n\n\nsecond", hvalues.remarks)
  eq("ok", hvalues.after)

  -- An unindented continuation line after a multiline block gets a helpful error.
  local damaged = clone(lines)
  table.insert(damaged, places.remarks + 3, "Good progress: on track.")
  local bad, perr = form.parse(damaged, fields)
  eq(nil, bad)
  truthy(perr and perr:find("expected", 1, true), tostring(perr))
  truthy(perr and perr:find("indent multi-line text by two spaces", 1, true), tostring(perr))
end)

test("multiline fields accept inline values and inline plus indented blocks", function()
  local function mentor_field(value)
    local opts = {
      label = "Mentor's Name",
      multiline = true,
      widgets = { widget(1, 10, 10, 100, 40) },
    }
    if value ~= nil then
      opts.value = value
    end
    return field("mentor_name", "text", opts)
  end
  local after = field("after", "text", { label = "After", value = "ok", widgets = { widget(1, 10, 100, 100, 20) } })

  -- Inline only on an empty field: accepted as a one-line value.
  local fields = form.prepare(forms_doc({ mentor_field(), after }))
  local lines = form.render(fields)
  eq({ "── Page 1 ──", "Mentor's Name:", "After: ok" }, lines)
  eq(true, fields[1].multiline)
  local edited = clone(lines)
  edited[2] = "Mentor's Name: John Tan"
  local values, places = form.parse(edited, fields)
  truthy(values, tostring(places))
  eq("John Tan", values.mentor_name)
  eq("ok", values.after)
  local changed, err = form.validate(fields, values, places)
  eq(nil, err)
  eq({ mentor_name = "John Tan" }, changed)

  -- A single-line value loaded from the PDF renders inline and isn't reported changed.
  local loaded = form.prepare(forms_doc({ mentor_field("John Tan"), after }))
  local llines, lplaces = form.render(loaded)
  eq({ "── Page 1 ──", "Mentor's Name: John Tan", "After: ok" }, llines)
  local lvalues = truthy(form.parse(llines, loaded))
  eq("John Tan", lvalues.mentor_name)
  local lc, le = form.validate(loaded, lvalues, lplaces)
  eq(nil, le)
  eq({}, lc)
  loaded[1].initial_ui = lvalues.mentor_name
  loaded[2].initial_ui = lvalues.after
  eq(llines, form.render(loaded), "render→parse→render is not stable for an inline value")
  -- Reformatting that same one-line value into a block doesn't make it look changed.
  local reformatted = {
    "── Page 1 ──",
    "Mentor's Name:",
    "  John Tan",
    "After: ok",
  }
  local rvalues = truthy(form.parse(reformatted, loaded))
  eq("John Tan", rvalues.mentor_name)
  local rc, re = form.validate(loaded, rvalues)
  eq(nil, re)
  eq({}, rc, "an inline value reformatted as a block was reported changed")

  -- Empty stays bare; multi-line values keep the indented block and are stable.
  eq({ "── Page 1 ──", "Mentor's Name:", "After: ok" }, form.render(form.prepare(forms_doc({ mentor_field(), after }))))
  local multi = form.prepare(forms_doc({ mentor_field("Line one\n\nLine three"), after }))
  local mlines, mplaces = form.render(multi)
  eq({
    "── Page 1 ──",
    "Mentor's Name:",
    "  Line one",
    "",
    "  Line three",
    "After: ok",
  }, mlines)
  local mvals = truthy(form.parse(mlines, multi))
  eq("Line one\n\nLine three", mvals.mentor_name)
  local mc, me = form.validate(multi, mvals, mplaces)
  eq(nil, me)
  eq({}, mc)
  for i, f in ipairs(multi) do
    multi[i].initial_ui = mvals[f.name]
  end
  eq(mlines, form.render(multi), "render→parse→render is not stable for a block value")

  -- Inline text plus an indented block: the inline text is the first line.
  local hand = {
    "── Page 1 ──",
    "Mentor's Name: First line",
    "  second line",
    "  third line",
    "After: ok",
  }
  local hvals, herr = form.parse(hand, fields)
  truthy(hvals, tostring(herr))
  eq("First line\nsecond line\nthird line", hvals.mentor_name)
  local hc, he = form.validate(fields, hvals)
  eq(nil, he)
  eq({ mentor_name = "First line\nsecond line\nthird line" }, hc)
  -- After reload such a value renders canonically as a block and is stable.
  local canon = form.prepare(forms_doc({ mentor_field(hvals.mentor_name), after }))
  local clines = form.render(canon)
  eq({
    "── Page 1 ──",
    "Mentor's Name:",
    "  First line",
    "  second line",
    "  third line",
    "After: ok",
  }, clines)
  local cvals = truthy(form.parse(clines, canon))
  eq(hvals.mentor_name, cvals.mentor_name)
  for i, f in ipairs(canon) do
    canon[i].initial_ui = cvals[f.name]
  end
  eq(clines, form.render(canon), "render→parse→render is not stable after canonicalizing")

  -- Inline text plus a blocked paragraph after a blank line; paragraph rules unchanged.
  local para = {
    "── Page 1 ──",
    "Mentor's Name: First para",
    "",
    "  Second para",
    "",
    "  Second para line 2",
    "",
    "After: ok",
  }
  eq("First para\n\nSecond para\n\nSecond para line 2", truthy(form.parse(para, fields)).mentor_name)
  local padded = {
    "── Page 1 ──",
    "Mentor's Name: First",
    "",
    "  second",
    "",
    "After: ok",
  }
  eq("First\n\nsecond", truthy(form.parse(padded, fields)).mentor_name)
end)

test("form validation maps display names to export values and reports what changed", function()
  local fields = form.prepare(sample_doc())
  local lines, places = form.render(fields)
  local values = truthy(form.parse(lines, fields))
  local edited = clone(values)
  edited.name = "Grace"
  edited.mentor = "Yes"
  edited.skills = "Lua, Neovim"
  edited.day = "Wed"
  edited.agree = "[x]"
  edited.mode = "In person"
  edited.remarks = "hello\nworld"
  local changed, err = form.validate(fields, edited, places)
  eq(nil, err)
  eq({
    name = "Grace",
    mentor = "yes",
    skills = { "Lua", "Neovim" },
    day = "Wed",
    agree = true,
    mode = "In person",
    remarks = "hello\nworld",
  }, changed)
  -- The loaded radio is "Online"; anything else is a change.
  eq("Online", values.mode)
  -- A cleared list is JSON [], and a cleared radio/combo is "".
  local cleared = clone(values)
  cleared.skills = ""
  cleared.mode = ""
  cleared.school = ""
  changed, err = form.validate(fields, cleared, places)
  eq(nil, err)
  eq({ skills = {}, mode = "", school = "" }, changed)
  eq(
    '{"mode":"","school":"","skills":[]}',
    form.encode(changed)
  )
  -- Script-formatted display text that maps back to the loaded export is no change.
  local same = clone(values)
  same.mentor = "Select"
  same.free = "Alpha"
  changed, err = form.validate(fields, same, places)
  eq(nil, err)
  eq({}, changed)
end)

test("form validation refuses bad choices, checkboxes and read-only edits", function()
  local fields = form.prepare(sample_doc())
  local lines, places = form.render(fields)
  local values = truthy(form.parse(lines, fields))
  local function bad(key, value, needle)
    local edited = clone(values)
    edited[key] = value
    local changed, err = form.validate(fields, edited, places)
    eq(nil, changed, key .. " should not validate")
    truthy(err and err:find(needle, 1, true), tostring(err))
  end
  bad("school", "Nope", "choose one of")
  bad("mentor", "Maybe", "choose one of")
  bad("skills", "Lua, Cobol", "not a choice")
  bad("agree", "yes", "[x] or [ ]")
  bad("mode", "Carrier pigeon", "choose one of")
  bad("admission", "B-2", "read-only")
  bad("btn", "(clicked)", "button")
  bad("sig", "(signed)", "signature")

  -- An editable combo takes free text; a non-editable one does not.
  local editable = clone(values)
  editable.free = "my own answer"
  local changed, err = form.validate(fields, editable, places)
  eq(nil, err)
  eq({ free = "my own answer" }, changed)
  editable.free = "Beta" -- display name of export "b"
  changed, err = form.validate(fields, editable, places)
  eq(nil, err)
  eq({ free = "b" }, changed)

  local locked = form.prepare(forms_doc({
    field("strict", "combo", {
      value = "a",
      options = { "a", "b" },
      label = "Strict",
      choices = {
        { export = "a", display = "Alpha" },
        { export = "b", display = "Beta" },
      },
      widgets = { widget(1, 10, 10, 50, 20) },
    }),
  }))
  local llines = form.render(locked)
  local lvals = truthy(form.parse(llines, locked))
  lvals.strict = "custom text"
  local lc, le = form.validate(locked, lvals)
  eq(nil, lc)
  truthy(le and le:find("choose one of Alpha, Beta", 1, true), tostring(le))

  -- A single-choice list explicitly marked multi = false refuses several values.
  local single = form.prepare(forms_doc({
    field("one", "list", {
      value = "Mon",
      options = { "Mon", "Tue" },
      multi = false,
      widgets = { widget(1, 10, 10, 50, 30) },
    }),
  }))
  local slines = form.render(single)
  local svals = truthy(form.parse(slines, single))
  svals.one = "Mon, Tue"
  local c, e = form.validate(single, svals)
  eq(nil, c)
  truthy(e and e:find("choose one of", 1, true), tostring(e))

  -- A read-only checkbox can't be toggled.
  local ro = form.prepare(forms_doc({
    field("locked", "checkbox", {
      value = "Off",
      checked = false,
      read_only = true,
      options = { "Yes" },
      label = "Locked",
      widgets = { widget(1, 10, 10, 15, 15) },
    }),
  }))
  local rlines = form.render(ro)
  local rvals = truthy(form.parse(rlines, ro))
  eq("[ ]", rvals.locked)
  rvals.locked = "[x]"
  local rc, re = form.validate(ro, rvals)
  eq(nil, rc)
  truthy(re and re:find("read-only", 1, true), tostring(re))
end)

test("form parsing refuses structural damage instead of guessing", function()
  local fields = form.prepare(sample_doc())
  local lines, places = form.render(fields)

  local function damaged(edit, needle)
    local copy = clone(lines)
    edit(copy)
    local values, err = form.parse(copy, fields)
    eq(nil, values)
    truthy(err and err:find(needle, 1, true), tostring(err))
  end
  -- Deleted entry header.
  damaged(function(l)
    table.remove(l, places.school)
  end, "expected")
  -- Added entry header.
  damaged(function(l)
    table.insert(l, 1, "Extra: value")
  end, "expected")
  -- Renamed label.
  damaged(function(l)
    l[places.name] = "Student: Ada"
  end, "expected")
  -- Added line after the last entry.
  damaged(function(l)
    l[#l + 1] = "Another: nope"
  end, "unexpected line")
  -- Unindented line inside a multiline block.
  damaged(function(l)
    l[places.remarks + 1] = "line1"
  end, "expected")
  -- Deleted the last entry.
  damaged(function(l)
    table.remove(l, places.refl)
  end, "missing the entry")
end)

test("the form preview opens on the page's first field and follows entries across pages", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  local edit_mod = require("docview.edit")
  local old_open, old_refresh = edit_mod.open_preview, edit_mod.refresh_preview
  local opened, refreshed = {}, {}
  local pbuf = vim.api.nvim_create_buf(false, true)
  edit_mod.open_preview = function(source, _, page)
    opened[#opened + 1] = { source = source, page = page }
    return pbuf
  end
  edit_mod.refresh_preview = function(source, p, page)
    refreshed[#refreshed + 1] = { source = source, pbuf = p, page = page }
  end
  local ok, err = pcall(function()
    with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = true } } }, function()
      local viewer = fake_viewer(pdf, "pages")
      vim.api.nvim_buf_set_lines(viewer, 0, -1, false, { "── Page 2 of 2 ──", "", "second page text" })
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      form.open()
      local fbuf = vim.api.nvim_get_current_buf()
      local s = form.sessions[fbuf]
      eq(1, #opened)
      eq({ source = pdf, page = 2 }, opened[1])
      eq(2, s.preview_page)
      eq(s.places.married, vim.api.nvim_win_get_cursor(0)[1], "cursor is not on the page's first field")
      -- Moving to an entry on another page refreshes the preview on CursorHold.
      vim.api.nvim_win_set_cursor(0, { s.places.school, 0 })
      vim.api.nvim_exec_autocmds("CursorHold", { buffer = fbuf })
      eq(1, #refreshed)
      eq(1, refreshed[1].page)
      eq(1, s.preview_page)
      form.sync_preview(fbuf)
      eq(1, #refreshed, "same page stays put")
      vim.api.nvim_win_set_cursor(0, { s.places.remarks, 0 })
      form.sync_preview(fbuf)
      eq(2, #refreshed)
      eq(2, refreshed[2].page)
      -- Saving refreshes the preview on the page of the entry under the cursor.
      vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Grace" })
      vim.cmd("write")
      truthy(vim.wait(3000, function()
        return not s.saving and not vim.bo[fbuf].modified
      end))
      eq(3, #refreshed)
      eq(2, refreshed[3].page)
    end)
  end)
  edit_mod.open_preview, edit_mod.refresh_preview = old_open, old_refresh
  if not ok then
    error(err, 0)
  end
end)

test("form save writes only changed values and reloads the script-formatted result", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "original pdf bytes")
  local before = read(pdf)
  local state = {
    doc = sample_doc(),
    calls = {},
  }
  state.after_fill = function(doc, sent)
    -- Simulate a script reformatting the text field and a calculated field changing.
    local new = clone(doc)
    for _, f in ipairs(new.fields) do
      if sent.name and f.name == "name" then
        f.value = "GRACE (formatted)"
      elseif sent.mentor and f.name == "mentor" then
        f.value = sent.mentor
      elseif sent.skills and f.name == "skills" then
        f.value = sent.skills
      elseif sent.agree and f.name == "agree" then
        f.checked = sent.agree
        f.value = sent.agree and "Yes" or "Off"
      elseif sent.mode and f.name == "mode" then
        f.value = sent.mode
        f.checked = sent.mode ~= "Off" and sent.mode ~= ""
      elseif sent.remarks and f.name == "remarks" then
        f.value = sent.remarks
      end
    end
    return new
  end
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false }, form = { scripts = true } } }, function()
    local viewer = fake_viewer(pdf, "text")
    local seen = notifications(function()
      form.open()
    end)
    truthy(seen[1].msg:find("filling form.pdf", 1, true), seen[1].msg)
    local fbuf = vim.api.nvim_get_current_buf()
    truthy(fbuf ~= viewer)
    eq("docview-form://" .. pdf, vim.api.nvim_buf_get_name(fbuf))
    eq("form", vim.b[fbuf].docview.view)
    eq("acwrite", vim.bo[fbuf].buftype)
    eq("docviewform", vim.bo[fbuf].filetype)
    eq("v:lua.require'docview.form'.omnifunc", vim.bo[fbuf].omnifunc)

    local s = truthy(form.sessions[fbuf])
    -- Virtual text shows choices and marks read-only entries without touching lines.
    local ns = vim.api.nvim_get_namespaces()["docview.form"]
    local hints = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(fbuf, ns, 0, -1, { details = true })) do
      local vt = mark[4] and mark[4].virt_text
      if vt then
        hints[#hints + 1] = { row = mark[2] + 1, text = table.concat(vim.tbl_map(function(c) return c[1] end, vt), "") }
      end
    end
    local by_row = {}
    for _, h in ipairs(hints) do
      by_row[h.row] = h.text
    end
    truthy(by_row[s.places.school]:find("choices: Select, Alpha, Beta", 1, true), vim.inspect(by_row))
    truthy(by_row[s.places.skills]:find("comma-separated", 1, true), vim.inspect(by_row))
    truthy(by_row[s.places.admission]:find("(read-only)", 1, true), vim.inspect(by_row))
    truthy(by_row[s.places.btn]:find("(read-only)", 1, true), vim.inspect(by_row))
    local lines = vim.api.nvim_buf_get_lines(fbuf, 0, -1, false)
    local places = s.places
    lines[places.name] = "Student Name: Grace"
    lines[places.mentor] = "Mentor same as Supervisor?: Yes"
    lines[places.skills] = "Skills: Lua, Neovim"
    lines[places.agree] = "I agree: [x]"
    lines[places.mode] = "Mode: In person"
    -- Replace the multiline block's value lines (keep the header, drop the old block).
    local at = places.remarks + 1
    while lines[at] and (lines[at]:sub(1, 2) == "  " or lines[at] == "") do
      table.remove(lines, at)
    end
    table.insert(lines, at, "  first line")
    table.insert(lines, at + 1, "  second line")
    vim.api.nvim_buf_set_lines(fbuf, 0, -1, false, lines)
    vim.api.nvim_win_set_cursor(0, { places.skills, 0 })

    local saved = notifications(function()
      vim.cmd("write")
      truthy(
        vim.wait(3000, function()
          return not s.saving and not vim.bo[fbuf].modified
        end),
        "form save did not finish"
      )
    end)
    eq(1, #state.calls)
    local argv = state.calls[1].argv
    eq({ "darkline", "form", "fill", pdf, "--json-values", argv[6], "--in-place", "--json", "-q" }, argv)
    eq(384, state.tmp_mode % 512, "the temporary values file was not mode 0600")
    eq(nil, vim.uv.fs_stat(state.tmp_path), "the temporary values file was not deleted")
    local sent = vim.json.decode(state.calls[1].values)
    eq({
      name = "Grace",
      mentor = "yes",
      skills = { "Lua", "Neovim" },
      agree = true,
      mode = "In person",
      remarks = "first line\nsecond line",
    }, sent)
    truthy(saved[1].msg:find("previous version kept", 1, true), saved[1].msg)
    truthy(saved[2].msg:find("saved", 1, true), saved[2].msg)
    eq(vim.log.levels.INFO, saved[2].level)

    -- The buffer was reloaded from darkline's fields, preserving the cursor's entry.
    local newlines = vim.api.nvim_buf_get_lines(fbuf, 0, -1, false)
    truthy(table.concat(newlines, "\n"):find("Student Name: GRACE (formatted)", 1, true), table.concat(newlines, "\n"))
    eq("Skills: Lua, Neovim", newlines[form.sessions[fbuf].places.skills])
    eq("Skills: Lua, Neovim", vim.api.nvim_buf_get_lines(fbuf, vim.api.nvim_win_get_cursor(0)[1] - 1, vim.api.nvim_win_get_cursor(0)[1], false)[1])
    eq(false, vim.bo[fbuf].modified)
    eq(true, vim.bo[fbuf].modifiable)
    -- The PDF bytes didn't change only because the stub didn't write them.
    eq(before, read(pdf))
    -- History kept the previous version.
    truthy(#require("docview.history").versions(pdf) >= 1, "no backup was kept")

    -- :e with no changes returns to the viewer and wipes the form buffer.
    vim.cmd("edit")
    eq(viewer, vim.api.nvim_get_current_buf())
    eq(false, vim.api.nvim_buf_is_valid(fbuf))
  end)
end)

test("form save passes --no-scripts when form.scripts is false", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF fake")
  local state = { doc = sample_doc(), calls = {} }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false }, form = { scripts = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Grace" })
    vim.cmd("write")
    truthy(vim.wait(3000, function()
      return not s.saving
    end))
    local argv = state.calls[1].argv
    truthy(vim.tbl_contains(argv, "--no-scripts"), vim.inspect(argv))
  end)
end)

test("a failed fill reports darkline's error, keeps the buffer modified and changes nothing", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local before = read(pdf)
  local state = {
    doc = sample_doc(),
    calls = {},
    fail = {
      code = 2,
      signal = 0,
      stdout = "",
      stderr = '{"schema":"reader.error/1","error":{"code":"invalid_argument","message":"mode takes one of Online, In person","hint":"pick one"}}\n',
    },
  }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.mode - 1, s.places.mode, false, { "Mode: In person" })
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Grace" })
    local seen = notifications(function()
      vim.cmd("write")
      truthy(vim.wait(3000, function()
        return not s.saving
      end), "save did not finish")
    end)
    local last = seen[#seen]
    eq(vim.log.levels.ERROR, last.level)
    truthy(last.msg:find("not saved: mode takes one of Online, In person (pick one)", 1, true), last.msg)
    eq(true, vim.bo[fbuf].modified)
    eq(true, vim.bo[fbuf].modifiable)
    eq(before, read(pdf))
    eq(1, #state.calls)
    -- The user's text is still there.
    eq("Mode: In person", vim.api.nvim_buf_get_lines(fbuf, s.places.mode - 1, s.places.mode, false)[1])
    -- Let the next case leave this modified form buffer without E37.
    vim.bo[fbuf].modified = false
  end)

  -- Non-JSON stderr falls back to the raw text.
  local state2 = {
    doc = sample_doc(),
    calls = {},
    fail = { code = 1, signal = 0, stdout = "", stderr = "darkline exploded\n" },
  }
  with_env({ bins = { darkline = true }, system = fake_darkline(state2), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Grace" })
    local seen = notifications(function()
      vim.cmd("write")
      truthy(vim.wait(3000, function()
        return not s.saving
      end))
    end)
    truthy(seen[#seen].msg:find("not saved: darkline exploded", 1, true), seen[#seen].msg)
    truthy(vim.bo[fbuf].modified)
  end)
end)

test("form validation refuses to write when the buffer is structurally damaged", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Who: Ada" })
    local seen = {}
    local old_notify = vim.notify
    vim.notify = function(msg, level)
      seen[#seen + 1] = { msg = msg, level = level }
    end
    local ok, err = pcall(vim.cmd, "write")
    local reported = vim.wait(1000, function()
      return #seen > 0
    end)
    vim.notify = old_notify
    truthy(ok, "BufWriteCmd raised an error: " .. tostring(err))
    truthy(reported, "no save error was reported")
    eq(0, #state.calls)
    truthy(seen[#seen].msg:find("not saved:", 1, true), seen[#seen].msg)
    truthy(seen[#seen].msg:find("expected", 1, true), seen[#seen].msg)
    eq(vim.log.levels.ERROR, seen[#seen].level)
    truthy(vim.bo[fbuf].modified)
  end)
end)

test("a BufWriteCmd validation error is a normal message without an autocmd error", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Who: Ada" })
    vim.api.nvim_exec2("messages clear", {})
    local ok, err = pcall(vim.cmd, "write")
    truthy(ok, "write failed with an autocmd error: " .. tostring(err))
    vim.wait(100, function()
      return false
    end)
    local msgs = vim.api.nvim_exec2("messages", { output = true }).output
    truthy(msgs:find("not saved:", 1, true), msgs)
    truthy(not msgs:find("Vim(append)", 1, true), msgs)
    truthy(vim.bo[fbuf].modified)
    eq(0, #state.calls)
  end)
end)

test(":w with nothing changed says so and doesn't call darkline", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    local seen = notifications(function()
      vim.cmd("write")
    end)
    truthy(seen[#seen].msg:find("no changes to save", 1, true), seen[#seen].msg)
    eq(0, #state.calls)
    eq(false, vim.bo[fbuf].modified)
    vim.cmd("write") -- now the buffer isn't modified either; still no call
    eq(0, #state.calls)
  end)
end)

test(":e! drops unsaved form edits and :e refuses them with E37", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    local viewer = fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Changed" })
    eq(true, vim.bo[fbuf].modified)
    local ok, err = pcall(vim.cmd, "edit")
    eq(false, ok)
    truthy(tostring(err):find("E37", 1, true), tostring(err))
    eq("form", vim.b[fbuf].docview.view)
    eq(0, #state.calls)
    vim.cmd("edit!")
    eq(viewer, vim.api.nvim_get_current_buf())
    eq(false, vim.api.nvim_buf_is_valid(fbuf))
    eq("text", vim.b[viewer].docview.view)
  end)
end)

test("form open explains why it can't open", function()
  with_config({ edit = { preview = false } }, function()
    -- Not a PDF.
    with_env({ bins = { darkline = true }, system = function()
      return false
    end }, function()
      fake_viewer("/tmp/notes.docx", "text")
      local seen = notifications(form.open)
      eq(vim.log.levels.WARN, seen[1].level)
      truthy(seen[1].msg:find("form filling is PDF-only for now", 1, true), seen[1].msg)
    end)

    -- No darkline.
    with_env({ bins = { darkline = false }, system = function()
      return false
    end }, function()
      fake_viewer("/tmp/form.pdf", "text")
      local seen = notifications(form.open)
      eq(vim.log.levels.WARN, seen[1].level)
      truthy(seen[1].msg:find("form filling needs darkline", 1, true), seen[1].msg)
      truthy(seen[1].msg:find(require("docview.install").hint("darkline"), 1, true), seen[1].msg)
    end)

    -- ghostscript backend disables darkline even when installed.
    with_env({ bins = { darkline = true }, system = function()
      return false
    end, config = { pdf_backend = "ghostscript" } }, function()
      fake_viewer("/tmp/form.pdf", "text")
      local seen = notifications(form.open)
      eq(vim.log.levels.WARN, seen[1].level)
      truthy(seen[1].msg:find("form filling needs darkline", 1, true), seen[1].msg)
      truthy(seen[1].msg:find('pdf_backend = "ghostscript" turns it off', 1, true), seen[1].msg)
      truthy(not seen[1].msg:find("curl -fsSL", 1, true), "no install hint when darkline is already installed")
    end)

    -- No fields.
    with_env({ bins = { darkline = true }, system = function(cmd)
      if cmd[1] == "darkline" and cmd[2] == "forms" then
        return true, { code = 0, signal = 0, stdout = vim.json.encode(forms_doc({})), stderr = "" }
      end
      return false
    end }, function()
      fake_viewer("/tmp/form.pdf", "text")
      local seen = notifications(form.open)
      eq(vim.log.levels.WARN, seen[1].level)
      truthy(seen[1].msg:find("no form fields", 1, true), seen[1].msg)
    end)

    -- XFA-only.
    with_env({ bins = { darkline = true }, system = function(cmd)
      if cmd[1] == "darkline" and cmd[2] == "forms" then
        return true, { code = 0, signal = 0, stdout = vim.json.encode(forms_doc({}, { xfa = true })), stderr = "" }
      end
      return false
    end }, function()
      fake_viewer("/tmp/form.pdf", "text")
      local seen = notifications(form.open)
      eq(vim.log.levels.WARN, seen[1].level)
      truthy(seen[1].msg:find("XFA", 1, true), seen[1].msg)
      truthy(seen[1].msg:find("aren't supported", 1, true), seen[1].msg)
    end)

    -- darkline can't read the form.
    with_env({ bins = { darkline = true }, system = function(cmd)
      if cmd[1] == "darkline" and cmd[2] == "forms" then
        return true, {
          code = 2,
          signal = 0,
          stdout = "",
          stderr = '{"schema":"reader.error/1","error":{"code":"invalid_pdf","message":"not a PDF"}}',
        }
      end
      return false
    end }, function()
      fake_viewer("/tmp/form.pdf", "text")
      local seen = notifications(form.open)
      eq(vim.log.levels.ERROR, seen[1].level)
      truthy(seen[1].msg:find("could not read form fields: not a PDF", 1, true), seen[1].msg)
    end)
  end)
end)

test("the form key is mapped only in PDF viewers and DocviewForm is defined", function()
  local view = require("docview.view")
  eq("gf", docview.config.keymaps.form)
  local pdf = vim.api.nvim_create_buf(false, true)
  vim.b[pdf].docview = { source = "/tmp/a.pdf", view = "text" }
  view.set_keymaps(pdf)
  local found
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(pdf, "n")) do
    if m.lhs == "gf" then
      found = m
    end
  end
  truthy(found, "gf is not mapped in a PDF viewer")
  eq("Fill PDF form fields", found.desc)
  local page = vim.api.nvim_create_buf(false, true)
  vim.b[page].docview = { source = "/tmp/a.pdf", view = "pages" }
  view.set_keymaps(page)
  local page_gf
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(page, "n")) do
    if m.lhs == "gf" then
      page_gf = m
    end
  end
  truthy(page_gf, "gf is not mapped in a PDF page-view buffer")
  eq("Fill PDF form fields", page_gf.desc)

  with_config({ keymaps = { form = false } }, function()
    local off = vim.api.nvim_create_buf(false, true)
    vim.b[off].docview = { source = "/tmp/a.pdf", view = "text" }
    view.set_keymaps(off)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(off, "n")) do
      truthy(m.lhs ~= "gf", "gf should not be mapped when keymaps.form is false")
    end
  end)

  local docx = vim.api.nvim_create_buf(false, true)
  vim.b[docx].docview = { source = "/tmp/a.docx", view = "text" }
  view.set_keymaps(docx)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(docx, "n")) do
    truthy(m.lhs ~= "gf", "gf should not be mapped for non-PDF viewers")
  end
  -- Preview buffers skip the form key too.
  local prev = vim.api.nvim_create_buf(false, true)
  vim.b[prev].docview = { source = "/tmp/a.pdf", view = "preview" }
  view.set_keymaps(prev, { "toggle_view", "edit", "form" })
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(prev, "n")) do
    truthy(m.lhs ~= "gf", "gf should not be mapped in previews")
  end

  local root = vim.env.DOCVIEW_ROOT
  if not root or root == "" then
    root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
  end
  local old = vim.g.loaded_docview
  vim.g.loaded_docview = nil
  local ok, err = pcall(function()
    dofile(root .. "/plugin/docview.lua")
    local cmd = vim.api.nvim_get_commands({}).DocviewForm
    truthy(cmd, "DocviewForm is not defined")
    eq("Fill PDF form fields (needs darkline)", cmd.desc ~= nil and cmd.desc ~= "" and cmd.desc or cmd.definition)
  end)
  vim.g.loaded_docview = old
  if not ok then
    error(err, 0)
  end
end)

local function check_health(opts)
  local lines = {}
  local health = vim.health
  local saved = { start = health.start, ok = health.ok, warn = health.warn, info = health.info, error = health.error }
  health.start = function(name)
    lines[#lines + 1] = { kind = "start", msg = name }
  end
  health.ok = function(msg)
    lines[#lines + 1] = { kind = "ok", msg = msg }
  end
  health.warn = function(msg)
    lines[#lines + 1] = { kind = "warn", msg = msg }
  end
  health.info = function(msg)
    lines[#lines + 1] = { kind = "info", msg = msg }
  end
  health.error = function(msg)
    lines[#lines + 1] = { kind = "error", msg = msg }
  end
  local ok, err = pcall(function()
    with_env({
      bins = opts.bins,
      config = { pdf_backend = opts.backend or "auto", pdf_ocr = opts.ocr },
      system = function(cmd)
        if cmd[1] == "darkline" then
          return true, { code = 0, signal = 0, stdout = "darkline 1.1.0\n", stderr = "" }
        end
        return false
      end,
    }, function()
      require("docview.health").check()
    end)
  end)
  health.start, health.ok, health.warn, health.info, health.error = saved.start, saved.ok, saved.warn, saved.info, saved.error
  if not ok then
    error(err, 0)
  end
  return lines
end

test("checkhealth reports form filling only when darkline is used", function()
  local base_bins = { gs = 1, pdfinfo = 0, pdftotext = 0, mutool = 0, pandoc = 0, zip = 0, unzip = 0, brew = 0 }
  local function bins(darkline)
    local t = vim.deepcopy(base_bins)
    t.darkline = darkline and 1 or 0
    return t
  end
  local used = check_health({ bins = bins(true), backend = "auto" })
  local found
  for _, l in ipairs(used) do
    if l.kind == "ok" and l.msg:find("form", 1, true) and l.msg:find(":DocviewForm", 1, true) then
      found = l.msg
    end
  end
  truthy(found, "no health line says form filling is available")

  local absent = check_health({ bins = bins(false), backend = "auto" })
  for _, l in ipairs(absent) do
    truthy(not l.msg:find("form filling", 1, true) and not l.msg:find(":DocviewForm", 1, true), l.msg)
  end

  local gs_present = check_health({ bins = bins(true), backend = "ghostscript" })
  local gs_absent = check_health({ bins = bins(false), backend = "ghostscript" })
  eq(gs_absent, gs_present)
  for _, l in ipairs(gs_present) do
    truthy(not l.msg:find("darkline", 1, true), l.msg)
  end
end)

test("form mode refuses commands that would discard edits like edit mode does", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local seen = notifications(function()
      docview.toggle()
    end)
    eq(vim.log.levels.WARN, seen[#seen].level)
    truthy(seen[#seen].msg:find("while filling a form", 1, true), seen[#seen].msg)
    seen = notifications(function()
      docview.reload()
    end)
    eq(vim.log.levels.WARN, seen[#seen].level)
    truthy(seen[#seen].msg:find("while filling a form", 1, true), seen[#seen].msg)
    seen = notifications(function()
      require("docview.edit").start()
    end)
    eq(vim.log.levels.WARN, seen[#seen].level)
    truthy(seen[#seen].msg:find("while filling a form", 1, true), seen[#seen].msg)
    eq("form", vim.b[fbuf].docview.view)
    eq(0, #state.calls)
  end)
end)

test(":<CR> toggles a checkbox and a choice can be picked with vim.ui.select", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  local picked
  local old_select = vim.ui.select
  vim.ui.select = function(items, opts, cb)
    picked = { items = items, opts = opts, cb = cb }
  end
  local ok, err = pcall(function()
    with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
      fake_viewer(pdf, "text")
      form.open()
      local fbuf = vim.api.nvim_get_current_buf()
      local s = form.sessions[fbuf]
      -- Checkbox toggles directly.
      vim.api.nvim_win_set_cursor(0, { s.places.agree, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
      eq("I agree: [x]", vim.api.nvim_buf_get_lines(fbuf, s.places.agree - 1, s.places.agree, false)[1])
      vim.api.nvim_win_set_cursor(0, { s.places.agree, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
      eq("I agree: [ ]", vim.api.nvim_buf_get_lines(fbuf, s.places.agree - 1, s.places.agree, false)[1])
      -- Combo opens vim.ui.select with display names, writes the export value.
      vim.api.nvim_win_set_cursor(0, { s.places.mentor, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
      truthy(picked, "vim.ui.select was not called")
      eq("Mentor same as Supervisor?:", picked.opts.prompt)
      eq({ "Select", "Yes", "No" }, { picked.opts.format_item(picked.items[1]), picked.opts.format_item(picked.items[2]), picked.opts.format_item(picked.items[3]) })
      picked.cb(picked.items[3])
      eq("Mentor same as Supervisor?: no", vim.api.nvim_buf_get_lines(fbuf, s.places.mentor - 1, s.places.mentor, false)[1])
      -- Read-only / button entries never toggle.
      local seen = notifications(function()
        vim.api.nvim_win_set_cursor(0, { s.places.admission, 0 })
        vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
      end)
      truthy(seen[#seen].msg:find("read-only", 1, true), seen[#seen].msg)
      eq("Admission No.: A-1", vim.api.nvim_buf_get_lines(fbuf, s.places.admission - 1, s.places.admission, false)[1])
      -- Multi list: selecting toggles in the comma-separated value.
      picked = nil
      vim.api.nvim_win_set_cursor(0, { s.places.skills, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
      truthy(picked)
      picked.cb(picked.items[2]) -- Neovim
      eq("Skills: Lua, PDF, Neovim", vim.api.nvim_buf_get_lines(fbuf, s.places.skills - 1, s.places.skills, false)[1])
    end)
  end)
  vim.ui.select = old_select
  if not ok then
    error(err, 0)
  end
end)

test("completion offers choice display names on a choice entry", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    local value_col = #"Mentor same as Supervisor?: "
    vim.api.nvim_win_set_cursor(0, { s.places.mentor, value_col })
    eq(value_col, form.omnifunc(1, ""))
    eq({ "Select", "Yes", "No" }, form.omnifunc(0, ""))
    -- The option string Neovim calls reaches the same function from Vimscript.
    eq("v:lua.require'docview.form'.omnifunc", vim.bo[fbuf].omnifunc)
    vim.g.docview_form_test = nil
    vim.cmd("let g:docview_form_test = " .. vim.bo[fbuf].omnifunc .. "(1, '')")
    eq(value_col, vim.g.docview_form_test)
    vim.cmd("let g:docview_form_test = " .. vim.bo[fbuf].omnifunc .. "(0, 'S')")
    eq({ "Select" }, vim.g.docview_form_test)
    vim.g.docview_form_test = nil
    -- After a comma on a list entry it completes only the next choice.
    vim.api.nvim_buf_set_lines(fbuf, s.places.skills - 1, s.places.skills, false, { "Skills: Lua, L" })
    vim.api.nvim_win_set_cursor(0, { s.places.skills, #"Skills: Lua, " })
    eq(#"Skills: Lua, ", form.omnifunc(1, ""))
    eq({ "Lua" }, form.omnifunc(0, "L"))
    -- Text fields don't offer choices.
    vim.api.nvim_win_set_cursor(0, { s.places.name, 0 })
    eq(-3, form.omnifunc(1, ""))
  end)
end)

test("form open refuses duplicate field names before opening a buffer", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = {
    doc = forms_doc({
      field("same", "text", { label = "First", value = "a", widgets = { widget(1, 10, 10, 50, 20) } }),
      field("same", "text", { label = "Second", value = "b", widgets = { widget(1, 10, 40, 50, 20) } }),
    }),
    calls = {},
  }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    local viewer = fake_viewer(pdf, "text")
    local seen = notifications(form.open)
    eq(1, #seen)
    eq(vim.log.levels.ERROR, seen[1].level)
    truthy(seen[1].msg:find('more than one field is named "same"', 1, true), seen[1].msg)
    eq(viewer, vim.api.nvim_get_current_buf())
    eq("text", vim.b[viewer].docview.view)
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      truthy(not vim.api.nvim_buf_get_name(b):find("docview-form://", 1, true), "an orphan form buffer was created")
    end
    eq(nil, next(form.sessions))
  end)
end)

test("history restore refuses while a modified form is open and closes an unmodified one", function()
  local history = require("docview.history")
  local function version_of(file)
    return { file = file, time = history.time_of(vim.fs.basename(file)) }
  end

  -- A modified form blocks restore, like edit mode.
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "version zero")
  local version = truthy(history.backup(pdf))
  write(pdf, "version one")
  local state = { doc = sample_doc(), calls = {} }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Unsaved" })
    local seen = notifications(function()
      eq(nil, history.restore(pdf, version_of(version), { confirm = false }))
    end)
    local last = seen[#seen]
    eq(vim.log.levels.WARN, last.level)
    truthy(last.msg:find("unsaved edits", 1, true), last.msg)
    eq("version one", read(pdf))
    eq(true, vim.bo[fbuf].modified)
    eq("form", vim.b[fbuf].docview.view)
    eq("Student Name: Unsaved", vim.api.nvim_buf_get_lines(fbuf, s.places.name - 1, s.places.name, false)[1])
    vim.bo[fbuf].modified = false
    vim.api.nvim_buf_delete(fbuf, { force = true })
  end)

  -- An unmodified form is closed properly and its viewer gets the restored version;
  -- the form buffer is never re-rendered as a viewer.
  write(pdf, "version zero")
  local version2 = truthy(history.backup(pdf))
  write(pdf, "version one")
  local state2 = { doc = sample_doc(), calls = {} }
  local docview = require("docview")
  local old_render = docview.render
  local rendered = {}
  docview.render = function(buf, path, view)
    rendered[#rendered + 1] = {
      buf = buf,
      path = path,
      view = view,
      was_form = vim.b[buf].docview and vim.b[buf].docview.view == "form" or false,
    }
  end
  local ok, err = pcall(function()
    with_env({ bins = { darkline = true }, system = fake_darkline(state2), config = { edit = { preview = false } } }, function()
      local viewer = fake_viewer(pdf, "text")
      form.open()
      local fbuf = vim.api.nvim_get_current_buf()
      eq(false, vim.bo[fbuf].modified)
      local restored, seen
      seen = notifications(function()
        restored = history.restore(pdf, version_of(version2), { confirm = false })
      end)
      eq(true, restored)
      truthy(seen[#seen].msg:find("restored", 1, true), seen[#seen].msg)
      eq("version zero", read(pdf))
      eq(false, vim.api.nvim_buf_is_valid(fbuf))
      eq(viewer, vim.api.nvim_get_current_buf())
      eq("text", vim.b[viewer].docview.view)
      local saw_viewer, saw_form = false, false
      for _, r in ipairs(rendered) do
        if r.buf == viewer then
          saw_viewer = true
        end
        if r.buf == fbuf or r.was_form then
          saw_form = true
        end
      end
      truthy(saw_viewer, "the viewer was not re-rendered after restore")
      truthy(not saw_form, "the form buffer was passed to docview.render")
    end)
  end)
  docview.render = old_render
  if not ok then
    error(err, 0)
  end
end)

test("form open handles a newline in a single-line field value", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = {
    doc = forms_doc({
      field("notes", "text", {
        label = "Notes",
        value = "first\nsecond",
        widgets = { widget(1, 10, 10, 200, 40) },
      }),
      field("after", "text", {
        label = "After",
        value = "ok",
        widgets = { widget(1, 10, 60, 200, 20) },
      }),
    }),
    calls = {},
  }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    local seen = notifications(form.open)
    truthy(seen[1].msg:find("filling form.pdf", 1, true), seen[1].msg)
    local fbuf = vim.api.nvim_get_current_buf()
    eq("form", vim.b[fbuf].docview.view)
    eq({ "── Page 1 ──", "Notes:", "  first", "  second", "After: ok" }, vim.api.nvim_buf_get_lines(fbuf, 0, -1, false))
    local s = form.sessions[fbuf]
    eq(true, s.fields[1].multiline)
    local changed, verr = form.validate(s.fields, truthy(form.parse(vim.api.nvim_buf_get_lines(fbuf, 0, -1, false), s.fields)))
    eq(nil, verr)
    eq({}, changed)
  end)

  -- Pure rendering/parsing of the same shape.
  local fields = form.prepare(forms_doc({
    field("notes", "text", { label = "Notes", value = "first\nsecond", widgets = { widget(1, 10, 10, 200, 40) } }),
    field("after", "text", { label = "After", value = "ok", widgets = { widget(1, 10, 60, 200, 20) } }),
  }))
  eq(true, fields[1].multiline)
  local lines = form.render(fields)
  eq({ "── Page 1 ──", "Notes:", "  first", "  second", "After: ok" }, lines)
  eq("first\nsecond", truthy(form.parse(lines, fields)).notes)
end)

test("form open is transactional when setting up the form fails", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  local edit_mod = require("docview.edit")
  local old_open = edit_mod.open_preview
  edit_mod.open_preview = function()
    error("preview exploded")
  end
  local docview = require("docview")
  local old_render = docview.render
  local rendered = {}
  docview.render = function(buf, path, view)
    rendered[#rendered + 1] = {
      buf = buf,
      path = path,
      view = view,
      was_form = vim.b[buf].docview and vim.b[buf].docview.view == "form" or false,
    }
  end
  local ok, err = pcall(function()
    with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = true } } }, function()
      local viewer = fake_viewer(pdf, "pages")
      local prev_hidden = vim.bo[viewer].bufhidden
      local seen = notifications(form.open)
      local last = seen[#seen]
      eq(vim.log.levels.ERROR, last.level)
      truthy(last.msg:find("preview exploded", 1, true), last.msg)
      eq(viewer, vim.api.nvim_get_current_buf())
      eq("pages", vim.b[viewer].docview.view)
      eq(prev_hidden, vim.bo[viewer].bufhidden)
      eq(1, #rendered)
      eq(viewer, rendered[1].buf)
      eq(pdf, rendered[1].path)
      eq("pages", rendered[1].view)
      truthy(not rendered[1].was_form)
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        truthy(not vim.api.nvim_buf_get_name(b):find("docview-form://", 1, true), "an orphan form buffer was left open")
      end
      eq(nil, next(form.sessions), "a form session was left behind")
    end)
  end)
  edit_mod.open_preview = old_open
  docview.render = old_render
  if not ok then
    error(err, 0)
  end
end)

test("a stale loaded choice value doesn't block saving other fields", function()
  local fields = form.prepare(forms_doc({
    field("school", "combo", {
      value = "Stale",
      options = { "A", "B" },
      label = "School",
      choices = {
        { export = "A", display = "A" },
        { export = "B", display = "B" },
      },
      widgets = { widget(1, 10, 10, 50, 20) },
    }),
    field("name", "text", { value = "Ada", label = "Name", widgets = { widget(1, 10, 40, 50, 20) } }),
  }))
  local lines = form.render(fields)
  local values = truthy(form.parse(lines, fields))
  eq("Stale", values.school)
  values.name = "Grace"
  local changed, err = form.validate(fields, values)
  eq(nil, err)
  eq({ name = "Grace" }, changed)
  values.school = "Not a choice"
  local c, e = form.validate(fields, values)
  eq(nil, c)
  truthy(e and e:find("choose one of", 1, true), tostring(e))
  values.school = "B"
  local c2, e2 = form.validate(fields, values)
  eq(nil, e2)
  eq({ name = "Grace", school = "B" }, c2)
end)

test("form labels are trimmed and tabs and newlines become spaces", function()
  local fields = form.prepare(forms_doc({
    field("a", "text", {
      label = "  Student\tName\r\n",
      value = "Ada",
      widgets = { widget(1, 10, 10, 50, 20) },
    }),
    field("b", "text", {
      label = "  Remarks  ",
      multiline = true,
      value = "one\ntwo",
      widgets = { widget(1, 10, 40, 50, 40) },
    }),
    field("c", "text", {
      label = "\t\r\n",
      value = "x",
      widgets = { widget(1, 10, 90, 50, 20) },
    }),
  }))
  eq("Student Name", fields[1].display_label)
  eq("Remarks", fields[2].display_label)
  eq("c", fields[3].display_label)
  local lines = form.render(fields)
  eq("Student Name: Ada", lines[2])
  eq("Remarks:", lines[3])
  eq("  one", lines[4])
  eq("  two", lines[5])
  local values = truthy(form.parse(lines, fields))
  eq("one\ntwo", values.b)
  local changed, err = form.validate(fields, values)
  eq(nil, err)
  eq({}, changed)
end)

test("list choices containing commas: single lists never split, multi lists try the whole value first", function()
  local fields = form.prepare(forms_doc({
    field("single", "list", {
      value = "C",
      options = { "A, B", "C" },
      multi = false,
      label = "Single",
      widgets = { widget(1, 10, 10, 50, 40) },
    }),
    field("multi", "list", {
      options = { "A, B", "C" },
      multi = true,
      label = "Multi",
      widgets = { widget(1, 10, 60, 50, 40) },
    }),
    field("skills", "list", {
      options = { "Lua", "Neovim" },
      multi = true,
      label = "Skills",
      widgets = { widget(1, 10, 110, 50, 40) },
    }),
  }))
  local lines = form.render(fields)
  local values = truthy(form.parse(lines, fields))
  values.single = "A, B"
  values.multi = "A, B"
  values.skills = "Lua, Neovim"
  local changed, err = form.validate(fields, values)
  eq(nil, err)
  eq({ single = "A, B", multi = "A, B", skills = { "Lua", "Neovim" } }, changed)
  -- A comma-containing choice can't be combined with others through the comma list.
  values.single = "A, B, C"
  local c1, e1 = form.validate(fields, values)
  eq(nil, c1)
  truthy(e1 and e1:find("choose one of", 1, true), tostring(e1))
  values.single = "C"
  values.multi = "A, B, C"
  local c2, e2 = form.validate(fields, values)
  eq(nil, c2)
  truthy(e2 and e2:find("is not a choice", 1, true), tostring(e2))
end)

test("password fields are shown masked and never written", function()
  local fields = form.prepare(forms_doc({
    field("secret", "text", {
      label = "Password",
      password = true,
      value = "hunter2",
      widgets = { widget(1, 10, 10, 100, 20) },
    }),
  }))
  local lines = form.render(fields)
  eq({ "── Page 1 ──", "Password: (password, not shown)" }, lines)
  truthy(not table.concat(lines, "\n"):find("hunter2", 1, true))
  local values = truthy(form.parse(lines, fields))
  local changed, err = form.validate(fields, values)
  eq(nil, err)
  eq({}, changed)
  values.secret = "new password"
  local c, e = form.validate(fields, values)
  eq(nil, c)
  truthy(e and e:find("read-only", 1, true), tostring(e))
end)

test("form open refuses earlier versions kept in the history", function()
  local history = require("docview.history")
  local source = history.root() .. "/abcdef123456/form.pdf"
  local state = { doc = sample_doc(), calls = {} }
  local called = false
  with_env({
    bins = { darkline = true },
    system = function()
      called = true
      return false
    end,
    config = { edit = { preview = false } },
  }, function()
    fake_viewer(source, "text")
    local seen = notifications(form.open)
    eq(vim.log.levels.WARN, seen[1].level)
    truthy(seen[1].msg:find("earlier version", 1, true), seen[1].msg)
    truthy(seen[1].msg:find(":DocviewHistory", 1, true), seen[1].msg)
    eq(false, called, "darkline was run for a history version")
    eq("text", vim.b.docview.view)
  end)
end)

test("a timed-out fill is reported and leaves the buffer editable and modified", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local before = read(pdf)
  local state = {
    doc = sample_doc(),
    calls = {},
    fail = { code = 124, signal = 15, stdout = "", stderr = "" },
  }
  with_env({
    bins = { darkline = true },
    system = fake_darkline(state),
    config = { edit = { preview = false }, timeout = 1000 },
  }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Grace" })
    local seen = notifications(function()
      vim.cmd("write")
      truthy(vim.wait(3000, function()
        return not s.saving
      end), "save did not finish")
    end)
    local last = seen[#seen]
    eq(vim.log.levels.ERROR, last.level)
    truthy(last.msg:find("not saved: timed out after 1 s", 1, true), last.msg)
    eq(true, vim.bo[fbuf].modified)
    eq(true, vim.bo[fbuf].modifiable)
    eq(before, read(pdf))
    eq(1, #state.calls)
  end)
end)

test("an error while reloading after a fill doesn't leave the save locked", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Grace" })
    local old_render = form.render
    form.render = function()
      error("render exploded")
    end
    local seen = notifications(function()
      vim.cmd("write")
      truthy(vim.wait(3000, function()
        return not s.saving
      end), "save stayed locked after a reload error")
    end)
    form.render = old_render
    eq(false, s.saving)
    eq(true, vim.bo[fbuf].modifiable)
    eq(vim.log.levels.ERROR, seen[#seen].level)
    truthy(seen[#seen].msg:find("render exploded", 1, true), seen[#seen].msg)
  end)
end)

test("a form buffer wiped while its fill is in flight finishes without error", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  local docview = require("docview")
  local old_render = docview.render
  local rendered = {}
  docview.render = function(buf, path, view)
    rendered[#rendered + 1] = { buf = buf, path = path, view = view }
  end
  local ok, err = pcall(function()
    with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
      local viewer = fake_viewer(pdf, "text")
      form.open()
      local fbuf = vim.api.nvim_get_current_buf()
      local s = form.sessions[fbuf]
      vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Grace" })
      local seen = notifications(function()
        vim.cmd("write")
        vim.cmd("bd!")
        truthy(vim.wait(3000, function()
          return #rendered > 0
        end), "fill callback did not report")
      end)
      eq(false, vim.api.nvim_buf_is_valid(fbuf))
      local saved
      for _, m in ipairs(seen) do
        if m.msg:find("saved", 1, true) then
          saved = m
        end
      end
      truthy(saved, vim.inspect(seen))
      eq(vim.log.levels.INFO, saved.level)
      local saw_viewer = false
      for _, r in ipairs(rendered) do
        if r.buf == viewer then
          saw_viewer = true
        end
      end
      truthy(saw_viewer, "an open viewer was not refreshed after the background fill")
    end)
  end)
  docview.render = old_render
  if not ok then
    error(err, 0)
  end
end)

test("edit.backup = session keeps one form backup across two saves", function()
  local history = require("docview.history")
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "pdf version zero")
  local state = { doc = sample_doc(), calls = {} }
  state.after_fill = function(doc, sent)
    local new = clone(doc)
    for _, f in ipairs(new.fields) do
      if sent.name and f.name == "name" then
        f.value = sent.name
      end
    end
    -- Actually change the file so a second backup (if made) would be a distinct version.
    write(pdf, "pdf after " .. tostring(sent.name or ""))
    return new
  end
  with_env({
    bins = { darkline = true },
    system = fake_darkline(state),
    config = { edit = { preview = false, backup = "session" } },
  }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: First" })
    vim.cmd("write")
    truthy(vim.wait(3000, function()
      return not s.saving and not vim.bo[fbuf].modified
    end), "first save did not finish")
    eq(1, #history.versions(pdf))
    eq("pdf after First", read(pdf))
    s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Second" })
    vim.cmd("write")
    truthy(vim.wait(3000, function()
      return not s.saving and not vim.bo[fbuf].modified
    end), "second save did not finish")
    eq("pdf after Second", read(pdf))
    eq(1, #history.versions(pdf), "a second backup was kept with edit.backup = session")
  end)
end)

test("omnifunc works on an empty choice entry without a trailing space", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = {
    doc = forms_doc({
      field("school", "combo", {
        value = "Select",
        options = { "Select", "Alpha", "Beta" },
        label = "School",
        choices = {
          { export = "Select", display = "Select" },
          { export = "Alpha", display = "Alpha" },
          { export = "Beta", display = "Beta" },
        },
        widgets = { widget(1, 10, 10, 50, 20) },
      }),
    }),
    calls = {},
  }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    vim.api.nvim_buf_set_lines(fbuf, s.places.school - 1, s.places.school, false, { "School:" })
    local want = {
      { word = " Select", abbr = "Select" },
      { word = " Alpha", abbr = "Alpha" },
      { word = " Beta", abbr = "Beta" },
    }
    -- Normal-mode cursor sits on the colon (clamped to the last byte).
    vim.api.nvim_win_set_cursor(0, { s.places.school, #"School:" - 1 })
    eq(#"School:", form.omnifunc(1, ""))
    eq(want, form.omnifunc(0, ""))
    -- Insert mode puts the cursor after the colon; inserting the word keeps the space
    -- after the colon so the line still parses on save.
    vim.cmd("startinsert!")
    vim.api.nvim_win_set_cursor(0, { s.places.school, #"School:" })
    local start = form.omnifunc(1, "")
    eq(#"School:", start)
    local items = form.omnifunc(0, "")
    eq(want, items)
    vim.cmd("stopinsert")
    local completed = ("School:"):sub(1, start) .. items[2].word
    eq("School: Alpha", completed)
    local values, err = form.parse({ "── Page 1 ──", completed }, s.fields)
    truthy(values, tostring(err))
    eq("Alpha", values.school)
  end)
end)

test("comma choices work in list pickers and completion", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = {
    doc = forms_doc({
      field("single", "list", {
        value = "C",
        options = { "A, B", "C" },
        multi = false,
        label = "Single",
        choices = {
          { export = "A, B", display = "A, B" },
          { export = "C", display = "C" },
        },
        widgets = { widget(1, 10, 10, 50, 40) },
      }),
      field("multi", "list", {
        options = { "A, B", "C" },
        multi = true,
        label = "Multi",
        choices = {
          { export = "A, B", display = "A, B" },
          { export = "C", display = "C" },
        },
        widgets = { widget(1, 10, 60, 50, 40) },
      }),
      field("skills", "list", {
        options = { "Lua", "Neovim" },
        multi = true,
        label = "Skills",
        choices = {
          { export = "Lua", display = "Lua" },
          { export = "Neovim", display = "Neovim" },
        },
        widgets = { widget(1, 10, 110, 50, 40) },
      }),
    }),
    calls = {},
  }
  local picked
  local old_select = vim.ui.select
  vim.ui.select = function(items, opts, cb)
    picked = { items = items, opts = opts, cb = cb }
  end
  local ok, err = pcall(function()
    with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
      fake_viewer(pdf, "text")
      form.open()
      local fbuf = vim.api.nvim_get_current_buf()
      local s = form.sessions[fbuf]

      -- Single-select list: whole value is one choice.
      vim.api.nvim_win_set_cursor(0, { s.places.single, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
      truthy(picked)
      picked.cb(picked.items[1])
      eq("Single: A, B", vim.api.nvim_buf_get_lines(fbuf, s.places.single - 1, s.places.single, false)[1])

      -- Multi-select list: whole comma-containing choice first.
      picked = nil
      vim.api.nvim_win_set_cursor(0, { s.places.multi, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
      truthy(picked)
      picked.cb(picked.items[1])
      eq("Multi: A, B", vim.api.nvim_buf_get_lines(fbuf, s.places.multi - 1, s.places.multi, false)[1])

      -- Single-select list never splits on commas in completion, even with a comma typed.
      vim.api.nvim_buf_set_lines(fbuf, s.places.single - 1, s.places.single, false, { "Single: A, " })
      vim.cmd("startinsert!")
      vim.api.nvim_win_set_cursor(0, { s.places.single, #"Single: A, " })
      eq(#"Single: ", form.omnifunc(1, ""))
      eq({ "A, B" }, form.omnifunc(0, "A, "))
      vim.cmd("stopinsert")

      -- Multi-select list: a choice starting with the whole typed prefix keeps completion
      -- at the value start; otherwise it splits at the comma.
      vim.api.nvim_buf_set_lines(fbuf, s.places.multi - 1, s.places.multi, false, { "Multi: A, " })
      vim.cmd("startinsert!")
      vim.api.nvim_win_set_cursor(0, { s.places.multi, #"Multi: A, " })
      eq(#"Multi: ", form.omnifunc(1, ""))
      eq({ "A, B" }, form.omnifunc(0, "A, "))
      vim.cmd("stopinsert")
      vim.api.nvim_buf_set_lines(fbuf, s.places.skills - 1, s.places.skills, false, { "Skills: Lua, " })
      vim.cmd("startinsert!")
      vim.api.nvim_win_set_cursor(0, { s.places.skills, #"Skills: Lua, " })
      eq(#"Skills: Lua, ", form.omnifunc(1, ""))
      eq({ "Lua", "Neovim" }, form.omnifunc(0, ""))
      vim.cmd("stopinsert")
    end)
  end)
  vim.ui.select = old_select
  if not ok then
    error(err, 0)
  end
end)

test("docview's BufReadCmd ignores docview-preview:// URIs", function()
  local docview = require("docview")
  docview.register()
  local uri = "docview-preview:///tmp/not-a-real-preview.pdf"
  local ok, err = pcall(vim.cmd, "edit " .. vim.fn.fnameescape(uri))
  truthy(ok, "edit on a preview URI failed: " .. tostring(err))
  eq(uri, vim.api.nvim_buf_get_name(0))
  eq(nil, vim.b.docview)
  eq({ "" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
end)

test("darkline fills a real PDF form end to end", function()
  skip_unless("darkline")
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  local function run(args)
    local r = vim.system(args, { text = true }):wait()
    assert(r.code == 0, vim.inspect(r))
    return r.stdout
  end
  run({ "darkline", "create", "-o", pdf, "--pages", "2", "-q" })
  run({
    "darkline", "form", "add", pdf, "--in-place", "-q", "--name", "student", "--type", "text",
    "-p", "1", "--box", "60,60,200,20", "--label", "Student Name",
  })
  run({
    "darkline", "form", "add", pdf, "--in-place", "-q", "--name", "admission", "--type", "text",
    "-p", "1", "--box", "60,90,200,20", "--label", "Admission No.", "--read-only", "--default", "A-1",
  })
  run({
    "darkline", "form", "add", pdf, "--in-place", "-q", "--name", "mentor_name", "--type", "multiline",
    "-p", "1", "--box", "300,90,200,40", "--label", "Mentor's Name",
  })
  run({
    "darkline", "form", "add", pdf, "--in-place", "-q", "--name", "school", "--type", "combo",
    "-p", "1", "--box", "60,120,200,20", "--label", "School", "--options", "Select,Alpha,Beta",
    "--default", "Select",
  })
  run({
    "darkline", "form", "add", pdf, "--in-place", "-q", "--name", "mentor", "--type", "combo",
    "-p", "1", "--box", "300,120,200,20", "--label", "Mentor same as Supervisor?",
    "--options", "Select,Yes,No", "--default", "Select", "--editable",
  })
  run({
    "darkline", "form", "add", pdf, "--in-place", "-q", "--name", "skills", "--type", "list",
    "-p", "1", "--box", "60,180,200,60", "--label", "Skills", "--options", "Lua,Neovim,PDF", "--multi",
  })
  run({
    "darkline", "form", "add", pdf, "--in-place", "-q", "--name", "agree", "--type", "checkbox",
    "-p", "1", "--box", "60,260,15,15", "--label", "I agree",
  })
  run({
    "darkline", "form", "add", pdf, "--in-place", "-q", "--name", "mode", "--type", "radio",
    "--label", "Mode", "--radio-option", "Online@1:60,300,15,15", "--radio-option", "In person@1:160,300,15,15",
  })
  run({
    "darkline", "form", "add", pdf, "--in-place", "-q", "--name", "remarks", "--type", "multiline",
    "-p", "2", "--box", "60,100,300,80", "--label", "Remarks",
  })
  local before = read(pdf)
  with_config({ edit = { preview = false }, form = { scripts = true } }, function()
    local viewer = fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    eq("form", vim.b[fbuf].docview.view)
    local s = truthy(form.sessions[fbuf])
    local initial = vim.api.nvim_buf_get_lines(fbuf, 0, -1, false)
    local initial_text = table.concat(initial, "\n")
    for _, wanted in ipairs({
      "Student Name:",
      "Admission No.: A-1",
      "Mentor's Name:",
      "School: Select",
      "Skills:",
      "I agree: [ ]",
      "Mode:",
      "Remarks:",
    }) do
      truthy(initial_text:find(wanted, 1, true), wanted .. " missing from:\n" .. initial_text)
    end
    -- Edit the buffer as a user would: replace entry lines and the multiline block.
    local out = {}
    local i = 1
    while i <= #initial do
      local line = initial[i]
      if line:match("^Student Name:") then
        out[#out + 1] = "Student Name: Grace Hopper"
      elseif line:match("^Mentor's Name:") then
        -- A one-line value typed inline on a multiline field.
        out[#out + 1] = "Mentor's Name: John Tan"
      elseif line:match("^School:") then
        out[#out + 1] = "School: Beta"
      elseif line:match("^Mentor same as Supervisor%?:") then
        out[#out + 1] = "Mentor same as Supervisor?: Dr. Rivera"
      elseif line:match("^Skills:") then
        out[#out + 1] = "Skills: Lua, PDF"
      elseif line:match("^I agree:") then
        out[#out + 1] = "I agree: [x]"
      elseif line:match("^Mode:") then
        out[#out + 1] = "Mode: In person"
      elseif line:match("^Remarks:") then
        out[#out + 1] = "Remarks:"
        out[#out + 1] = "  Worked on forms"
        out[#out + 1] = ""
        out[#out + 1] = "  and previews"
        i = i + 1
        while i <= #initial and initial[i]:sub(1, 2) == "  " do
          i = i + 1
        end
      else
        out[#out + 1] = line
      end
      if not line:match("^Remarks:") then
        i = i + 1
      end
    end
    local school_line
    for idx, line in ipairs(out) do
      if line:match("^School:") then
        school_line = idx
      end
    end
    vim.api.nvim_buf_set_lines(fbuf, 0, -1, false, out)
    vim.api.nvim_win_set_cursor(0, { school_line, 0 })
    local seen = notifications(function()
      vim.cmd("write")
      truthy(
        vim.wait(15000, function()
          return not s.saving and not vim.bo[fbuf].modified
        end),
        "real darkline fill did not finish: " .. vim.inspect(seen)
      )
    end)
    local saved_msg
    for _, m in ipairs(seen) do
      if m.level ~= vim.log.levels.ERROR and m.msg:find("saved", 1, true) then
        saved_msg = m.msg
      end
    end
    truthy(saved_msg, "real darkline fill did not save: " .. vim.inspect(seen))
    -- The cursor stayed on the School entry after the redraw.
    local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
    local at_cursor = vim.api.nvim_buf_get_lines(fbuf, cursor_line - 1, cursor_line, false)[1]
    truthy(at_cursor:match("^School: Beta$"), at_cursor)
    local after_save = vim.api.nvim_buf_get_lines(fbuf, 0, -1, false)
    local after_text = table.concat(after_save, "\n")
    truthy(after_text:find("Mentor's Name: John Tan", 1, true), "inline multiline value not shown after reload:\n" .. after_text)
    truthy(#require("docview.history").versions(pdf) >= 1, "no backup was kept")
    truthy(read(pdf) ~= before, "the PDF was not updated")

    local filled = vim.json.decode(run({ "darkline", "forms", pdf, "--json", "--filled", "-q" }))
    local by_name = {}
    for _, f in ipairs(filled.fields) do
      by_name[f.name] = f
    end
    eq("Grace Hopper", by_name.student.value)
    eq("A-1", by_name.admission.value)
    eq("John Tan", by_name.mentor_name.value)
    eq("Beta", by_name.school.value)
    eq("Dr. Rivera", by_name.mentor.value)
    eq({ "Lua", "PDF" }, by_name.skills.value)
    eq(true, by_name.agree.checked)
    eq("Yes", by_name.agree.value)
    eq("In person", by_name.mode.value)
    eq(true, by_name.mode.checked)
    eq("Worked on forms\n\nand previews", by_name.remarks.value)

    -- :e returns to the viewer (the PDF's text view, refreshed after the save).
    vim.cmd("edit")
    eq(viewer, vim.api.nvim_get_current_buf())
    eq(false, vim.api.nvim_buf_is_valid(fbuf))
  end)
end)

test("type = multiline fields are writable, CR/CRLF normalize, and list multi inference isn't clobbered", function()
  local doc = forms_doc({
    field("notes", "multiline", {
      value = "first\r\nsecond\rthird",
      label = "Notes",
      widgets = { widget(1, 10, 10, 100, 40) },
    }),
    field("single_cr", "text", {
      value = "line1\rline2",
      label = "Single CR",
      widgets = { widget(1, 10, 60, 100, 20) },
    }),
    field("bad_combo", "combo", {
      value = "stale\nvalue",
      options = { "A", "B" },
      label = "Bad Combo",
      choices = { { export = "A", display = "A" }, { export = "B", display = "B" } },
      widgets = { widget(1, 10, 90, 100, 20) },
    }),
    field("multi_list", "list", {
      value = { "A", "B" },
      options = { "A", "B", "C" },
      label = "Multi List",
      choices = {
        { export = "A", display = "A" },
        { export = "B", display = "B" },
        { export = "C", display = "C" },
      },
      widgets = { widget(1, 10, 120, 100, 40) },
    }),
  })
  -- Even if widget /Ff is 0 (inherited from parent dict), a table value keeps multi = true.
  local fields = form.prepare(doc, { multi_list = 0 })
  local by_name = {}
  for _, f in ipairs(fields) do
    by_name[f.name] = f
  end
  eq("first\nsecond\nthird", by_name.notes.initial_ui)
  eq(true, by_name.single_cr.multiline)
  eq("line1\nline2", by_name.single_cr.initial_ui)
  eq(false, by_name.bad_combo.multiline)
  eq(true, by_name.multi_list.multi)

  local lines = form.render(fields)
  for _, l in ipairs(lines) do
    truthy(not l:find("\r", 1, true), "CR leaked into rendered line: " .. vim.inspect(l))
  end

  -- Editing a type = "multiline" field succeeds (it is writable, not read-only).
  local values = {
    notes = "updated",
    single_cr = by_name.single_cr.initial_ui,
    bad_combo = by_name.bad_combo.initial_ui,
    multi_list = by_name.multi_list.initial_ui,
  }
  local changed, err = form.validate(fields, values)
  eq(nil, err)
  eq({ notes = "updated" }, changed)

  -- Editing the combo with an invalid value is still rejected (didn't become free-form multiline).
  values.bad_combo = "Invalid"
  local _, verr = form.validate(fields, values)
  truthy(verr and verr:find("choose one of", 1, true), tostring(verr))
end)

test("single-select list hint omits comma-separated and read-only choices skip omnifunc", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = {
    doc = forms_doc({
      field("single", "list", {
        value = "A",
        multi = false,
        options = { "A", "B" },
        label = "Single",
        choices = { { export = "A", display = "A" }, { export = "B", display = "B" } },
        widgets = { widget(1, 10, 10, 50, 20) },
      }),
      field("multi", "list", {
        value = "",
        multi = true,
        options = { "A", "B" },
        label = "Multi",
        choices = { { export = "A", display = "A" }, { export = "B", display = "B" } },
        widgets = { widget(1, 10, 40, 50, 20) },
      }),
      field("locked", "combo", {
        value = "A",
        read_only = true,
        options = { "A", "B" },
        label = "Locked",
        choices = { { export = "A", display = "A" }, { export = "B", display = "B" } },
        widgets = { widget(1, 10, 70, 50, 20) },
      }),
    }),
    calls = {},
  }
  with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
    fake_viewer(pdf, "text")
    form.open()
    local fbuf = vim.api.nvim_get_current_buf()
    local s = form.sessions[fbuf]
    local ns = vim.api.nvim_get_namespaces()["docview.form"]
    local by_row = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(fbuf, ns, 0, -1, { details = true })) do
      local vt = mark[4] and mark[4].virt_text
      if vt then
        by_row[mark[2] + 1] = table.concat(vim.tbl_map(function(c)
          return c[1]
        end, vt), "")
      end
    end
    truthy(by_row[s.places.single]:find("choices: A, B", 1, true), by_row[s.places.single])
    truthy(not by_row[s.places.single]:find("comma-separated", 1, true), by_row[s.places.single])
    truthy(by_row[s.places.multi]:find("comma-separated", 1, true), by_row[s.places.multi])

    -- Read-only choice fields don't offer completions.
    vim.api.nvim_win_set_cursor(0, { s.places.locked, #"Locked: " })
    eq(-3, form.omnifunc(1, ""))
    eq({}, form.omnifunc(0, ""))
  end)
end)

test("entry_field tracks multiline paragraphs across blank lines and ignores whitespace separators", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = {
    doc = forms_doc({
      field("agree", "checkbox", {
        value = "Off",
        checked = false,
        label = "Agree",
        widgets = { widget(1, 10, 10, 20, 20) },
      }),
      field("remarks", "text", {
        value = "para one\n\npara two",
        multiline = true,
        label = "Remarks",
        widgets = { widget(2, 10, 10, 100, 40) },
      }),
    }),
    calls = {},
  }
  local edit_mod = require("docview.edit")
  local old_open, old_refresh = edit_mod.open_preview, edit_mod.refresh_preview
  local refreshed = {}
  local pbuf = vim.api.nvim_create_buf(false, true)
  edit_mod.open_preview = function()
    return pbuf
  end
  edit_mod.refresh_preview = function(_, _, page)
    refreshed[#refreshed + 1] = page
  end
  local ok, err = pcall(function()
    with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = true } } }, function()
      fake_viewer(pdf, "text")
      form.open()
      local fbuf = vim.api.nvim_get_current_buf()
      local s = form.sessions[fbuf]
      -- Cursor on "  para two" (after the internal blank line) still belongs to Remarks (page 2).
      local lines = vim.api.nvim_buf_get_lines(fbuf, 0, -1, false)
      local para_two_lnum
      for idx, l in ipairs(lines) do
        if l == "  para two" then
          para_two_lnum = idx
        end
      end
      truthy(para_two_lnum, vim.inspect(lines))
      vim.api.nvim_win_set_cursor(0, { para_two_lnum, 0 })
      form.sync_preview(fbuf)
      eq({ 2 }, refreshed)

      -- A whitespace-only separator line below a checkbox does not toggle the checkbox on <CR>.
      vim.api.nvim_buf_set_lines(fbuf, s.places.agree, s.places.agree, false, { "   " })
      vim.api.nvim_win_set_cursor(0, { s.places.agree + 1, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
      eq("Agree: [ ]", vim.api.nvim_buf_get_lines(fbuf, s.places.agree - 1, s.places.agree, false)[1])
    end)
  end)
  edit_mod.open_preview, edit_mod.refresh_preview = old_open, old_refresh
  if vim.api.nvim_buf_is_valid(pbuf) then
    pcall(vim.api.nvim_buf_delete, pbuf, { force = true })
  end
  if not ok then
    error(err, 0)
  end
end)

test("<CR> and ui.select callbacks are ignored without E21 while a save is in flight", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  local pending_select
  local old_select = vim.ui.select
  vim.ui.select = function(items, _, cb)
    pending_select = function()
      cb(items[2])
    end
  end
  local ok, err = pcall(function()
    with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
      fake_viewer(pdf, "text")
      form.open()
      local fbuf = vim.api.nvim_get_current_buf()
      local s = form.sessions[fbuf]
      -- Open a select picker on School before a save begins.
      vim.api.nvim_win_set_cursor(0, { s.places.school, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
      truthy(pending_select, "vim.ui.select was not called")

      -- Simulate an in-flight save locking the buffer.
      s.saving = true
      vim.bo[fbuf].modifiable = false

      -- Confirming the earlier select callback does not raise E21 or alter the buffer.
      pending_select()
      eq("School: Select", vim.api.nvim_buf_get_lines(fbuf, s.places.school - 1, s.places.school, false)[1])

      -- Pressing <CR> on a checkbox warns instead of raising E21.
      vim.api.nvim_win_set_cursor(0, { s.places.agree, 0 })
      local seen = notifications(function()
        vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
      end)
      truthy(seen[1] and seen[1].msg:find("still saving", 1, true), vim.inspect(seen))
      eq("I agree: [ ]", vim.api.nvim_buf_get_lines(fbuf, s.places.agree - 1, s.places.agree, false)[1])
      s.saving = false
      vim.bo[fbuf].modifiable = true
    end)
  end)
  vim.ui.select = old_select
  if not ok then
    error(err, 0)
  end
end)

test("saving skips re-rendering the hidden viewer and refreshes it lazily on :e", function()
  local dir = tempdir()
  local pdf = dir .. "/form.pdf"
  write(pdf, "%PDF original")
  local state = { doc = sample_doc(), calls = {} }
  local old_render = docview.render
  local rendered = {}
  docview.render = function(buf, path, view, on_done)
    rendered[#rendered + 1] = { buf = buf, path = path, view = view }
    if on_done then
      on_done()
    end
  end
  local ok, err = pcall(function()
    with_env({ bins = { darkline = true }, system = fake_darkline(state), config = { edit = { preview = false } } }, function()
      -- Exiting without saving from text view does not re-render the untouched viewer.
      local text_viewer = fake_viewer(pdf, "text")
      form.open()
      vim.cmd("edit")
      eq(text_viewer, vim.api.nvim_get_current_buf())
      eq(0, #rendered, "untouched text viewer was re-rendered on :e without saving")
      vim.api.nvim_buf_delete(text_viewer, { force = true })

      -- Saving while the viewer is hidden defers its re-render until :e.
      local pages_viewer = fake_viewer(pdf, "pages")
      form.open()
      local fbuf = vim.api.nvim_get_current_buf()
      local s = form.sessions[fbuf]
      vim.api.nvim_buf_set_lines(fbuf, s.places.name - 1, s.places.name, false, { "Student Name: Grace" })
      vim.cmd("write")
      truthy(vim.wait(3000, function()
        return not s.saving and not vim.bo[fbuf].modified
      end))
      eq(0, #rendered, "hidden viewer was eagerly re-rendered on :w")
      eq(true, s.viewer_dirty)
      vim.cmd("edit")
      eq(pages_viewer, vim.api.nvim_get_current_buf())
      eq(1, #rendered)
      eq(pages_viewer, rendered[1].buf)
      eq("pages", rendered[1].view)
    end)
  end)
  docview.render = old_render
  if not ok then
    error(err, 0)
  end
end)
