-- Job log viewer: fetch a job's log/trace and show it in the floating log
-- view. Shared by the pipeline browser (`L`) and `cicd.api.log`.

local M = {}

local config_mod = require("cicd.config")
local logview = require("cicd.ui.logview")
local notify_mod = require("cicd.notify")

-- Statuses for which a job's log is final and won't grow — no point polling.
local LOG_TERMINAL = {
  success = true, passed = true, failed = true,
  canceled = true, cancelled = true, skipped = true,
}

---Open the log of `job`. Auto-refreshes while the job may still be producing
---output; `r` inside the viewer refreshes on demand.
---@param provider table
---@param remote table
---@param job table  normalized job (must have id)
function M.show(provider, remote, job)
  if not job or not job.id then return end
  if type(provider.fetch_job_log) ~= "function" then
    notify_mod.send("errors", "provider has no log support", vim.log.levels.ERROR)
    return
  end

  local view = logview.open_loading(job.name or "job")

  local function fetcher(cb)
    provider.fetch_job_log(remote, job, cb)
  end

  -- Initial load surfaces fetch errors to the user.
  fetcher(function(text, err)
    if err then
      notify_mod.send("errors", "could not fetch log: " .. err, vim.log.levels.ERROR)
      logview.set_body(view, "")
      return
    end
    logview.set_body(view, text or "")
  end)

  -- Poll while the job isn't in a terminal state. Manual 'r' works regardless.
  local intervals = config_mod.get().intervals or {}
  local interval = math.max(intervals.log_refresh or 3000, intervals.min or 3000)
  logview.attach_refresh(view, fetcher, {
    interval = interval,
    auto = not LOG_TERMINAL[job.status],
  })
end

return M
