-- The optional darkline backend (https://github.com/anomalyco/darkline): it
-- renders PDF pages in parallel and recognises text in scanned pages for the text view.
-- Used when it is installed and `pdf_backend` isn't "ghostscript"; everything else falls
-- back to Ghostscript and poppler, so nothing breaks without it.
local M = {}

local function config()
  return require("docview").config
end

local valid = { auto = true, darkline = true, ghostscript = true }

--- The configured `pdf_backend`: "auto", "darkline" or "ghostscript". An unknown value
--- acts as "auto" and warns once per session, naming the value.
function M.backend()
  local value = config().pdf_backend
  if valid[value] then
    return value
  end
  if not M._warned then
    M._warned = true
    vim.notify(("docview: unknown pdf_backend %s, using \"auto\""):format(vim.inspect(value)), vim.log.levels.WARN)
  end
  return "auto"
end

--- Whether darkline is used for page rendering and PDF text.
function M.usable()
  return M.backend() ~= "ghostscript" and vim.fn.executable("darkline") == 1
end

--- The `--ocr` mode for darkline's `text`: "auto" or "off".
function M.ocr()
  return config().pdf_ocr == false and "off" or "auto"
end

--- Where PP-OCR model files are expected when the platform has no built-in OCR engine.
function M.models_dir()
  local env = vim.env.READER_OCR_MODELS
  if env and env ~= "" then
    return env
  end
  return (vim.env.HOME or "") .. "/.cache/reader-ocr/models"
end

--- Whether OCR can run: Apple Vision is built into macOS; elsewhere PP-OCR needs its models.
function M.ocr_available()
  return vim.fn.has("mac") == 1 or vim.fn.isdirectory(M.models_dir()) == 1
end

return M
