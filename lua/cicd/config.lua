local M = {}

local defaults = {
  intervals = {
    single_monitor = 10000,
    batch_monitor = 5000,
    auto_refresh = 5000,
    log_refresh = 3000,
    min = 3000,
    -- Poll interval used by the background pipeline watcher once the browser
    -- window is closed. Slower than auto_refresh because nobody is looking at
    -- the result — it only needs to be fast enough for a timely notification.
    background_watch = 15000,
    -- Hard ceiling on how long any watcher/monitor keeps polling. Guards
    -- against a pipeline that never reaches a terminal status (stuck runner,
    -- deleted job) leaving a timer running for the rest of the session.
    watch_timeout = 1800000,
  },
  -- Per-category notification switches. Everything defaults to on; set a
  -- category to false to silence it — useful when a statusline indicator fed
  -- by |cicd-status| already conveys the outcome. See |cicd-notify|.
  notify = {
    enabled = true,   -- master switch; false silences every category
    job = true,       -- a job triggered with <CR> reached a terminal status
    stage = true,     -- a stage triggered with 'a' finished / failed / skipped
    pipeline = true,  -- watched pipeline finished (summary)
    per_job = false,  -- every job transition in a watched pipeline (noisy)
    actions = true,   -- action confirmations ("opened <url>")
    errors = true,    -- API / auth / action failures
  },
  status = {
    enabled = true,
    -- How long a success/canceled badge stays before clearing itself. Failed
    -- badges never expire — they clear on acknowledgement (opening `:Cicd`
    -- for that repo, or `require("cicd.status").clear()`).
    success_ttl = 15000,
  },
  providers = {
    -- gitlab = { token = "glpat-..." }, -- optional explicit override for testing
    -- github = { token = "ghp-..." },
  },
  host_providers = {
    -- ["gitlab.internal.corp"] = "gitlab",
    -- ["ghes.corp"] = "github",
  },
  host_schemes = {
    -- Override the API URL scheme per host. By default the scheme is taken
    -- from the http(s):// prefix of `git remote get-url origin`; SSH/scp
    -- remotes default to https. Set this when your remote is SSH but the
    -- API only listens on http (or vice-versa).
    -- ["gitlab.internal.example.com"] = "http",
  },
  host_bases = {
    -- Full base URL override (wins over scheme + default path). Use for
    -- non-standard API roots, e.g. GitHub Enterprise:
    -- ["ghes.corp"] = "https://ghes.corp/api/v3",
  },
  -- Target used when `:Cicd` / `:CicdWeb` / `cicd.api` get no ref at all.
  -- nil = current HEAD of the cwd repository. A function returns the same
  -- opts table `open_pipeline_browser` takes (`branch`, `tag`, `commit_sha`,
  -- `mr_iid`, `root`, `label`), or nil to keep the HEAD default. Lets another
  -- plugin decide what "here" means, e.g. the branch of a code review open in
  -- the current tab. See |cicd-default-target|.
  default_target = nil,
  debug = false,
}

local options = vim.deepcopy(defaults)

function M.setup(opts)
  options = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
end

function M.get()
  return options
end

return M
