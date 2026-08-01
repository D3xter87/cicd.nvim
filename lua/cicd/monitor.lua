-- Pipeline polling timers.
--
-- Three independent modes:
--
--   single:  per-job polling until the job reaches a terminal status
--            (success/failed/canceled/skipped). Survives window close — a job
--            triggered with <CR> keeps being watched even after the user
--            closes the browser, and the finish notify still fires.
--
--   batch:   stage-level polling for jobs triggered by 'a'. Reports each
--            skipped job as a warning, immediately errors out on the first
--            failed job, and reports success once every job finishes. Also
--            survives window close.
--
--   watch:   whole-pipeline polling, keyed by repository. Started when a
--            session sees running jobs and kept alive independently of the
--            browser window: it drives both the |cicd-status| read model and
--            the pipeline-finished notification. Polls at `auto_refresh` while
--            the window is showing this repo and at the slower
--            `background_watch` once it isn't.
--
-- Nothing here is scoped to the floating window. Timers are driven by
-- `vim.fn.timer_start`, which fires regardless of the current tab or of
-- whether any cicd window exists, and every mode captures its own `fetch_fn`
-- rather than reading session state — so a notification cannot be stranded by
-- the user closing the browser or switching tabs.
--
-- All provider interaction is injected via a `fetch_fn(cb)` callback supplied
-- by the controller, so this module has no GitLab/GitHub knowledge.

local M = {}

local notify_mod = require("cicd.notify")
local status_mod = require("cicd.status")

---@param category string  see `config.notify`
local function notify(category, msg, level)
  notify_mod.send(category, msg, level)
end

---Replace the notification transport (tests / custom routing). Category
---filtering from `config.notify` still applies in front of it.
---@param fn fun(msg: string, level: integer)|nil
function M.set_notifier(fn)
  notify_mod.set_sink(fn)
end

-- Hard ceiling on how long any single mode keeps polling, so a pipeline that
-- never reaches a terminal status can't leave a timer running for the rest of
-- the session. Overridden by `config.intervals.watch_timeout`.
M.timeout = 1800000

local TERMINAL = {
  success = true,
  passed = true,
  failed = true,
  canceled = true,
  cancelled = true,
  -- A skipped job never runs and never changes again. Without this, watching a
  -- job that ends up skipped would poll forever.
  skipped = true,
}

---Icon + log level for a terminal job status.
---@param job_status string
---@return string icon, integer level
local function outcome(job_status)
  if job_status == "failed" then
    return "✗", vim.log.levels.ERROR
  elseif job_status == "canceled" or job_status == "cancelled" or job_status == "skipped" then
    return "⊘", vim.log.levels.WARN
  end
  return "✓", vim.log.levels.INFO
end

-- --------------------------------------------------------------------------
-- Single-job monitoring
-- --------------------------------------------------------------------------

local single = {
  jobs = {},        -- "<repo_key>\0<job_name>" -> { timer, elapsed }
  interval = 10000,
}

local function single_key(repo_key, job_name)
  return (repo_key or "?") .. "\0" .. job_name
end

---Starts polling for one specific job until it reaches a terminal status.
---Idempotent: a second call for the same job in the same repository is a
---no-op. The repository key keeps a timer left over from one project from
---matching a same-named job in another.
---@param opts { repo_key: string, job_name: string, fetch_fn: fun(cb: fun(pipeline: table|nil, err: string|nil)), on_done: (fun(job_name: string, final_status: string))|nil }
function M.start_single(opts)
  local job_name = opts.job_name
  local key = single_key(opts.repo_key, job_name)
  if single.jobs[key] then return end

  local entry = { elapsed = 0 }

  local function check()
    entry.elapsed = entry.elapsed + single.interval
    if entry.elapsed >= M.timeout then
      notify("errors", string.format("gave up watching job '%s' after %d min",
        job_name, math.floor(M.timeout / 60000)), vim.log.levels.WARN)
      M.stop_single(opts.repo_key, job_name)
      return
    end

    opts.fetch_fn(function(pipeline, err)
      if err or not pipeline then return end
      for _, job in ipairs(pipeline.jobs or {}) do
        if job.name == job_name and TERMINAL[job.status] then
          local icon, level = outcome(job.status)
          notify("job", string.format("%s Job '%s' finished: %s", icon, job_name, job.status), level)
          M.stop_single(opts.repo_key, job_name)
          if opts.on_done then pcall(opts.on_done, job_name, job.status) end
          return
        end
      end
    end)
  end

  entry.timer = vim.fn.timer_start(single.interval, check, { ["repeat"] = -1 })
  single.jobs[key] = entry
end

---@param repo_key string
---@param job_name string
function M.stop_single(repo_key, job_name)
  local key = single_key(repo_key, job_name)
  local entry = single.jobs[key]
  if entry and entry.timer then
    vim.fn.timer_stop(entry.timer)
  end
  single.jobs[key] = nil
end

function M.stop_all_single()
  for key, entry in pairs(single.jobs) do
    if entry.timer then vim.fn.timer_stop(entry.timer) end
    single.jobs[key] = nil
  end
end

---@param repo_key string
---@param job_name string
function M.is_single_active(repo_key, job_name)
  return single.jobs[single_key(repo_key, job_name)] ~= nil
end

-- --------------------------------------------------------------------------
-- Batch monitoring
-- --------------------------------------------------------------------------

local batch = {
  active = false,
  stage = nil,
  job_names = {},
  job_statuses = {},
  timer = nil,
  interval = 5000,
  elapsed = 0,
  first_failed = nil,
  skipped_jobs = {},
}

function M.stop_batch()
  if batch.timer then
    vim.fn.timer_stop(batch.timer)
    batch.timer = nil
  end
  batch.active = false
  batch.stage = nil
  batch.job_names = {}
  batch.job_statuses = {}
  batch.elapsed = 0
  batch.first_failed = nil
  batch.skipped_jobs = {}
end

---@param stage string
---@param job_names string[]
---@param fetch_fn fun(cb: fun(pipeline: table|nil, err: string|nil))
---@param callbacks { on_done: fun()|nil }
function M.start_batch(stage, job_names, fetch_fn, callbacks)
  callbacks = callbacks or {}
  M.stop_batch()

  batch.active = true
  batch.stage = stage
  batch.job_names = job_names
  batch.job_statuses = {}
  batch.elapsed = 0
  batch.first_failed = nil
  batch.skipped_jobs = {}
  for _, name in ipairs(job_names) do batch.job_statuses[name] = "pending" end

  local function check()
    if not batch.active then return end

    batch.elapsed = batch.elapsed + batch.interval
    if batch.elapsed >= M.timeout then
      notify("errors", string.format("gave up watching stage '%s' after %d min",
        batch.stage, math.floor(M.timeout / 60000)), vim.log.levels.WARN)
      M.stop_batch()
      return
    end

    fetch_fn(function(pipeline, err)
      if err or not pipeline or not batch.active then return end
      local jobs = pipeline.jobs

      local all_finished = true
      local all_success = true
      local has_failed = false

      for _, job_name in ipairs(batch.job_names) do
        for _, job in ipairs(jobs) do
          if job.name == job_name then
            local old_status = batch.job_statuses[job_name]
            batch.job_statuses[job_name] = job.status

            if job.status == "skipped" and old_status ~= "skipped" then
              notify("stage", string.format("⊘ Job '%s' was skipped", job_name), vim.log.levels.WARN)
              table.insert(batch.skipped_jobs, job_name)
            end

            if job.status == "running" or job.status == "pending" or job.status == "created" then
              all_finished = false
              all_success = false
            elseif job.status == "failed" then
              has_failed = true
              all_success = false
              if not batch.first_failed then batch.first_failed = job_name end
            elseif job.status ~= "success" and job.status ~= "passed" and job.status ~= "skipped" then
              all_success = false
            end
            break
          end
        end
      end

      if has_failed then
        notify("stage", string.format("✗ Stage '%s' failed: job '%s'", batch.stage, batch.first_failed),
          vim.log.levels.ERROR)
        M.stop_batch()
        if callbacks.on_done then pcall(callbacks.on_done) end
      elseif all_finished then
        if all_success then
          notify("stage", string.format("✓ Stage '%s' completed successfully", batch.stage), vim.log.levels.INFO)
        end
        -- Mixed terminal results (e.g. all canceled, or some success + some
        -- canceled) — stop quietly; the user can read the outcome from the
        -- refreshed window. Failure case is handled by the branch above.
        M.stop_batch()
        if callbacks.on_done then pcall(callbacks.on_done) end
      end
    end)
  end

  batch.timer = vim.fn.timer_start(batch.interval, check, { ["repeat"] = -1 })
  check()
end

-- --------------------------------------------------------------------------
-- Whole-pipeline watch
-- --------------------------------------------------------------------------

local watch = {
  sessions = {},     -- repo_key -> session
  interval = 5000,   -- foreground tick (config.intervals.auto_refresh)
  background = 15000,
}

-- Consecutive fetch failures tolerated before the watcher gives up. A single
-- blip (VPN reconnect, rate limit) must not kill a watch that is otherwise
-- fine, but silently retrying forever would hide a broken token.
local MAX_ERRORS = 3

---How many ticks to skip between fetches while running in the background.
local function background_every()
  return math.max(1, math.ceil(watch.background / watch.interval))
end

---@param repo_key string
function M.stop_watch(repo_key)
  local session = watch.sessions[repo_key]
  if not session then return end
  if session.timer then vim.fn.timer_stop(session.timer) end
  watch.sessions[repo_key] = nil
end

function M.stop_all_watch()
  for key, _ in pairs(watch.sessions) do
    M.stop_watch(key)
  end
end

---@param repo_key string
---@return boolean
function M.is_watching(repo_key)
  return watch.sessions[repo_key] ~= nil
end

---Starts (or keeps) a background watch over one repository's pipeline.
---Idempotent per `repo_key`: calling it on every refresh is the intended
---usage. Feeds `cicd.status` on every poll and notifies once the pipeline
---reaches a terminal state, whether or not any window is open.
---@param opts { repo_key: string, root: string|nil, repo: string, provider: string, ref_label: string, fetch_fn: fun(cb: fun(pipeline: table|nil, err: string|nil)), on_update: (fun(pipeline: table))|nil, is_foreground: (fun(): boolean)|nil, should_skip: (fun(): boolean)|nil, pipeline: table|nil }
function M.start_watch(opts)
  local repo_key = opts.repo_key
  local existing = watch.sessions[repo_key]
  if existing then
    -- Refresh the callbacks so a reopened window re-attaches to the watch that
    -- has been running in the background.
    existing.on_update = opts.on_update
    existing.is_foreground = opts.is_foreground
    existing.should_skip = opts.should_skip
    existing.fetch_fn = opts.fetch_fn
    existing.ref_label = opts.ref_label
    return
  end

  local session = {
    tick = 0,
    elapsed = 0,
    errors = 0,
    statuses = {},
    fetch_fn = opts.fetch_fn,
    on_update = opts.on_update,
    is_foreground = opts.is_foreground,
    should_skip = opts.should_skip,
    root = opts.root,
    repo = opts.repo,
    provider = opts.provider,
    ref_label = opts.ref_label,
  }

  local function build_entry(summary, pipeline)
    return {
      state = summary.state,
      root = session.root,
      repo = session.repo,
      provider = session.provider,
      ref = session.ref_label,
      running = summary.running,
      succeeded = summary.succeeded,
      failed = summary.failed,
      total = summary.total,
      url = pipeline and pipeline.web_url or nil,
    }
  end

  local function report_finished(summary, pipeline)
    if summary.state == "failed" then
      local names = table.concat(summary.failed_names, ", ")
      notify("pipeline", string.format("✗ Pipeline %s failed: %s", session.ref_label, names),
        vim.log.levels.ERROR)
    elseif summary.state == "canceled" then
      notify("pipeline", string.format("⊘ Pipeline %s was canceled", session.ref_label), vim.log.levels.WARN)
    else
      notify("pipeline", string.format("✓ Pipeline %s succeeded (%d job%s)",
        session.ref_label, summary.total, summary.total == 1 and "" or "s"), vim.log.levels.INFO)
    end
    status_mod.finish(session.root, build_entry(summary, pipeline))
  end

  ---Per-job transitions, off by default — on a large pipeline this is a wall
  ---of toasts. Jobs the user triggered themselves are covered by `single`.
  local function report_transitions(jobs)
    if not notify_mod.enabled("per_job") then return end
    for _, job in ipairs(jobs) do
      local prev = session.statuses[job.name]
      if prev and prev ~= job.status and TERMINAL[job.status] then
        local icon, level = outcome(job.status)
        notify("per_job", string.format("%s Job '%s' finished: %s", icon, job.name, job.status), level)
      end
    end
  end

  local function tick()
    session.elapsed = session.elapsed + watch.interval
    if session.elapsed >= M.timeout then
      notify("errors", string.format("stopped watching %s after %d min",
        session.repo, math.floor(M.timeout / 60000)), vim.log.levels.WARN)
      M.stop_watch(repo_key)
      return
    end

    local foreground = session.is_foreground and session.is_foreground() or false
    session.tick = session.tick + 1
    if not foreground and (session.tick % background_every()) ~= 0 then return end
    -- The window owns the screen while the user is typing a filter; refetching
    -- underneath them would fight the redraw.
    if foreground and session.should_skip and session.should_skip() then return end

    session.fetch_fn(function(pipeline, err)
      if not watch.sessions[repo_key] then return end

      if err or not pipeline then
        session.errors = session.errors + 1
        if session.errors >= MAX_ERRORS then
          notify("errors", "stopped watching " .. session.repo .. ": " .. (err or "no pipeline"),
            vim.log.levels.ERROR)
          M.stop_watch(repo_key)
        end
        return
      end
      session.errors = 0

      local jobs = pipeline.jobs or {}
      -- An empty job list means the pipeline hasn't materialized yet (or the
      -- API blinked). Treating it as "no jobs running" would declare success.
      if #jobs == 0 then return end

      local summary = status_mod.summarize(jobs)
      -- Nothing left that runs on its own — every remaining job is manual or
      -- skipped. There is no outcome to wait for and none to announce.
      if summary.total == 0 then
        status_mod.clear(session.root)
        M.stop_watch(repo_key)
        return
      end

      report_transitions(jobs)
      session.statuses = {}
      for _, job in ipairs(jobs) do session.statuses[job.name] = job.status end

      if foreground and session.on_update then
        pcall(session.on_update, pipeline)
      end

      if summary.state == "running" then
        status_mod.set(session.root, build_entry(summary, pipeline))
      else
        report_finished(summary, pipeline)
        M.stop_watch(repo_key)
      end
    end)
  end

  session.timer = vim.fn.timer_start(watch.interval, tick, { ["repeat"] = -1 })
  watch.sessions[repo_key] = session

  -- Seed from the pipeline the caller already has, so the indicator lights up
  -- the moment watching starts rather than one poll later.
  if opts.pipeline and opts.pipeline.jobs and #opts.pipeline.jobs > 0 then
    local seed = status_mod.summarize(opts.pipeline.jobs)
    if seed.total > 0 then
      for _, job in ipairs(opts.pipeline.jobs) do session.statuses[job.name] = job.status end
      status_mod.set(session.root, build_entry(seed, opts.pipeline))
    end
  end
end

-- --------------------------------------------------------------------------

---Stops every timer this module owns. Not called on window close — closing the
---browser deliberately leaves monitoring running.
function M.stop_all()
  M.stop_all_single()
  M.stop_batch()
  M.stop_all_watch()
end

---@param cfg table  cicd.config.get() output
function M.configure(cfg)
  if cfg and cfg.intervals then
    single.interval = cfg.intervals.single_monitor or single.interval
    batch.interval = cfg.intervals.batch_monitor or batch.interval
    watch.interval = cfg.intervals.auto_refresh or watch.interval
    watch.background = cfg.intervals.background_watch or watch.background
    M.timeout = cfg.intervals.watch_timeout or M.timeout
  end
end

return M
