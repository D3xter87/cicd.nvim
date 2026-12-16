-- Public Lua API for other plugins and user config: fetch a pipeline, act on
-- its jobs, show a job's log, open the browser — without the floating UI.
--
-- Every function takes the same `opts` as `open_pipeline_browser`
-- (see cicd.target: branch / tag / commit_sha / mr_iid / root / label). A
-- ref-less opts goes through `config.default_target`, exactly like `:Cicd`.
-- Nothing here touches the browser's state, the background watch or the
-- status badge. See |cicd-api|.

local M = {}

local target_mod = require("cicd.target")
local status_mod = require("cicd.status")

-- Whole-pipeline states a provider may report with confidence. GitHub has no
-- pipeline object (one run per workflow), so its aggregate is derived here.
local KNOWN = {
  success = true, failed = true, running = true, pending = true,
  manual = true, canceled = true, skipped = true, created = true,
}

---Aggregate status for a pipeline: the provider's own when it has one (GitLab),
---otherwise derived from the jobs.
---@param provider_name string
---@param pipeline table
---@return string
local function pipeline_status(provider_name, pipeline)
  local jobs = pipeline.jobs or {}
  -- Providers report "nothing found" as an id-less (GitLab) or job-less
  -- synthetic (GitHub, id "multi") pipeline.
  if #jobs == 0 and (pipeline.id == nil or provider_name == "github") then
    return "none"
  end
  if provider_name ~= "github" and KNOWN[pipeline.status] then
    return pipeline.status
  end
  local summary = status_mod.summarize(jobs)
  if summary.total == 0 then
    -- Only manual / skipped jobs: nothing ran on its own.
    for _, job in ipairs(jobs) do
      if job.status == "manual" then return "manual" end
    end
    return "skipped"
  end
  return summary.state
end

---Adds what callers outside the browser need: the aggregate `status`, a
---`summary` (counts), and per job the `action` (`run` would do) + its label.
---@param target CicdTarget
---@param pipeline table
---@return table pipeline
local function decorate(target, pipeline)
  local provider = target.provider
  pipeline.jobs = pipeline.jobs or {}
  pipeline.provider = target.provider_name
  pipeline.status = pipeline_status(target.provider_name, pipeline)
  pipeline.summary = status_mod.summarize(pipeline.jobs)
  -- Only the caller's label: the requested ref may not be what ran (an MR's
  -- latest pipeline, a branch fallback) -- `pipeline.sha` says what did.
  pipeline.label = target.label
  for _, job in ipairs(pipeline.jobs) do
    if type(provider.job_action) == "function" then
      job.action, job.action_label = provider.job_action(job)
    end
  end
  return pipeline
end

---Fetch the current pipeline for `opts`, with its jobs. A commit with no
---pipeline falls back to `opts.branch` (or nothing), like the browser does.
---
---The pipeline: `{ id, status, web_url, sha, jobs, summary, label, provider }`;
---`sha` is the commit it ran on, `label` the caller's `opts.label`.
---`status` is one of success, failed, running, pending, manual, canceled,
---skipped, created, or "none" when there is no pipeline at all. Each job:
---`{ id, name, stage, status, duration, web_url, action, action_label, raw }`,
---where `action` is "play" | "retry" | "cancel" | nil.
---@param opts CicdTargetOpts|nil
---@param cb fun(pipeline: table|nil, err: string|nil)
function M.fetch(opts, cb)
  local target, err = target_mod.build(opts)
  if not target then return cb(nil, err) end
  local provider, remote, ref = target.provider, target.remote, target.ref

  provider.fetch_current_pipeline(remote, ref, function(pipeline, ferr)
    if not pipeline then return cb(nil, ferr or "no pipeline") end
    local empty = not pipeline.jobs or #pipeline.jobs == 0
    if empty and ref.kind == "sha" and ref.fallback_branch then
      local branch_ref = { kind = "branch", value = ref.fallback_branch }
      return provider.fetch_current_pipeline(remote, branch_ref, function(p2, err2)
        if not p2 then return cb(nil, err2 or "no pipeline") end
        cb(decorate(target, p2))
      end)
    end
    cb(decorate(target, pipeline))
  end)
end

---Run the job's action (play / retry / cancel — see `job.action`).
---
---`run_opts.variables` passes job variables to a play, as a map
---`{ KEY = "value" }` or a list `{ { key = "KEY", value = "value" }, ... }`.
---GitLab manual jobs only: with any other action or provider the call fails
---(`cb(false, err)`) instead of running without them.
---@param opts CicdTargetOpts|nil
---@param job table  a job from `fetch`
---@param cb fun(ok: boolean, err: string|nil)|nil
---@param run_opts { variables: table|nil }|nil
function M.run(opts, job, cb, run_opts)
  cb = cb or function() end
  local list, verr = require("cicd.variables").normalize(run_opts and run_opts.variables)
  if not list then return cb(false, verr) end
  local target, err = target_mod.build(opts)
  if not target then return cb(false, err) end
  target.provider.run_action(target.remote, job, cb, { variables = list })
end

---Show the job's log in the floating log viewer (auto-refreshing while the
---job runs).
---@param opts CicdTargetOpts|nil
---@param job table  a job from `fetch`
function M.log(opts, job)
  local target, err = target_mod.build(opts)
  if not target then
    require("cicd.notify").send("errors", err or "could not resolve target", vim.log.levels.ERROR)
    return
  end
  require("cicd.joblog").show(target.provider, target.remote, job)
end

---Open the pipeline browser (same as `:Cicd`).
---@param opts CicdTargetOpts|nil
function M.open(opts)
  require("cicd.controller").open(opts)
end

---Open the pipeline in the system browser (same as `:CicdWeb`).
---@param opts CicdTargetOpts|nil
function M.web(opts)
  require("cicd.actions.web").run(opts)
end

return M
