-- Builds the minified release in dist/:
--
--   nvim -l tools/dist.lua
--   nvim -l tools/dist.lua --selftest
--
-- dist/ is deleted and recreated with lua/, plugin/, doc/, LICENSE and README.md.
-- Lua files are minified by a real tokenizer: comments, indentation, blank lines and
-- redundant whitespace go away, while strings, numbers and tokens stay untouched. Every
-- minified file must compile and keep exactly the token stream of its source, or the
-- build fails. The build also fails when dist/lua plus dist/plugin exceed 52% of the
-- bytes of the lua/ and plugin/ sources being built. For reference it prints how that
-- compares with the original 7987b33 baseline of 203499 bytes.
local repo = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local baseline = 203499 -- lua/ + plugin/ at 7987b33

local byte, sub = string.byte, string.sub

local function is_digit(c)
  return c ~= nil and c >= 48 and c <= 57
end

local function is_hex_digit(c)
  return c ~= nil and (is_digit(c) or (c >= 65 and c <= 70) or (c >= 97 and c <= 102))
end

local function is_alpha(c)
  return c ~= nil and (c == 95 or (c >= 65 and c <= 90) or (c >= 97 and c <= 122))
end

local function is_alnum(c)
  return is_alpha(c) or is_digit(c)
end

local function is_space(c)
  return c == 32 or c == 9 or c == 10 or c == 13 or c == 11 or c == 12
end

local function is_newline(c)
  return c == 10 or c == 13
end

--- At a `[`, returns the level and the index after `[==*[`; nil when it is not a long bracket.
local function long_open(src, i)
  local j = i + 1
  while sub(src, j, j) == "=" do
    j = j + 1
  end
  if sub(src, j, j) == "[" then
    return j - i - 1, j + 1
  end
end

--- Splits `src` into tokens. Comments are tokens too (kind "comment"); whitespace is not.
--- Kinds: name, number, string, symbol, comment.
local function tokenize(src, opts)
  opts = opts or {}
  local tokens, n, i, line = {}, #src, 1, 1

  local function add(kind, raw)
    tokens[#tokens + 1] = { kind = kind, raw = raw, line = line }
    local crlf = select(2, raw:gsub("\r\n", ""))
    line = line + select(2, raw:gsub("\n", "")) + select(2, raw:gsub("\r", "")) - crlf
  end

  local function fail(msg)
    error(("%s:%d: %s"):format(opts.name or "lua", line, msg), 0)
  end

  -- A `#` on the very first line is a shebang; Lua's loader skips it too.
  if not opts.no_shebang and sub(src, 1, 1) == "#" then
    local stop = src:find("[\r\n]", 1)
    add("comment", sub(src, 1, stop and stop - 1 or n))
    i = stop or n + 1
  end

  while i <= n do
    local ch, c = sub(src, i, i), byte(src, i)
    if is_newline(c) then
      if c == 13 and byte(src, i + 1) == 10 then
        i = i + 2
      else
        i = i + 1
      end
      line = line + 1
    elseif is_space(c) then
      i = i + 1
    elseif ch == "-" and sub(src, i + 1, i + 1) == "-" then
      -- A long comment starts only with `--` immediately followed by `[=*[`.
      local level, content
      if sub(src, i + 2, i + 2) == "[" then
        level, content = long_open(src, i + 2)
      end
      if content then
        local close = "]" .. ("="):rep(level) .. "]"
        local _, e = src:find(close, content, true)
        if not e then
          fail("unfinished long comment")
        end
        add("comment", sub(src, i, e))
        i = e + 1
      else
        local stop = src:find("[\r\n]", i) or (n + 1)
        add("comment", sub(src, i, stop - 1))
        i = stop
      end
    elseif ch == "[" then
      local level, content = long_open(src, i)
      if content then
        local close = "]" .. ("="):rep(level) .. "]"
        local _, e = src:find(close, content, true)
        if not e then
          fail("unfinished long string")
        end
        add("string", sub(src, i, e))
        i = e + 1
      else
        add("symbol", ch)
        i = i + 1
      end
    elseif ch == '"' or ch == "'" then
      local j, closed = i + 1, false
      while j <= n do
        local cj, bj = sub(src, j, j), byte(src, j)
        if cj == ch then
          j, closed = j + 1, true
          break
        elseif bj == 92 then
          local e, eb = sub(src, j + 1, j + 1), byte(src, j + 1)
          if e == "" then
            fail("unfinished string")
          elseif is_newline(eb) then
            if eb == 13 and byte(src, j + 2) == 10 then
              j = j + 3
            else
              j = j + 2
            end
          elseif e == "z" then
            j = j + 2
            while j <= n and is_space(byte(src, j)) do
              j = j + 1
            end
          elseif is_digit(eb) then
            j = j + 2
            for _ = 1, 2 do
              if is_digit(byte(src, j)) then
                j = j + 1
              end
            end
          elseif e == "x" then
            j = j + 2
            for _ = 1, 2 do
              if is_hex_digit(byte(src, j)) then
                j = j + 1
              end
            end
          elseif e == "u" and sub(src, j + 2, j + 2) == "{" then
            local close = src:find("}", j + 3, true)
            if not close then
              fail("unfinished \\u escape")
            end
            j = close + 1
          else
            j = j + 2
          end
        elseif is_newline(bj) then
          fail("unfinished string")
        else
          j = j + 1
        end
      end
      if not closed then
        fail("unfinished string")
      end
      add("string", sub(src, i, j - 1))
      i = j
    elseif is_digit(c) or (ch == "." and is_digit(byte(src, i + 1))) then
      local start = i
      i = i + 1
      -- Lua's read_numeral consumes letters, digits and dots greedily, with an optional
      -- sign after an exponent; 1..2 therefore stays one (malformed) number like in Lua.
      while i <= n do
        local cc, cb = sub(src, i, i), byte(src, i)
        if cc == "e" or cc == "E" or cc == "p" or cc == "P" then
          i = i + 1
          local s = sub(src, i, i)
          if s == "+" or s == "-" then
            i = i + 1
          end
        elseif is_alnum(cb) or cc == "." then
          i = i + 1
        else
          break
        end
      end
      add("number", sub(src, start, i - 1))
    elseif is_alpha(c) then
      local start = i
      repeat
        i = i + 1
      until not is_alnum(byte(src, i))
      add("name", sub(src, start, i - 1))
    else
      local three, two = sub(src, i, i + 2), sub(src, i, i + 1)
      local raw
      if three == "..." then
        raw = three
      elseif two == ".." or two == "==" or two == "~=" or two == "<=" or two == ">="
        or two == "//" or two == "::" or two == "<<" or two == ">>" then
        raw = two
      else
        raw = ch
      end
      add("symbol", raw)
      i = i + #raw
    end
  end

  return tokens
end

local function code_tokens(tokens)
  local out = {}
  for _, t in ipairs(tokens) do
    if t.kind ~= "comment" then
      out[#out + 1] = t
    end
  end
  return out
end

local keywords = {}
for word in ("and break do else elseif end false for function if in local nil not or "
  .. "repeat return then true until while"):gmatch("%S+") do
  keywords[word] = true
end

-- Generated identifiers must also avoid `goto`, which is a keyword in LuaJIT builds
-- with LUAJIT_ENABLE_LUA52COMPAT even though the parser here has to accept it as a name
-- on builds where it is contextual.
local reserved_names = {}
for word in pairs(keywords) do
  reserved_names[word] = true
end
reserved_names.goto = true

-- Calls that can observe or reach locals by name. A file using them is not renamed.
local dynamic_names = { getfenv = true, setfenv = true, load = true, loadstring = true, luaeval = true }

--- Returns true (and the name) when `tokens` uses a free function that can see local names
--- at runtime. A local called `load` is harmless and does not stop renaming.
local function uses_dynamic(tokens)
  for i, t in ipairs(tokens) do
    if t.kind == "name" and t.free then
      if dynamic_names[t.raw] then
        return true, t.raw
      end
      if t.raw == "debug" and tokens[i + 1] and tokens[i + 1].raw == "."
        and tokens[i + 2] and tokens[i + 2].raw == "getlocal" then
        return true, "debug.getlocal"
      end
    end
    -- debug["getlocal"] and an aliased debug (local d = debug; d.getlocal) as well.
    if t.kind == "name" and t.raw == "getlocal" and tokens[i - 1]
      and tokens[i - 1].raw == "." then
      return true, "debug.getlocal"
    end
    if t.kind == "string" and t.raw:find("getlocal", 1, true) then
      return true, "debug.getlocal"
    end
  end
  return false
end

--- Parses `tokens` enough to bind every `local`, parameter and for-loop name to a scope.
--- Annotates each name token with `.bind` (a binding) or `.free` (a global/free name).
--- Returns the bindings and the set of free names.
local function bind_scopes(tokens, name)
  local pos = 1
  local all_scopes = { { names = {}, bindings = {}, id = 1 } }
  local scopes = { all_scopes[1] }
  local bindings, free = {}, {}
  local parse_expr, parse_explist, parse_table, parse_funcbody, parse_block, parse_stmt, parse_args

  local function fail(msg)
    local t = tokens[pos]
    error(("%s:%s: %s near %q"):format(name, t and t.line or "?", msg, t and t.raw or "<eof>"), 0)
  end

  local function cur(k)
    return tokens[pos + (k or 0)]
  end

  local function raw(k)
    local t = cur(k)
    return t and t.raw
  end

  local function advance()
    local t = cur()
    pos = pos + 1
    return t
  end

  local function expect(r)
    if raw() ~= r then
      fail("expected " .. r)
    end
    return advance()
  end

  local function is_name(t)
    return t ~= nil and t.kind == "name" and not keywords[t.raw]
  end

  local function add_binding(t, emitted)
    local scope = scopes[#scopes]
    local b = { name = t.raw, id = #bindings + 1, count = 0, fixed = emitted, scope = scope }
    bindings[#bindings + 1] = b
    scope.names[t.raw] = b
    scope.bindings[#scope.bindings + 1] = b
    if t then
      t.bind = b
      b.count = b.count + 1
    end
    return b
  end

  local function declare(t)
    return add_binding(t, nil)
  end

  local function resolve(t)
    for s = #scopes, 1, -1 do
      local b = scopes[s].names[t.raw]
      if b then
        t.bind = b
        b.count = b.count + 1
        return
      end
    end
    t.free = true
    free[t.raw] = true
  end

  local function push()
    local scope = { names = {}, bindings = {}, parent = scopes[#scopes], id = #all_scopes + 1 }
    all_scopes[#all_scopes + 1] = scope
    scopes[#scopes + 1] = scope
  end

  local function pop()
    scopes[#scopes] = nil
  end

  local function skip_field()
    if not cur() or cur().kind ~= "name" or keywords[cur().raw] then
      fail("expected a field name")
    end
    pos = pos + 1
  end

  parse_args = function()
    local t = cur()
    if not t then
      fail("expected arguments")
    elseif t.raw == "(" then
      advance()
      if raw() ~= ")" then
        parse_explist(0)
      end
      expect(")")
    elseif t.raw == "{" then
      parse_table()
    elseif t.kind == "string" then
      advance()
    else
      fail("expected arguments")
    end
  end

  parse_table = function()
    expect("{")
    while raw() ~= "}" do
      local t = cur()
      if not t then
        fail("unfinished table")
      elseif t.raw == "[" then
        advance()
        parse_expr(0)
        expect("]")
        expect("=")
        parse_expr(0)
      elseif is_name(t) and raw(1) == "=" then
        advance() -- the key, never a variable
        advance()
        parse_expr(0)
      else
        parse_expr(0)
      end
      if raw() == "," or raw() == ";" then
        advance()
      else
        break
      end
    end
    expect("}")
  end

  parse_funcbody = function(method)
    expect("(")
    push()
    if method then
      add_binding({ raw = "self" }, "self") -- implicit self, kept as self
    end
    if raw() ~= ")" then
      while true do
        local t = cur()
        if not t then
          fail("expected a parameter")
        elseif t.raw == "..." then
          advance()
        elseif is_name(t) then
          declare(advance())
        else
          fail("expected a parameter")
        end
        if raw() ~= "," then
          break
        end
        advance()
      end
    end
    expect(")")
    parse_block({ ["end"] = true })
    expect("end")
    pop()
  end

  local binop = {
    ["or"] = 1, ["and"] = 2,
    ["<"] = 3, [">"] = 3, ["<="] = 3, [">="] = 3, ["~="] = 3, ["=="] = 3,
    ["|"] = 4, ["~"] = 5, ["&"] = 6, ["<<"] = 7, [">>"] = 7,
    [".."] = 8, ["+"] = 9, ["-"] = 9, ["*"] = 10, ["/"] = 10, ["//"] = 10, ["%"] = 10, ["^"] = 12,
  }
  local right_assoc = { [".."] = true, ["^"] = true }
  local unary = { ["not"] = true, ["-"] = true, ["#"] = true, ["~"] = true }

  parse_expr = function(limit)
    local t = cur()
    if not t then
      fail("expected an expression")
    end
    if unary[t.raw] then
      advance()
      parse_expr(11)
    else
      if t.raw == "nil" or t.raw == "true" or t.raw == "false" or t.raw == "..." then
        advance()
      elseif t.kind == "number" or t.kind == "string" then
        advance()
      elseif t.raw == "function" then
        advance()
        parse_funcbody(false)
      elseif t.raw == "{" then
        parse_table()
      elseif t.raw == "(" then
        advance()
        parse_expr(0)
        expect(")")
      elseif is_name(t) then
        resolve(advance())
      else
        fail("expected an expression")
      end
      while true do
        local s = cur()
        if not s then
          break
        elseif s.raw == "." then
          advance()
          skip_field()
        elseif s.raw == ":" then
          advance()
          skip_field()
          parse_args()
        elseif s.raw == "[" then
          advance()
          parse_expr(0)
          expect("]")
        elseif s.raw == "(" or s.raw == "{" or s.kind == "string" then
          parse_args()
        else
          break
        end
      end
    end
    while true do
      local s = cur()
      local p = s and binop[s.raw]
      if not p or p <= limit then
        break
      end
      advance()
      parse_expr(right_assoc[s.raw] and p - 1 or p)
    end
  end

  parse_explist = function(limit)
    parse_expr(limit or 0)
    while raw() == "," do
      advance()
      parse_expr(limit or 0)
    end
  end

  local block_stops = {
    ["elseif"] = true, ["else"] = true, ["end"] = true, ["until"] = true,
  }

  parse_stmt = function()
    local t = cur()
    local r = t.raw
    if r == "local" then
      advance()
      if raw() == "function" then
        advance()
        local n = cur()
        if not is_name(n) then
          fail("expected a function name")
        end
        declare(advance())
        parse_funcbody(false)
      else
        local names = {}
        while true do
          local n = cur()
          if not is_name(n) then
            fail("expected a local name")
          end
          names[#names + 1] = advance()
          if raw() ~= "," then
            break
          end
          advance()
        end
        if raw() == "=" then
          advance()
          parse_explist(0)
        end
        for _, n in ipairs(names) do
          declare(n)
        end
      end
    elseif r == "function" then
      advance()
      local n = cur()
      if not is_name(n) then
        fail("expected a function name")
      end
      resolve(advance())
      local method = false
      while raw() == "." or raw() == ":" do
        if raw() == ":" then
          method = true
        end
        advance()
        skip_field()
      end
      parse_funcbody(method)
    elseif r == "do" then
      advance()
      push()
      parse_block({ ["end"] = true })
      expect("end")
      pop()
    elseif r == "while" then
      advance()
      parse_expr(0)
      expect("do")
      push()
      parse_block({ ["end"] = true })
      expect("end")
      pop()
    elseif r == "repeat" then
      advance()
      push()
      parse_block({ ["until"] = true })
      expect("until")
      parse_expr(0) -- until sees the body's locals
      pop()
    elseif r == "if" then
      advance()
      parse_expr(0)
      expect("then")
      push()
      parse_block(block_stops)
      pop()
      while raw() == "elseif" do
        advance()
        parse_expr(0)
        expect("then")
        push()
        parse_block(block_stops)
        pop()
      end
      if raw() == "else" then
        advance()
        push()
        parse_block({ ["end"] = true })
        pop()
      end
      expect("end")
    elseif r == "for" then
      advance()
      local first = cur()
      if not is_name(first) then
        fail("expected a for name")
      end
      if raw(1) == "=" then
        advance() -- the name
        advance()
        parse_expr(0)
        if raw() == "," then
          advance()
          parse_expr(0)
        end
        if raw() == "," then
          advance()
          parse_expr(0)
        end
        push()
        declare(first)
        expect("do")
        parse_block({ ["end"] = true })
        expect("end")
        pop()
      else
        local names = {}
        while true do
          local n = cur()
          if not is_name(n) then
            fail("expected a for name")
          end
          names[#names + 1] = advance()
          if raw() ~= "," then
            break
          end
          advance()
        end
        expect("in")
        parse_explist(0)
        push()
        for _, n in ipairs(names) do
          declare(n)
        end
        expect("do")
        parse_block({ ["end"] = true })
        expect("end")
        pop()
      end
    elseif r == "return" then
      advance()
      local n = cur()
      if n and n.raw ~= ";" and not block_stops[n.raw] then
        parse_explist(0)
      end
      if raw() == ";" then
        advance()
      end
    elseif r == "break" then
      advance()
    elseif r == "goto" and is_name(cur(1)) then
      advance()
      if not is_name(cur()) then
        fail("expected a label")
      end
      advance() -- labels are a separate namespace, never renamed
    elseif r == "::" then
      advance()
      if not is_name(cur()) then
        fail("expected a label")
      end
      advance()
      expect("::")
    else
      parse_expr(0)
      while raw() == "," do
        advance()
        parse_expr(0)
      end
      if raw() == "=" then
        advance()
        parse_explist(0)
      end
    end
  end

  parse_block = function(stops)
    while true do
      local t = cur()
      if not t or stops[t.raw] then
        break
      elseif t.raw == ";" then
        advance()
      else
        parse_stmt()
      end
    end
  end

  parse_block({})
  if pos <= #tokens then
    fail("unexpected token")
  end
  return bindings, free, all_scopes
end

local name_alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"

--- The i-th (zero-based) short identifier: a..z, A..Z, aa, ab, ... skipping keywords.
local function short_name(i)
  while true do
    local out = ""
    local n = i
    repeat
      local d = n % #name_alphabet
      out = sub(name_alphabet, d + 1, d + 1) .. out
      n = math.floor(n / #name_alphabet) - 1
    until n < 0
    if not reserved_names[out] then
      return out
    end
    i = i + 1
  end
end

--- Bindings that tests find through debug.getupvalue. Keep their names or the tests fail.
local protected_names = { page_count = true, schedule = true }

--- Gives the most-used bindings the shortest names. Names may be reused in scopes that
--- do not nest, but never along one chain, and never for keywords or free names.
local function assign_names(bindings, free, all_scopes)
  local avoid = {}
  for word in pairs(reserved_names) do
    avoid[word] = true
  end
  for word in pairs(free) do
    avoid[word] = true
  end
  for word in pairs(protected_names) do
    avoid[word] = true
  end
  avoid.self = true
  for _, scope in ipairs(all_scopes) do
    local used = {}
    if scope.parent then
      for word in pairs(scope.parent.all_used) do
        used[word] = true
      end
    end
    local list = {}
    for _, b in ipairs(scope.bindings) do
      if b.fixed then
        b.new = b.fixed
        used[b.fixed] = true
      elseif protected_names[b.name] then
        b.new = b.name
        used[b.name] = true
      else
        list[#list + 1] = b
      end
    end
    table.sort(list, function(a, b)
      if a.count ~= b.count then
        return a.count > b.count
      end
      return a.id < b.id
    end)
    for _, b in ipairs(list) do
      local i = 0
      repeat
        b.new = short_name(i)
        i = i + 1
      until not avoid[b.new] and not used[b.new]
      used[b.new] = true
    end
    scope.all_used = used
  end
end

local function emitted(t)
  return t.bind and t.bind.new or t.raw
end

-- Only tables may be cached. A function value (vim.system, vim.schedule, vim.fn.delete,
-- vim.api.nvim_set_option_value, ...) can be replaced at runtime by tests or users, and a
-- captured copy would keep calling the old one. Through an aliased table the field is
-- still looked up at call time, so patching it later stays visible.
local alias_tables = {
  vim = true, ["vim.api"] = true, ["vim.fn"] = true, ["vim.uv"] = true, ["vim.loop"] = true,
  ["vim.log"] = true, ["vim.log.levels"] = true, ["vim.b"] = true, ["vim.bo"] = true,
  ["vim.w"] = true, ["vim.wo"] = true, ["vim.t"] = true, ["vim.g"] = true, ["vim.v"] = true,
  ["vim.o"] = true, ["vim.env"] = true, ["vim.fs"] = true, ["vim.json"] = true,
  ["vim.text"] = true, ["vim.version"] = true, ["vim.ui"] = true, ["vim.health"] = true,
  ["vim.diagnostic"] = true, ["vim.lsp"] = true, ["vim.filetype"] = true, ["vim.hl"] = true,
  ["vim.keymap"] = true, ["vim.secure"] = true, ["vim.glob"] = true, ["vim.mpack"] = true,
  ["vim.base64"] = true,
  string = true, table = true, math = true, os = true, io = true, coroutine = true,
  debug = true, utf8 = true, bit = true, jit = true,
}

local function alias_allowed(text)
  return alias_tables[text] == true
end

local function alias_value(text)
  local chunk = (loadstring or load)("return " .. text)
  if not chunk then
    return nil
  end
  local ok, value = pcall(chunk)
  return ok and value or nil
end

local function chain_parts(text)
  local parts = {}
  for part in text:gmatch("[^.]+") do
    parts[#parts + 1] = part
  end
  return parts
end

local function chain_matches(c, tokens, i)
  if not tokens[i] or not tokens[i].free or tokens[i].raw ~= c.parts[1] then
    return false
  end
  if tokens[i - 1] and tokens[i - 1].raw == "function" then
    return false
  end
  local j = i + 1
  for p = 2, #c.parts do
    if not (tokens[j] and tokens[j].raw == "." and tokens[j + 1]
      and tokens[j + 1].kind == "name" and tokens[j + 1].raw == c.parts[p]) then
      return false
    end
    j = j + 2
  end
  return true
end

--- True when the chain is the target of an assignment, which must stay a global.
local function assigned_at(c, tokens, i)
  local next_token = tokens[i + c.ntok]
  return next_token ~= nil and (next_token.raw == "=" or next_token.raw == ",")
end

--- Finds repeated table paths (`vim`, `vim.api`, `string`, ...) worth caching in a short
--- file-level local. Aliases are plain locals, so the token check expands them back to the
--- source path it captured.
local function alias_plan(name, tokens, bindings, free)
  local candidates = {}
  local function add(text, ntok)
    local c = candidates[text]
    if not c then
      c = { text = text, ntok = ntok, count = 0 }
      candidates[text] = c
    end
    c.count = c.count + 1
  end
  for i, t in ipairs(tokens) do
    if t.kind == "name" and t.free then
      local text, j, ntok = t.raw, i + 1, 1
      add(text, ntok)
      while tokens[j] and tokens[j].raw == "." and tokens[j + 1]
        and tokens[j + 1].kind == "name" do
        text = text .. "." .. tokens[j + 1].raw
        ntok = ntok + 2
        j = j + 2
        add(text, ntok)
      end
    end
  end
  local list = {}
  for _, c in pairs(candidates) do
    if alias_allowed(c.text) then
      local value = alias_value(c.text)
      if type(value) == "function" then
        error(("%s: refusing to cache function %s"):format(name, c.text), 0)
      end
      if type(value) == "table" then
        c.parts = chain_parts(c.text)
        c.potential = c.count * (#c.text - 1) - (10 + #c.text)
        if c.potential > 4 then
          list[#list + 1] = c
        end
      end
    end
  end
  table.sort(list, function(a, b)
    if a.potential ~= b.potential then
      return a.potential > b.potential
    end
    if #a.text ~= #b.text then
      return #a.text > #b.text
    end
    return a.text < b.text
  end)
  local chosen = {}
  for i = 1, math.min(#list, 24) do
    chosen[#chosen + 1] = list[i]
  end
  -- Longer aliases win matches, so drop the ones that no longer pay for themselves.
  for _ = 1, 6 do
    local counts = {}
    for _, c in ipairs(chosen) do
      counts[c] = 0
    end
    for i = 1, #tokens do
      local best
      for _, c in ipairs(chosen) do
        if (not best or c.ntok > best.ntok) and chain_matches(c, tokens, i)
          and not assigned_at(c, tokens, i) then
          best = c
        end
      end
      if best then
        counts[best] = counts[best] + 1
      end
    end
    local keep = {}
    for _, c in ipairs(chosen) do
      c.saves = counts[c] * (#c.text - 1) - (10 + #c.text)
      if c.saves > 2 then
        keep[#keep + 1] = c
      end
    end
    table.sort(keep, function(a, b)
      if a.saves ~= b.saves then
        return a.saves > b.saves
      end
      return a.text < b.text
    end)
    if #keep > 24 then
      keep = { unpack(keep, 1, 24) }
    end
    if #keep == #chosen then
      chosen = keep
      break
    end
    chosen = keep
  end
  if #chosen == 0 then
    return { list = {} }
  end
  local taken = {}
  for word in pairs(reserved_names) do
    taken[word] = true
  end
  for word in pairs(free) do
    taken[word] = true
  end
  for _, b in ipairs(bindings) do
    taken[b.new] = true
  end
  taken.self = true
  local next_name = 0
  for _, c in ipairs(chosen) do
    local name
    repeat
      name = short_name(next_name)
      next_name = next_name + 1
    until not taken[name]
    taken[name] = true
    c.name = name
  end
  return { list = chosen }
end

local function best_alias(plan, tokens, i)
  local best
  for _, c in ipairs(plan.list) do
    if (not best or c.ntok > best.ntok) and chain_matches(c, tokens, i)
      and not assigned_at(c, tokens, i) then
      best = c
    end
  end
  return best
end

local function alias_prelude(plan)
  local out = {}
  for _, c in ipairs(plan.list) do
    out[#out + 1] = { kind = "name", raw = "local" }
    out[#out + 1] = { kind = "name", raw = c.name }
    out[#out + 1] = { kind = "symbol", raw = "=" }
    for p, part in ipairs(c.parts) do
      if p > 1 then
        out[#out + 1] = { kind = "symbol", raw = "." }
      end
      out[#out + 1] = { kind = "name", raw = part }
    end
  end
  return out
end

local function same_token_list(a, b)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i].kind ~= b[i].kind or a[i].raw ~= b[i].raw then
      return false
    end
  end
  return true
end

--- True when writing `prev` directly before `next` would merge them into other tokens.
local function needs_separator(out, prev, next)
  if sub(next.raw, 1, 1) == "[" then
    local last = out:sub(-1)
    -- Never let two tokens combine into a long bracket opener like [[ or [=[.
    if last == "[" or last == "=" then
      return true
    end
  end
  local ok, pair = pcall(tokenize, prev.raw .. next.raw, { no_shebang = true })
  if not ok then
    return true
  end
  pair = code_tokens(pair)
  return #pair ~= 2
    or pair[1].kind ~= prev.kind
    or pair[1].raw ~= prev.raw
    or pair[2].kind ~= next.kind
    or pair[2].raw ~= next.raw
end

local function emit_tokens(tokens, plan, rename)
  local prelude = alias_prelude(plan)
  local parts = {}
  local prev
  local function push(t)
    if prev and needs_separator(table.concat(parts), prev, t) then
      parts[#parts + 1] = " "
    end
    parts[#parts + 1] = t.raw
    prev = t
  end
  for _, t in ipairs(prelude) do
    push(t)
  end
  local body = {}
  local at = 1
  while at <= #tokens do
    local c = best_alias(plan, tokens, at)
    if c then
      local t = { kind = "name", raw = c.name }
      push(t)
      body[#body + 1] = { kind = t.kind, raw = t.raw, alias = c }
      at = at + c.ntok
    else
      local t = tokens[at]
      local et = { kind = t.kind, raw = rename and emitted(t) or t.raw }
      push(et)
      body[#body + 1] = { kind = et.kind, raw = et.raw }
      at = at + 1
    end
  end
  return table.concat(parts), body, prelude
end

local function strip_dump(name, code)
  local chunk, err = (loadstring or load)(code, "@" .. name)
  if not chunk then
    return nil, err
  end
  local ok, dump = pcall(string.dump, chunk, true)
  return ok and dump or nil, ok and nil or dump
end

--- Independent check: stripping bytecode removes local names and line numbers, so equal
--- semantics give equal bytes. This is what catches a rename that the token mapping cannot.
local function verify_bytecode(name, src, out)
  local a, err = strip_dump(name, src)
  if not a then
    error(("%s: the source does not compile: %s"):format(name, err), 0)
  end
  local b
  b, err = strip_dump(name, out)
  if not b then
    error(("%s: the minified file does not compile: %s"):format(name, err), 0)
  end
  if a ~= b then
    error(("%s: stripped bytecode differs from the source"):format(name), 0)
  end
end

local function minify_source(name, src)
  local orig = code_tokens(tokenize(src, { name = name }))
  local chunk, err = (loadstring or load)(src, "@" .. name)
  if not chunk then
    error(("%s: the source does not compile: %s"):format(name, err), 0)
  end

  local bindings, free, all_scopes = bind_scopes(orig, name)
  local dynamic, what = uses_dynamic(orig)
  local rename = not dynamic
  local skipped
  if rename then
    assign_names(bindings, free, all_scopes)
  else
    skipped = what
  end

  -- First the stage that only removes comments/whitespace and renames locals, and check
  -- it against the source by bytecode. Then add aliases, checked by token expansion.
  local plain = emit_tokens(orig, { list = {} }, rename)
  verify_bytecode(name, src, plain)

  local plan = rename and alias_plan(name, orig, bindings, free) or { list = {} }
  local out, body, prelude = emit_tokens(orig, plan, rename)

  chunk, err = (loadstring or load)(out, "@" .. name)
  if not chunk then
    error(("%s: the minified file does not compile: %s"):format(name, err), 0)
  end
  local again = code_tokens(tokenize(out, { name = name }))

  local actual_prelude = {}
  for i = 1, #prelude do
    actual_prelude[i] = again[i]
  end
  if not same_token_list(prelude, actual_prelude) then
    error(("%s: the alias prelude did not tokenize back"):format(name), 0)
  end
  local actual_body = {}
  for i = #prelude + 1, #again do
    actual_body[#actual_body + 1] = again[i]
  end
  if not same_token_list(body, actual_body) then
    local i = 1
    while body[i] and actual_body[i] and body[i].kind == actual_body[i].kind
      and body[i].raw == actual_body[i].raw do
      i = i + 1
    end
    error(("%s: token stream changed at body token %d (%q -> %q)"):format(
      name, i, body[i] and body[i].raw or "<eof>", actual_body[i] and actual_body[i].raw or "<eof>"),
      0)
  end
  -- Expanding every alias must give back exactly the source under the local-name mapping.
  local expansion = {}
  for _, e in ipairs(body) do
    if e.alias then
      for p, part in ipairs(e.alias.parts) do
        if p > 1 then
          expansion[#expansion + 1] = { kind = "symbol", raw = "." }
        end
        expansion[#expansion + 1] = { kind = "name", raw = part }
      end
    else
      expansion[#expansion + 1] = { kind = e.kind, raw = e.raw }
    end
  end
  local expected = {}
  for i, t in ipairs(orig) do
    expected[i] = { kind = t.kind, raw = rename and emitted(t) or t.raw }
  end
  if not same_token_list(expected, expansion) then
    local i = 1
    while expected[i] and expansion[i] and expected[i].kind == expansion[i].kind
      and expected[i].raw == expansion[i].raw do
      i = i + 1
    end
    error(("%s: alias expansion differs at token %d (%q -> %q)"):format(
      name, i, expected[i] and expected[i].raw or "<eof>",
      expansion[i] and expansion[i].raw or "<eof>"), 0)
  end
  return out, #orig, skipped
end


local function read_file(path)
  local fd = assert(io.open(path, "rb"))
  local data = fd:read("*a")
  fd:close()
  return data
end

local function write_file(path, data)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(data)
  fd:close()
end

local function list_files(dir)
  local files = {}
  local function walk(path, rel)
    local scan = vim.loop.fs_scandir(path)
    while scan do
      local name, kind = vim.loop.fs_scandir_next(scan)
      if not name then
        break
      end
      local abs, subrel = path .. "/" .. name, rel .. "/" .. name
      if kind == "directory" then
        walk(abs, subrel)
      else
        files[#files + 1] = { path = abs, rel = subrel }
      end
    end
  end
  walk(dir, "")
  table.sort(files, function(a, b)
    return a.rel < b.rel
  end)
  return files
end

local function copy_tree(src_dir, dst_dir, minify)
  local sizes, source_bytes = {}, 0
  for _, file in ipairs(list_files(src_dir)) do
    local dst = dst_dir .. file.rel
    local data = read_file(file.path)
    source_bytes = source_bytes + #data
    if minify and file.rel:match("%.lua$") then
      local out, _, skipped = minify_source(file.rel:sub(2), data)
      write_file(dst, out)
      sizes[#sizes + 1] = { rel = file.rel:sub(2), bytes = #out, skipped = skipped }
    else
      write_file(dst, data)
    end
  end
  return sizes, source_bytes
end

local function build()
  local dist = repo .. "/dist"
  vim.fn.delete(dist, "rf")
  vim.fn.mkdir(dist, "p")

  local sizes, source_bytes = {}, 0
  for _, dir in ipairs({ "lua", "plugin" }) do
    local built, src = copy_tree(repo .. "/" .. dir, dist .. "/" .. dir, true)
    for _, file in ipairs(built) do
      file.rel = dir .. "/" .. file.rel
    end
    vim.list_extend(sizes, built)
    source_bytes = source_bytes + src
  end
  copy_tree(repo .. "/doc", dist .. "/doc", false)
  write_file(dist .. "/LICENSE", read_file(repo .. "/LICENSE"))
  write_file(dist .. "/README.md", read_file(repo .. "/README.md"))

  local total = 0
  for _, file in ipairs(sizes) do
    total = total + file.bytes
    io.write(("%7d  dist/%s%s\n"):format(file.bytes, file.rel,
      file.skipped and (" (renaming skipped: " .. file.skipped .. ")") or ""))
  end
  local target = math.floor(source_bytes * 0.52)
  io.write(("source lua/ + plugin/: %d bytes\n"):format(source_bytes))
  io.write(("dist/lua + dist/plugin: %d bytes\n"):format(total))
  io.write(("target (source * 0.52): %d bytes\n"):format(target))
  io.write(("dist/source: %.4f\n"):format(total / source_bytes))
  io.write(("dist/7987b33 (203499): %.4f\n"):format(total / baseline))
  if total > target then
    error(("dist/lua + dist/plugin is %d bytes, %d over the target"):format(total, total - target), 0)
  end
end

local selftest_cases = {
  [[local s = 'it\'s "quoted" \\ \z
     still inside']],
  [[local s = "line one\
line two"]],
  [==[local s = "-- not a comment" .. '-- nor this' .. [[ -- nor this ]] .. [=[ ]] ]=] ]==],
  [===[--[[ a long comment ]] local x = 1]===],
  [===[--[==[ a long comment with ]=] and ]] inside ]==] local x = 2]===],
  [[local x = 1 -- a line comment
local y = 2]],
  [[local x = 1e+3 + .5 + 0x10 + 0x1p3 + 1.]],
  [[local x = 1 .. 2]],
  [[local x = a - -b]],
  [==[local x = a[ [[b]] ] .. c[d][e]]==],
  [[local function f(a, ...) return a - -1, ... end]],
  [[return f(
g)]],
  [[local x = f(
g)()]],
  [[local x = 1 +
(2)]],
  [[if a then return { x = 1, [y] = 2 } end]],
  [[-- [x]
return 1]],
  [[--[x]
return 1]],
  [[--[==[ ]==]
return 1]],
  [==[--[[ ]]
]==],
  [[--[=x
return 1]],
  [[--[ ]],
  [[local x = 1..2]], -- not compilable on purpose; handled below
  [[#!/usr/bin/env lua
return 1]],
  [[local s = "\65\066\x41\u{48}" .. '\'' .. "\""]],
}

local rename_cases = {
  "local foo = 2 local function add(bar) return foo + bar end return add(3)",
  "local x = 1 do local x = x + 1 return x end",
  "local x = 1 do local x = x + 1 end return x",
  "local out = {} for i = 1, 3 do out[i] = i end return out",
  "local out = {} for k, v in ipairs({ 'a', 'b' }) do out[k] = v end return out",
  "local x = 0 repeat local y = x x = x + 1 until y >= 2 return x",
  "local f f = function(n) return n end return f(7)",
  "local function fib(n) if n < 2 then return n end return fib(n - 1) + fib(n - 2) end return fib(7)",
  "local t = { a = 1, [2] = 3 } return t.a + t[2]",
  "local x = 1 local function g() return x end x = 5 return g()",
  "local x = 3 goto done x = 4 ::done:: return x",
  "local function f(...) local t = { ... } return #t, t[2] end return f(4, 5, 6)",
  "local self = 9 return self",
  "local obj = {} function obj:m(x) return self == obj, x end return obj:m(8)",
  "local a, b = 1, 2 a, b = b, a return a * 10 + b",
  "local x = 1 return { x = x, [x] = 2 }",
  "local x = 1 local y = 2 do local z = x + y return z end",
  "local ok = true if ok then local n = 3 return n else return 0 end",
  "local n = 0 while n < 3 do local m = n n = m + 1 end return n",
  "local load = function(x) return x + 1 end return load(1)",
  "local x = 0 x = x + math.floor(1.5) x = x + math.floor(2.5) x = x + math.floor(3.5) x = x + math.floor(4.5) x = x + math.floor(5.5) return x",
  "local a = string.rep('a', 2) local b = string.rep('b', 3) local c = string.rep('c', 4) local d = string.rep('d', 5) return a .. b .. c .. d",
}

-- LuaJIT allows goto as an ordinary name except where a goto statement starts.
local goto_cases = {
  "local goto = 1 return goto",
  "local t = { goto = 1 } return t.goto",
  "local t = {} t.goto = 2 return t.goto",
  "local function goto(goto) return goto end return goto(3)",
  "local function f() ::goto:: goto goto end",
  "::goto:: goto goto",
  "goto = 1 return goto",
  "return goto",
  "goto(1)",
}

-- Statements and labels must survive on every LuaJIT build, whether goto is a name or a
-- keyword there.
local goto_statement_cases = {
  "local x = 1 goto done x = 2 ::done:: return x",
  "local function f() goto done ::done:: end return f",
}

-- Sources that must (or must not) make the renamer skip the file.
local dynamic_cases = {
  { src = "local d = debug d.getlocal(1)", skipped = "debug.getlocal" },
  { src = 'local d = debug d["getlocal"](1)', skipped = "debug.getlocal" },
  { src = "return getfenv(1)", skipped = "getfenv" },
  { src = "local load = function() return 1 end return load", skipped = false },
}

local function pack(...)
  return { n = select("#", ...), ... }
end

-- Set by --selftest-goto-keyword to simulate a LuaJIT where goto is a keyword.
local force_goto_keyword = false

-- Paths that must never be captured: tests and users replace these functions at runtime.
local alias_function_paths = {
  "vim.system", "vim.schedule", "vim.api.nvim_set_option_value", "vim.uv.now",
  "vim.fn.delete", "vim.notify",
}

local function alias_targets(out)
  local targets, rest = {}, out
  while true do
    local name, path, tail = rest:match("^local ([%a_][%w_]*)=([%a_][%w_.]*) (.*)$")
    if not name then
      break
    end
    targets[#targets + 1] = path
    rest = tail
  end
  return targets
end

-- The one deliberately malformed source; keyed by the text so adding cases cannot shift it.
local expect_error = { [ [[local x = 1..2]] ] = true }

local function selftest()
  local failures = 0
  for i, src in ipairs(selftest_cases) do
    local bad = expect_error[src] == true
    local ok, out = pcall(minify_source, "selftest-" .. i, src)
    if bad then
      if ok then
        failures = failures + 1
        io.write(("selftest %d: expected malformed number to be rejected\n"):format(i))
      end
    elseif not ok then
      failures = failures + 1
      io.write(("selftest %d: %s\n"):format(i, out))
    else
      local chunk = (loadstring or load)(out, "@selftest-" .. i)
      if not chunk then
        failures = failures + 1
        io.write(("selftest %d: output does not compile\n  in:  %s\n  out: %s\n"):format(i, src, out))
      end
    end
  end
  for i, src in ipairs(rename_cases) do
    local ok, out = pcall(minify_source, "rename-" .. i, src)
    local expected = pack(pcall(assert((loadstring or load)(src, "@rename-src-" .. i))))
    if not ok then
      failures = failures + 1
      io.write(("rename %d: %s\n"):format(i, out))
    else
      local chunk = (loadstring or load)(out, "@rename-" .. i)
      if not chunk then
        failures = failures + 1
        io.write(("rename %d: output does not compile\n  in:  %s\n  out: %s\n"):format(i, src, out))
      else
        local actual = pack(pcall(chunk))
        if not vim.deep_equal(expected, actual) then
          failures = failures + 1
          io.write(("rename %d: behaviour changed\n  in:  %s\n  out: %s\n  was: %s\n  now: %s\n"):format(
            i, src, out, vim.inspect(expected), vim.inspect(actual)))
        end
      end
    end
  end
  local goto_skipped = 0
  for i, src in ipairs(goto_cases) do
    local source_ok = (loadstring or load)(src, "@goto-src-" .. i) ~= nil
    if force_goto_keyword or not source_ok then
      goto_skipped = goto_skipped + 1
      io.write(("goto %d: skipped, this LuaJIT treats goto as a keyword\n"):format(i))
    else
      local ok, out = pcall(minify_source, "goto-" .. i, src)
      if not ok then
        failures = failures + 1
        io.write(("goto %d: %s\n"):format(i, out))
      elseif not (loadstring or load)(out, "@goto-" .. i) then
        failures = failures + 1
        io.write(("goto %d: output does not compile\n  in:  %s\n  out: %s\n"):format(i, src, out))
      end
    end
  end
  local goto_statements = 0
  for i, src in ipairs(goto_statement_cases) do
    if (loadstring or load)(src, "@goto-stmt-src-" .. i) then
      goto_statements = goto_statements + 1
      local ok, out = pcall(minify_source, "goto-stmt-" .. i, src)
      if not ok then
        failures = failures + 1
        io.write(("goto statement %d: %s\n"):format(i, out))
      elseif not (loadstring or load)(out, "@goto-stmt-" .. i) then
        failures = failures + 1
        io.write(("goto statement %d: output does not compile\n  in:  %s\n  out: %s\n"):format(i, src, out))
      else
        for _, needle in ipairs({ "goto done", "::done::" }) do
          if not out:find(needle, 1, true) then
            failures = failures + 1
            io.write(("goto statement %d: %s was changed\n  in:  %s\n  out: %s\n"):format(
              i, needle, src, out))
          end
        end
      end
    end
  end
  for i, case in ipairs(dynamic_cases) do
    local ok, out, _, skipped = pcall(minify_source, "dynamic-" .. i, case.src)
    if not ok then
      failures = failures + 1
      io.write(("dynamic %d: %s\n"):format(i, out))
    elseif (skipped or false) ~= (case.skipped or false) then
      failures = failures + 1
      io.write(("dynamic %d: skipped %s, wanted %s\n"):format(
        i, tostring(skipped), tostring(case.skipped)))
    end
  end
  -- No function may be captured; only tables are aliased.
  local alias_cases = 0
  for _, path in ipairs(alias_function_paths) do
    alias_cases = alias_cases + 1
    local uses = {}
    for i = 1, 12 do
      uses[i] = path
    end
    local ok, out = pcall(minify_source, "alias-path-" .. path,
      "return { " .. table.concat(uses, ", ") .. " }")
    if not ok then
      failures = failures + 1
      io.write(("alias path %s: %s\n"):format(path, out))
    else
      for _, target in ipairs(alias_targets(out)) do
        local value = alias_value(target)
        if target == path then
          failures = failures + 1
          io.write(("alias path %s was captured\n"):format(path))
        elseif type(value) ~= "table" then
          failures = failures + 1
          io.write(("alias path %s cached %s, which is a %s\n"):format(path, target, type(value)))
        end
      end
    end
  end
  -- A table alias must still see a function replaced after the module was loaded.
  alias_cases = alias_cases + 1
  local uses = {}
  for i = 1, 8 do
    uses[i] = "vim.api.nvim_get_current_buf()"
  end
  local ok, out = pcall(minify_source, "alias-runtime",
    "return function() return { " .. table.concat(uses, ", ") .. " } end")
  if not ok then
    failures = failures + 1
    io.write(("alias runtime: %s\n"):format(out))
  else
    local fn = assert((loadstring or load)(out, "@alias-runtime"))()
    local original = vim.api.nvim_get_current_buf
    vim.api.nvim_get_current_buf = function()
      return 424242
    end
    local values = pack(pcall(fn))
    vim.api.nvim_get_current_buf = original
    if not values[1] or #values[2] ~= 8 or values[2][1] ~= 424242 then
      failures = failures + 1
      io.write(("alias runtime: table alias did not see the replacement\n"))
    end
  end
  -- The bytecode check must catch the reviewer's sabotaged rename.
  local bytecode_cases = 0
  local good_src = "local x = 1 local y = 2 return x - y"
  bytecode_cases = bytecode_cases + 1
  if pcall(verify_bytecode, "sabotage", good_src, "local a = 1 local a = 2 return a - a") then
    failures = failures + 1
    io.write("bytecode: the bad rename was not caught\n")
  end
  bytecode_cases = bytecode_cases + 1
  if not pcall(verify_bytecode, "sabotage-good", good_src, "local a = 1 local b = 2 return a - b") then
    failures = failures + 1
    io.write("bytecode: a correct rename was rejected\n")
  end
  local lua_keywords = {
    ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true, ["elseif"] = true,
    ["end"] = true, ["false"] = true, ["for"] = true, ["function"] = true, ["goto"] = true,
    ["if"] = true, ["in"] = true, ["local"] = true, ["nil"] = true, ["not"] = true,
    ["or"] = true, ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
    ["until"] = true, ["while"] = true,
  }
  for i = 0, 200000 do
    local generated = short_name(i)
    if lua_keywords[generated] then
      failures = failures + 1
      io.write(("short name %d is the keyword %s\n"):format(i, generated))
      break
    end
  end
  if failures > 0 then
    error(("%d selftest(s) failed"):format(failures), 0)
  end
  io.write(("%d minify, %d rename, %d goto statements, %d goto names (%d skipped), %d dynamic, %d alias and %d bytecode cases pass\n"):format(
    #selftest_cases - 1, #rename_cases, goto_statements, #goto_cases, goto_skipped,
    #dynamic_cases, alias_cases, bytecode_cases))
end

local arg1 = _G.arg and _G.arg[1]
if arg1 == "--selftest" or arg1 == "-selftest" or arg1 == "--selftest-goto-keyword" then
  force_goto_keyword = arg1 == "--selftest-goto-keyword"
  selftest()
else
  build()
end
