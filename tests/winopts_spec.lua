local winopts = require("docview.winopts")

local function options()
  return { wrap = false, number = false, conceallevel = 2 }
end

test("claiming equal options again only re-sets the ones that changed", function()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local win = vim.api.nvim_get_current_win()
  vim.wo[win].wrap, vim.wo[win].number, vim.wo[win].conceallevel = true, true, 0

  winopts.claim(buf, options())
  eq(false, vim.wo[win].wrap)
  eq(false, vim.wo[win].number)
  eq(2, vim.wo[win].conceallevel)

  local sets = {}
  local original = vim.api.nvim_set_option_value
  vim.api.nvim_set_option_value = function(name, value, opts)
    sets[#sets + 1] = name
    return original(name, value, opts)
  end
  local ok, err = pcall(function()
    -- style.edit builds a new options table on every call.
    winopts.claim(buf, options())
    eq({}, sets, "nothing is set when the options are already applied")
    original("conceallevel", 0, { scope = "local", win = win })
    winopts.claim(buf, options())
    eq({ "conceallevel" }, sets, "only the option that changed is set")
    eq(2, vim.wo[win].conceallevel)
  end)
  vim.api.nvim_set_option_value = original

  winopts.release(buf)
  eq(true, vim.wo[win].wrap)
  eq(true, vim.wo[win].number)
  eq(0, vim.wo[win].conceallevel)
  if not ok then
    error(err, 0)
  end
end)

test("a different claim still puts the window's own values back in between", function()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  local win = vim.api.nvim_get_current_win()
  vim.wo[win].wrap, vim.wo[win].number, vim.wo[win].conceallevel = true, true, 0

  winopts.claim(buf, options())
  winopts.claim(buf, { wrap = true, number = true, conceallevel = 1 })
  eq(true, vim.wo[win].wrap)
  eq(true, vim.wo[win].number)
  eq(1, vim.wo[win].conceallevel)

  winopts.release(buf)
  eq(true, vim.wo[win].wrap)
  eq(true, vim.wo[win].number)
  eq(0, vim.wo[win].conceallevel)
end)
