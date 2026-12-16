-- Controller: orchestrates provider ↔ UI ↔ monitor.
--
-- Responsibilities:
--   * open(): detect git remote → choose provider → build remote ctx → open
--             window, wire keymaps, fetch initial pipeline.
--   * refresh_pipeline(): pull the current pipeline through the provider,
--             update state, re-render, arm the background watch.
--   * trigger_selected_job / trigger_all_stage_jobs: run_action via provider
--             then hand off to monitor for status notifications.
--   * trigger_selected_job_with_variables: same as trigger_selected_job for a
--             manual job, with variables collected in a small editor first.
--
-- Everything handed to `cicd.monitor` captures its provider/remote/ref by
-- value rather than reading `ctx`. `ctx` describes the *open window*, and is
-- cleared when the window closes; monitoring deliberately outlives the window,
-- so a monitor reading `ctx` would silently stop working the moment the user
-- pressed `q` — and only appear to recover on the next `:Cicd`.

local M = {}

local state_mod = require("cicd.state")
local config_mod = require("cicd.config")
local stages_mod = require("cicd.ui.stages")
local filter_mod = require("cicd.ui.filter")
local window_mod = require("cicd.ui.window")
local keymaps_mod = require("cicd.ui.keymaps")
local target_mod = require("cicd.target")
local git_util = require("cicd.util.git")
local monitor = require("cicd.monitor")
local browser = require("cicd.util.browser")
local joblog = require("cicd.joblog")
local notify_mod = require("cicd.notify")
local status_mod = require("cicd.status")
local varsedit = require("cicd.ui.varsedit")

-- The open session is a `CicdTarget` (see cicd.target): provider, remote,
-- ref, repo_key, root (identifies the repo for status/tab mapping), label.
---@type CicdTarget|nil
local ctx = nil  -- current open-session context

---@param category string  see `config.notify`
local function notify(category, msg, level)
  notify_mod.send(category, msg, level)
end

local RUNNING = { running = true, pending = true, created = true }

local function has_running_jobs()
  for _, job in ipairs(state_mod.state.jobs) do
    if RUNNING[job.status] then return true end
  end
  return false
end

---Builds a fetcher bound to a *snapshot* of the session. The captured values
---keep polling correct after `close_window` clears `ctx` — see the note at the
---top of this file.
---@param session CicdTarget
---@return fun(cb: fun(pipeline: table|nil, err: string|nil))
local function build_fetch_fn(session)
  local provider, remote, ref = session.provider, session.remote, session.ref
  return function(cb)
    provider.fetch_current_pipeline(remote, ref, cb)
  end
end

---Switches `ctx`/`state` from a SHA target to its branch-HEAD fallback. Called
---once per session, when a SHA ref yields no pipeline. Updates the header
---label so the UI reflects that the user is looking at the branch latest,
---not the originally-requested commit.
local function apply_branch_fallback()
  local state = state_mod.state
  if not ctx or state.fallback_attempted then return false end
  state.fallback_attempted = true

  -- The caller's branch (e.g. the branch under review) wins over whatever
  -- happens to be checked out locally.
  local branch = ctx.ref.fallback_branch or git_util.current_branch(ctx.root)
  -- Detached HEAD reports "HEAD" from `rev-parse --abbrev-ref`; there is no
  -- branch to fall back to, so don't query `?ref=HEAD` (which matches nothing).
  if branch == "" or branch == "HEAD" then return false end

  local original_short = state.ref and state.ref.short
  ctx.ref = { kind = "branch", value = branch }
  state.ref = ctx.ref
  local text = target_mod.describe(ctx.ref, ctx.label)
  if original_short then
    state.branch = string.format("%s (no pipeline for %s)", text, original_short)
  else
    state.branch = text
  end
  notify("errors", "no pipeline for commit — showing branch '" .. branch .. "' latest", vim.log.levels.DEBUG)
  return true
end

---Pushes a freshly-fetched pipeline into the UI state and re-renders, keeping
---the user's stage/cursor position where it still exists. Shared by the manual
---refresh path and the background watch tick.
---@param pipeline table
local function apply_pipeline(pipeline)
  local state = state_mod.state
  if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then return end

  local saved_stage_idx = state.current_stage_idx
  local saved_cursor_line = state.cursor_line

  state.jobs = pipeline.jobs or {}
  state.pipeline_web_url = pipeline.web_url
  state.jobs_by_stage = stages_mod.group_by_stage(state.jobs)
  state.stages = stages_mod.order_by_dependencies(state.jobs)

  if saved_stage_idx <= #state.stages then
    state.current_stage_idx = saved_stage_idx
  else
    state.current_stage_idx = 1
  end

  local current_jobs = stages_mod.get_current_stage_jobs(state)
  if saved_cursor_line <= #current_jobs then
    state.cursor_line = saved_cursor_line
  else
    state.cursor_line = math.max(1, #current_jobs)
  end

  filter_mod.apply(false)
end

---Arms (or re-arms) the background watch for the current session. Idempotent:
---calling it on every refresh re-attaches the freshly-opened window's render
---callback to a watch that may have been running in the background since the
---last time the user closed it.
---@param pipeline table  the pipeline just fetched, used to seed the indicator
local function ensure_watch(pipeline)
  if not ctx then return end
  local session = ctx
  monitor.start_watch({
    repo_key = session.repo_key,
    root = session.root,
    repo = session.remote.path,
    provider = state_mod.state.provider_name,
    ref_label = state_mod.state.branch,
    pipeline = pipeline,
    fetch_fn = build_fetch_fn(session),
    on_update = apply_pipeline,
    -- The watch belongs to a repository, not to a window. It runs at the fast
    -- interval only while the browser is actually showing this repo.
    is_foreground = function()
      local st = state_mod.state
      return ctx == session
          and st.buf ~= nil
          and vim.api.nvim_buf_is_valid(st.buf)
    end,
    should_skip = function() return state_mod.state.filter_mode end,
  })
end

function M.refresh_pipeline()
  local state = state_mod.state
  if not ctx or not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then return end

  ctx.provider.fetch_current_pipeline(ctx.remote, ctx.ref, function(pipeline, err)
    if err then
      notify("errors", "" .. err, vim.log.levels.ERROR)
      return
    end
    if not pipeline then return end

    -- An MR's latest pipeline may have run on an older commit than the one
    -- asked for (a push with no pipeline yet): the header names what ran.
    if ctx.ref.mr_iid and pipeline.sha and ctx.ref.kind == "sha" and pipeline.sha ~= ctx.ref.value then
      state.branch = target_mod.describe(
        { kind = "sha", value = pipeline.sha, short = pipeline.sha:sub(1, 7) }, ctx.label)
        .. " (MR pipeline; head " .. (ctx.ref.short or ctx.ref.value:sub(1, 7)) .. ")"
    end

    -- SHA targets with no matching pipeline: fall back to branch HEAD once.
    if ctx.ref.kind == "sha"
        and (not pipeline.jobs or #pipeline.jobs == 0)
        and not state.fallback_attempted then
      if apply_branch_fallback() then
        return M.refresh_pipeline()
      end
    end

    apply_pipeline(pipeline)

    if has_running_jobs() then
      ensure_watch(pipeline)
    end
  end)
end

---After a job action went through: watch that job until it settles (the
---notification arrives even with the browser closed) and refresh the list
---once the provider has had a moment to register the new status.
---@param session CicdTarget  snapshot taken when the action was issued
---@param job table
local function watch_triggered_job(session, job)
  monitor.start_single({
    repo_key = session.repo_key,
    job_name = job.name,
    fetch_fn = build_fetch_fn(session),
    on_done = function()
      if state_mod.state.buf and vim.api.nvim_buf_is_valid(state_mod.state.buf) then
        M.refresh_pipeline()
      end
    end,
  })
  vim.defer_fn(function() M.refresh_pipeline() end, 1000)
end

---The job under the cursor, when it can be acted on.
---@return table|nil job
local function selected_job()
  local state = state_mod.state
  local current_jobs = stages_mod.get_current_stage_jobs(state)
  if #current_jobs == 0 then return nil end
  local job = current_jobs[state.cursor_line]
  if not job or not job.id then return nil end
  return job
end

local function trigger_selected_job()
  if not ctx then return end
  local job = selected_job()
  if not job then return end

  local session = ctx
  session.provider.run_action(session.remote, job, function(ok, err)
    if not ok then
      notify("errors", (err or "action failed"), vim.log.levels.ERROR)
      return
    end
    watch_triggered_job(session, job)
  end)
end

-- Variables text last entered per job (repo + job name), offered again the
-- next time 'v' is pressed on it -- a cancelled draft included. Kept in memory
-- for the Neovim session only: values may well be secrets, so nothing is
-- written to disk.
---@type table<string, string[]>
local last_vars = {}

---'v' — play the selected manual job with variables typed into a small editor
---(see cicd.ui.varsedit). Submitting no variables is a plain play.
local function trigger_selected_job_with_variables()
  if not ctx then return end
  -- Snapshot both before the editor opens: the background watch may re-render
  -- the list (and move the cursor) while the user is typing.
  local session = ctx
  local job = selected_job()
  if not job then return end

  local provider = session.provider
  if not provider.job_variables then
    notify("errors", "job variables are not supported for " .. session.provider_name, vim.log.levels.WARN)
    return
  end
  if provider.job_action(job) ~= "play" then
    notify("errors", string.format(
      "variables can only be set when playing a manual job ('%s' is %s)", job.name, tostring(job.status)),
      vim.log.levels.WARN)
    return
  end

  local memo_key = session.repo_key .. "\n" .. job.name
  varsedit.open({
    title = job.name,
    lines = last_vars[memo_key],
    on_cancel = function(raw_lines)
      last_vars[memo_key] = raw_lines
    end,
    on_submit = function(list, raw_lines)
      last_vars[memo_key] = raw_lines
      provider.run_action(session.remote, job, function(ok, err)
        if not ok then
          notify("errors", (err or "action failed"), vim.log.levels.ERROR)
          return
        end
        watch_triggered_job(session, job)
      end, { variables = list })
    end,
  })
end

local function open_url(url)
  if browser.open(url) then
    notify("actions", "opened " .. url)
  else
    notify("errors", "could not open browser — copy URL manually: " .. url, vim.log.levels.WARN)
  end
end

---'o' — open the selected job's page in the system browser.
local function open_selected_job_web()
  local state = state_mod.state
  local current_jobs = stages_mod.get_current_stage_jobs(state)
  if #current_jobs == 0 then return end
  local job = current_jobs[state.cursor_line]
  if not job then return end
  if job.web_url and job.web_url ~= "" then
    open_url(job.web_url)
  else
    notify("errors", "no web URL for this job", vim.log.levels.WARN)
  end
end

---'O' — open the whole pipeline / latest run in the browser. Uses the URL the
---refresh already captured; falls back to a fresh resolve_web_url lookup that
---honors the session's (possibly branch-fallback) ref.
local function open_pipeline_web()
  local state = state_mod.state
  if state.pipeline_web_url and state.pipeline_web_url ~= "" then
    return open_url(state.pipeline_web_url)
  end
  if not ctx or type(ctx.provider.resolve_web_url) ~= "function" then
    notify("errors", "no pipeline URL available", vim.log.levels.WARN)
    return
  end
  ctx.provider.resolve_web_url(ctx.remote, ctx.ref, function(url, err)
    if not url then
      notify("errors", (err or "could not resolve pipeline URL"), vim.log.levels.ERROR)
      return
    end
    open_url(url)
  end)
end

---'L' — fetch the selected job's log/trace and show it in a floating viewer
---(see cicd.joblog). The viewer keeps the provider/remote it was opened with,
---so it keeps refreshing after the browser closes.
local function view_selected_job_log()
  local state = state_mod.state
  if not ctx then return end
  local current_jobs = stages_mod.get_current_stage_jobs(state)
  if #current_jobs == 0 then return end
  local job = current_jobs[state.cursor_line]
  if not job or not job.id then return end
  joblog.show(ctx.provider, ctx.remote, job)
end

local ACTIONABLE = {
  manual = true,
  failed = true,
  canceled = true,
  cancelled = true,
  running = true,
  pending = true,
  created = true,
}

local function trigger_all_stage_jobs()
  local state = state_mod.state
  if not ctx then return end
  local current_stage = state.stages[state.current_stage_idx]
  if not current_stage then return end

  -- Respect the active filter: get_current_stage_jobs returns the visible
  -- subset, so 'a' acts only on what the user actually sees.
  local visible_jobs = stages_mod.get_current_stage_jobs(state)
  if #visible_jobs == 0 then return end

  local jobs_to_trigger = {}
  local job_names = {}
  for _, job in ipairs(visible_jobs) do
    if ACTIONABLE[job.status] then
      table.insert(jobs_to_trigger, job)
      table.insert(job_names, job.name)
    end
  end
  if #jobs_to_trigger == 0 then return end

  local session = ctx
  local triggered_count = 0
  local total = #jobs_to_trigger
  for _, job in ipairs(jobs_to_trigger) do
    session.provider.run_action(session.remote, job, function(ok, err)
      if not ok then
        notify("errors", (err or ("action failed for '" .. job.name .. "'")), vim.log.levels.ERROR)
      end
      triggered_count = triggered_count + 1
      if triggered_count == total then
        monitor.start_batch(current_stage, job_names, build_fetch_fn(session), {
          on_done = function()
            if state_mod.state.buf and vim.api.nvim_buf_is_valid(state_mod.state.buf) then
              M.refresh_pipeline()
            end
          end,
        })
        vim.defer_fn(function() M.refresh_pipeline() end, 1000)
      end
    end)
  end
end

---Closing the browser tears down the window only. Every monitor keeps running:
---the whole point of the background watch is that you can fire off a job, close
---the float, and still be told when it finishes.
local function close_window()
  window_mod.close()
  ctx = nil
end

---@param opts? CicdTargetOpts  { branch } | { tag } | { commit_sha } | { mr_iid },
---                    plus optional `root` / `label`. Without a ref, the
---                    `default_target` hook decides, then the current HEAD.
function M.open(opts)
  local state = state_mod.state
  state_mod.reset()

  local cfg = config_mod.get()
  monitor.configure(cfg)

  local session, err = target_mod.build(opts)
  if not session then
    notify("errors", (err or "could not resolve target"), vim.log.levels.ERROR)
    return
  end

  state.ref = session.ref
  state.branch = target_mod.describe(session.ref, session.label)
  state.provider_name = session.provider_name
  ctx = session

  -- Opening the browser is the acknowledgement: whatever outcome the indicator
  -- was holding for this repo, the user is now looking at it.
  status_mod.clear(ctx.root)

  window_mod.create()
  keymaps_mod.setup({
    close = close_window,
    trigger_selected = trigger_selected_job,
    trigger_with_vars = trigger_selected_job_with_variables,
    trigger_all = trigger_all_stage_jobs,
    refresh = M.refresh_pipeline,
    open_job = open_selected_job_web,
    open_pipeline = open_pipeline_web,
    view_log = view_selected_job_log,
  })

  vim.api.nvim_set_option_value("modifiable", true, { buf = state.buf })
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, {
    "",
    "  Loading pipeline data...",
    "",
  })
  vim.api.nvim_set_option_value("modifiable", false, { buf = state.buf })

  M.refresh_pipeline()
end

return M
