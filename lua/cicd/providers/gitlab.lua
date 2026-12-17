-- GitLab REST v4 provider.
--
-- Maps the formerly-glab-driven operations to HTTPS calls:
--   fetch_current_pipeline  = pipelines?ref=<branch>&per_page=1  +  pipelines/:id/jobs
--                             (a commit: pipelines?sha=<sha>&ref=<its branch>,
--                             newest by id -- GitLab's "latest")
--   run_action              = jobs/:id/play (manual, optionally with variables)
--                             | jobs/:id/retry (failed/canceled) | jobs/:id/cancel
--
-- Jobs are returned in the normalized shape that UI already consumes (the
-- same fields that `glab ci get` used to produce, so render code doesn't care).

local M = {}

M.name = "gitlab"

local client = require("cicd.http.client")
local auth = require("cicd.http.auth")

-- vim.json.decode maps JSON `null` to vim.NIL (a userdata). vim.NIL is
-- truthy in Lua, which silently breaks `if x then ...` checks downstream.
-- We collapse NIL to plain nil at the provider boundary so UI / monitor
-- never have to think about it.
local function nullable(v)
  if v == vim.NIL then return nil end
  return v
end

local STATUS_MAP = {
  success = "success",
  passed = "success",
  failed = "failed",
  running = "running",
  pending = "pending",
  preparing = "pending",
  waiting_for_resource = "pending",
  scheduled = "pending",
  manual = "manual",
  canceled = "canceled",
  cancelled = "canceled",
  skipped = "skipped",
  created = "created",
}

local function normalize_status(s)
  s = nullable(s)
  return STATUS_MAP[s] or s or "created"
end

local function normalize_needs(needs)
  needs = nullable(needs)
  if type(needs) ~= "table" then return nil end
  local out = {}
  for _, n in ipairs(needs) do
    if type(n) == "table" then
      table.insert(out, n.job or n.name)
    elseif type(n) == "string" then
      table.insert(out, n)
    end
  end
  return out
end

local function normalize_job(raw)
  local duration = nullable(raw.duration)
  return {
    id = nullable(raw.id),
    name = nullable(raw.name) or "?",
    status = normalize_status(raw.status),
    stage = nullable(raw.stage) or "",
    duration = type(duration) == "number" and duration or nil,
    needs = normalize_needs(raw.needs),
    web_url = nullable(raw.web_url),
    raw = raw,
  }
end

---For GitLab the API lives on the same host as the git remote (only the path
---differs: /api/v4). Auth host therefore equals the remote host.
---@param remote_host string
---@return string
function M.auth_host_for(remote_host)
  return remote_host
end

---Builds the provider-specific remote context used by all subsequent calls.
---Scheme resolution order:
---   1. cfg.host_bases[host]         (explicit full base URL override)
---   2. cfg.host_schemes[host]       (just override the scheme)
---   3. remote_info.scheme           (taken from `git remote get-url`)
---   4. "https"                      (default for SSH/scp remotes)
---@param remote_info { host: string, path: string, scheme: string|nil }
---@param cfg table  output of cicd.config.get()
---@return table|nil remote, string|nil err
function M.build_remote(remote_info, cfg)
  local auth_host = M.auth_host_for(remote_info.host)
  local token, err = auth.get_token(auth_host, "gitlab", cfg)
  if not token then return nil, err end

  local base_url
  if cfg.host_bases and cfg.host_bases[remote_info.host] then
    base_url = cfg.host_bases[remote_info.host]
  else
    local scheme = (cfg.host_schemes and cfg.host_schemes[remote_info.host])
        or remote_info.scheme
        or "https"
    base_url = string.format("%s://%s/api/v4", scheme, remote_info.host)
  end

  return {
    host = remote_info.host,
    auth_host = auth_host,
    path = remote_info.path,
    base_url = base_url,
    project_id = client.uri_encode(remote_info.path),
    headers = auth.headers_for("gitlab", token),
  }
end

---Latest pipeline of a merge request — the one its MR page shows. Detached
---merge-request and merged-results pipelines run on a ref like
---`refs/merge-requests/:iid/head` and (merged results) on a temporary merge
---commit, so neither a `ref=<branch>` nor a `sha=<head>` query is guaranteed
---to find them. Calls back with nil when the MR has none or the lookup fails;
---callers then fall back to the ref/sha query.
---@param remote table
---@param iid integer|string
---@param cb fun(raw: table|nil)
local function latest_mr_pipeline(remote, iid, cb)
  client.request({
    url = string.format("%s/projects/%s/merge_requests/%s/pipelines",
      remote.base_url, remote.project_id, tostring(iid)),
    method = "get",
    headers = remote.headers,
    query = { per_page = 1 },
  }, function(res)
    if not res.ok then return cb(nil) end
    local list = client.decode_json(res.body)
    if type(list) == "table" and type(list[1]) == "table" and list[1].id then
      return cb(list[1])
    end
    cb(nil)
  end)
end

---Fetches the latest pipeline for the given ref, then its jobs. With
---`ref.mr_iid` the merge request's own latest pipeline comes first (see
---`latest_mr_pipeline`). GitLab's `ref` filter matches branch/tag *names*
---only, NOT commit SHAs — and a tag's pipeline is keyed by the commit it points
---to (its ref is the triggering branch), so SHA and tag targets must query the
---dedicated `sha` parameter. A SHA target that knows its branch narrows the
---query to it (see `_find_ref_pipeline`).
---@param remote table
---@param ref CicdRef
---@param cb fun(pipeline: table|nil, err: string|nil)
function M.fetch_current_pipeline(remote, ref, cb)
  if ref.mr_iid then
    return latest_mr_pipeline(remote, ref.mr_iid, function(raw)
      if raw then return M._fetch_jobs(remote, raw, ref, cb) end
      M._fetch_ref_pipeline(remote, ref, cb)
    end)
  end
  M._fetch_ref_pipeline(remote, ref, cb)
end

---The commit a ref's pipelines are keyed by: the SHA itself, or a tag's target
---commit (see `fetch_current_pipeline`). nil for a branch.
---@param ref CicdRef
---@return string|nil
local function commit_of(ref)
  if ref.kind == "sha" then return ref.value end
  if ref.kind == "tag" then return ref.sha end
  return nil
end

---Internal: the newest pipeline (raw, from the list endpoint) for the ref --
---the one GitLab's pipelines page badges "latest" -- or nil when there is none.
---
---"Newest" is by pipeline id (creation order), not `updated_at`: playing a
---manual job or retrying one in an older pipeline bumps its `updated_at` past
---the latest pipeline's.
---
---A commit alone does not name a pipeline either. Branches cut from it get
---pipelines of their own on the very same SHA, all newer than the one of the
---branch the commit was pushed to. So a SHA ref that knows its branch
---(`ref.branch`) asks for that branch's pipeline of the commit first, and only
---then for any pipeline of the commit -- which is what finds merge-request
---pipelines (ref `refs/merge-requests/:iid/head`) and tag pipelines.
---@param remote table
---@param ref CicdRef
---@param cb fun(raw: table|nil, err: string|nil)
function M._find_ref_pipeline(remote, ref, cb)
  local pipelines_url = string.format("%s/projects/%s/pipelines", remote.base_url, remote.project_id)
  local commit_sha = commit_of(ref)

  ---@param query table
  ---@param accept fun(raw: table): boolean
  ---@param done fun(raw: table|nil, err: string|nil)
  local function first(query, accept, done)
    query.order_by, query.sort, query.per_page = "id", "desc", 1
    client.request({
      url = pipelines_url,
      method = "get",
      headers = remote.headers,
      query = query,
    }, function(res)
      if not res.ok then return done(nil, res.err or "failed to list pipelines") end
      local list, decode_err = client.decode_json(res.body)
      if not list then return done(nil, decode_err) end
      local raw = type(list) == "table" and list[1] or nil
      if type(raw) == "table" and raw.id and accept(raw) then return done(raw) end
      done(nil)
    end)
  end

  local function any() return true end

  if not commit_sha then
    return first({ ref = ref.value }, any, cb)
  end

  local branch = ref.kind == "sha" and ref.branch or nil
  if not branch or branch == "" then
    return first({ sha = commit_sha }, any, cb)
  end

  first({ sha = commit_sha, ref = branch }, function(raw)
    -- Never trust the narrowing blindly: a pipeline of another ref (or of
    -- another commit of this branch) here would be exactly the mix-up this
    -- lookup exists to avoid.
    local sha = nullable(raw.sha)
    return nullable(raw.ref) == branch
        and (type(sha) ~= "string" or sha:lower() == commit_sha:lower())
  end, function(raw, err)
    if raw or err then return cb(raw, err) end
    first({ sha = commit_sha }, any, cb)
  end)
end

---Internal: latest pipeline matching the ref's branch / sha (see
---`_find_ref_pipeline`), then its jobs.
---@param remote table
---@param ref CicdRef
---@param cb fun(pipeline: table|nil, err: string|nil)
function M._fetch_ref_pipeline(remote, ref, cb)
  M._find_ref_pipeline(remote, ref, function(raw, err)
    if err then return cb(nil, err) end
    if not raw then
      return cb({ id = nil, ref = ref, branch = ref.value, status = "created", jobs = {}, web_url = nil })
    end
    M._fetch_jobs(remote, raw, ref, cb)
  end)
end

---@param remote table
---@param pipeline_id string|number
---@param cb fun(pipeline: table|nil, err: string|nil)
function M.fetch_pipeline(remote, pipeline_id, cb)
  M._fetch_jobs(remote, { id = pipeline_id }, nil, cb)
end

---Internal: GETs /projects/:id/pipelines/:pid/jobs paginated, then returns a
---Pipeline object with normalized jobs.
---@param remote table
---@param pipeline table        raw pipeline from list endpoint (must have id;
---                             may carry .web_url and .ref)
---@param ref table|nil         { kind, value } if invoked from fetch_current_pipeline
---@param cb fun(pipeline: table|nil, err: string|nil)
function M._fetch_jobs(remote, pipeline, ref, cb)
  local url = string.format(
    "%s/projects/%s/pipelines/%s/jobs",
    remote.base_url, remote.project_id, tostring(pipeline.id)
  )
  local page = 1
  local max_pages = 5
  local all = {}

  local function fetch_page()
    client.request({
      url = url,
      method = "get",
      headers = remote.headers,
      query = {
        per_page = 100,
        page = page,
        include_retried = false,
      },
    }, function(res)
      if not res.ok then return cb(nil, res.err or "failed to list jobs") end
      local jobs, derr = client.decode_json(res.body)
      if not jobs then return cb(nil, derr) end
      for _, j in ipairs(jobs) do table.insert(all, j) end

      local next_page = client.get_header(res.headers, "x-next-page")
      if next_page and next_page ~= "" and page < max_pages then
        page = page + 1
        fetch_page()
      else
        -- GitLab's jobs endpoint returns jobs descending by id (latest stage
        -- first). ui/stages.lua derives pipeline order from first-appearance,
        -- so we reverse to oldest-first to recover true pipeline order.
        local normalized = {}
        for i = #all, 1, -1 do table.insert(normalized, normalize_job(all[i])) end
        cb({
          id = pipeline.id,
          ref = ref,
          branch = (ref and ref.value) or pipeline.ref,
          status = normalize_status(pipeline.status),
          jobs = normalized,
          web_url = nullable(pipeline.web_url),
          -- The commit the pipeline actually ran on -- not necessarily the
          -- requested one (an MR's latest pipeline may predate its head).
          sha = nullable(pipeline.sha),
        })
      end
    end)
  end

  fetch_page()
end

---Resolve a browser URL for a ref without fetching jobs.
---  * With `ref.mr_iid` and an MR pipeline → that pipeline's web_url.
---  * If a pipeline exists for the ref → its API-provided web_url.
---  * Otherwise a sensible fallback page (commit page for sha/tag, pipelines
---    list filtered by name for a branch).
---@param remote table
---@param ref CicdRef
---@param cb fun(url: string|nil, err: string|nil)
function M.resolve_web_url(remote, ref, cb)
  if ref.mr_iid then
    return latest_mr_pipeline(remote, ref.mr_iid, function(raw)
      local url = raw and nullable(raw.web_url)
      if url and url ~= "" then return cb(url) end
      M._resolve_ref_web_url(remote, ref, cb)
    end)
  end
  M._resolve_ref_web_url(remote, ref, cb)
end

---Internal: `resolve_web_url` for the ref's branch / sha alone.
---@param remote table
---@param ref CicdRef
---@param cb fun(url: string|nil, err: string|nil)
function M._resolve_ref_web_url(remote, ref, cb)
  local scheme = remote.base_url:match("^(https?)://") or "https"
  local web_base = string.format("%s://%s/%s", scheme, remote.host, remote.path)
  local commit_sha = commit_of(ref)

  -- The same lookup the browser uses, so `:CicdWeb` lands on the pipeline
  -- `:Cicd` shows.
  M._find_ref_pipeline(remote, ref, function(raw)
    local url = raw and nullable(raw.web_url)
    if url and url ~= "" then return cb(url) end
    -- Fallback when no pipeline is found (or the listing failed). For a sha or
    -- tag we link to the commit page (the pipelines list filtered by a tag name
    -- is empty — the pipeline's ref is the triggering branch, not the tag).
    if commit_sha then
      cb(string.format("%s/-/commit/%s", web_base, commit_sha))
    else
      cb(string.format("%s/-/pipelines?ref=%s", web_base, ref.value))
    end
  end)
end

---Fetches the raw trace (log) for a job as plain text.
---@param remote table
---@param job table  normalized job (must have id)
---@param cb fun(text: string|nil, err: string|nil)
function M.fetch_job_log(remote, job, cb)
  if not job or not job.id then
    return cb(nil, "missing job id")
  end
  local url = string.format(
    "%s/projects/%s/jobs/%s/trace",
    remote.base_url, remote.project_id, tostring(job.id)
  )
  client.request({
    url = url,
    method = "get",
    headers = remote.headers,
  }, function(res)
    if res.ok then return cb(res.body or "") end
    cb(nil, res.err or "failed to fetch job log")
  end)
end

---What `run_action` would do to this job, without doing it — lets a UI label
---the key before it is pressed.
---  manual                 → play   (POST .../play)
---  failed | canceled      → retry  (POST .../retry)
---  running | pending | created → cancel (POST .../cancel)
---@param job table  normalized job
---@return "play"|"retry"|"cancel"|nil action, string|nil label
function M.job_action(job)
  local s = job and job.status
  if s == "manual" then return "play", "play" end
  if s == "failed" or s == "canceled" or s == "cancelled" then return "retry", "retry" end
  if s == "running" or s == "pending" or s == "created" then return "cancel", "cancel" end
  return nil
end

---Capability flag: playing a manual job accepts variables (`run_action`'s
---`opts.variables`). Lets a UI say "not supported" before prompting.
M.job_variables = true

---GitLab explains a rejected action in the response body (`message` or
---`error`, a string or a per-field table). The status-derived text alone
---misleads -- e.g. a 403 because the project restricts who may override
---variables reads as "insufficient token scope".
---@param res table  failed result from client.request
---@param fallback string
---@return string
local function action_error(res, fallback)
  local base = res.err or fallback
  local decoded = client.decode_json(res.body)
  if type(decoded) ~= "table" then return base end
  local detail = nullable(decoded.message) or nullable(decoded.error)
  if type(detail) == "table" then
    detail = vim.inspect(detail, { newline = " ", indent = "" })
  end
  if type(detail) ~= "string" or detail == "" then return base end
  return base .. ": " .. detail
end

---Per-status action routing. UI calls this without knowing which endpoint
---applies; the function picks play / retry / cancel based on job state (see
---`job_action`).
---
---`opts.variables` (list of `{ key, value }`, see cicd.variables) is sent with
---a play as `job_variables_attributes`. Only play takes variables -- the REST
---retry endpoint has no such parameter -- so any other action is refused
---rather than run with the variables silently dropped.
---@param remote table
---@param job table  normalized job (must have id + status)
---@param cb fun(ok: boolean, err: string|nil)
---@param opts { variables: { key: string, value: string }[]|nil }|nil
function M.run_action(remote, job, cb, opts)
  if not job or not job.id then
    return cb(false, "missing job id")
  end

  local action = M.job_action(job)
  if not action then
    return cb(false, "job status '" .. tostring(job.status) .. "' is not actionable")
  end

  local variables = (opts and opts.variables) or {}
  local has_variables = #variables > 0
  if has_variables and action ~= "play" then
    return cb(false, "variables can only be set when playing a manual job")
  end

  local url = string.format(
    "%s/projects/%s/jobs/%s/%s",
    remote.base_url, remote.project_id, tostring(job.id), action
  )

  local headers, body = remote.headers, nil
  if has_variables then
    local attributes = {}
    for _, v in ipairs(variables) do
      table.insert(attributes, { key = v.key, value = v.value })
    end
    body = vim.json.encode({ job_variables_attributes = attributes })
    -- A copy: remote.headers is shared by every request of the session.
    headers = vim.tbl_extend("force", {}, remote.headers or {}, {
      ["Content-Type"] = "application/json",
    })
  end

  client.request({
    url = url,
    method = "post",
    headers = headers,
    body = body,
  }, function(res)
    if res.ok then return cb(true) end
    cb(false, action_error(res, "failed to " .. action))
  end)
end

return M
