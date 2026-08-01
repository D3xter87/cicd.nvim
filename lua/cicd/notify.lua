-- Category-aware notification sink.
--
-- Every user-facing message in the plugin goes through `M.send(category, ...)`
-- so a user can silence individual classes of message from `setup()`:
--
--   require("cicd").setup({ notify = { job = false, pipeline = false } })
--
-- The motivating case: a statusline indicator driven by |cicd-status| already
-- shows the outcome of a pipeline, which makes the corresponding toasts pure
-- duplication — but the same user still wants to hear about a missing token or
-- a rejected action. Categories are documented in `config.lua`.
--
-- `M.set_sink` replaces the underlying transport (tests, or a user routing
-- messages somewhere other than `vim.notify`); category filtering still runs
-- in front of it.

local M = {}

local config_mod = require("cicd.config")

local sink

---Replace the transport used for every category that passes the filter.
---@param fn fun(msg: string, level: integer)|nil  nil restores `vim.notify`
function M.set_sink(fn)
  sink = fn
end

---@param category string  key in `config.notify`
---@return boolean
function M.enabled(category)
  local cfg = config_mod.get().notify or {}
  if cfg.enabled == false then return false end
  -- Unknown categories are audible: a message is better than silence when the
  -- caller passes a key that predates the user's config.
  return cfg[category] ~= false
end

---@param category string  key in `config.notify` ("job", "errors", ...)
---@param msg string
---@param level integer|nil  vim.log.levels.*, defaults to INFO
function M.send(category, msg, level)
  if not M.enabled(category) then return end
  level = level or vim.log.levels.INFO
  if sink then
    sink(msg, level)
  else
    vim.notify(msg, level, { title = "CI/CD" })
  end
end

return M
