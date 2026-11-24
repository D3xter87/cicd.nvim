-- :CicdWeb [branch|<sha>]
--
-- Opens the pipeline / workflow run for the resolved ref in the system
-- default browser. Without an argument: `config.default_target` decides, and
-- without one the current HEAD SHA (so the user lands on the pipeline that ran
-- for their currently-checked-out commit). Falls back to a sensible
-- commit/branch listing URL when no matching pipeline exists.

local M = {}

local target_mod = require("cicd.target")
local browser = require("cicd.util.browser")
local notify_mod = require("cicd.notify")
local status_mod = require("cicd.status")

---@param category string  see `config.notify`
local function notify(category, msg, level)
  notify_mod.send(category, msg, level)
end

---@param opts? CicdTargetOpts
function M.run(opts)
  local target, err = target_mod.build(opts)
  if not target then
    notify("errors", (err or "could not resolve target"), vim.log.levels.ERROR)
    return
  end

  local provider = target.provider
  if type(provider.resolve_web_url) ~= "function" then
    notify("errors", "provider '" .. target.provider_name .. "' has no web URL support", vim.log.levels.ERROR)
    return
  end

  provider.resolve_web_url(target.remote, target.ref, function(url, resolve_err)
    if not url then
      notify("errors", (resolve_err or "could not resolve web URL"), vim.log.levels.ERROR)
      return
    end
    if browser.open(url) then
      -- Landing on the pipeline page counts as having seen its outcome, the
      -- same way opening the float does — drop the status badge for this repo.
      status_mod.clear(target.root)
      notify("actions", "opened " .. url)
    else
      notify("errors", "could not open browser — copy URL manually: " .. url, vim.log.levels.WARN)
    end
  end)
end

return M
