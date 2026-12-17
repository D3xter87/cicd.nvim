# cicd.nvim

Interactive CI/CD pipeline browser for Neovim. Talks to GitLab and GitHub
through their public REST APIs from a single floating window — no `glab`,
no `gh`, no external Lua HTTP libraries, just system `curl`.

## What it does

- Opens a floating browser for the **current pipeline of the active branch**
  — on GitLab the newest one for your checked-out commit on that branch (the
  one badged "latest"), not one another branch ran on the same commit.
- Lists jobs grouped by stage (GitLab) or workflow (GitHub Actions).
- One-key job actions:
  - `manual` → play
  - `failed` / `canceled` → retry
  - `running` / `pending` → cancel
- **Play a manual job with variables** (GitLab): `v` opens a small editor,
  one `KEY=value` per line. See `:help cicd-job-variables`.
- Live filter, auto-refresh while jobs are running, batch trigger ("act
  every actionable job in the visible stage").
- **Background monitoring**: close the window and keep working — the finish
  notification still arrives, on whatever tab you happen to be on.
- **Status API** for status lines, driven by `User` autocmds so your component
  doesn't have to load the plugin. See [Status line](#status-line).
- Identical UX for both providers — provider is auto-detected from the
  `origin` remote URL.

## Quick example

```vim
:Cicd                  " browse pipeline of current HEAD
:Cicd feature/foo      " browse a specific branch
:Actions               " same thing — alias when you're on GitHub
```

Inside the window:

| Key       | Action                                |
|-----------|---------------------------------------|
| `j`/`k`   | move between jobs in current stage    |
| `h`/`l`   | move between stages                   |
| `gg` / `G`| first / last job                      |
| `/`       | live filter (start typing)            |
| `<CR>`    | act on selected job                   |
| `v`       | play manual job with variables        |
| `a`       | act on every actionable visible job   |
| `r`       | refresh                               |
| `q`       | close                                 |

## Installation

`lazy.nvim`:

```lua
{
  "D3xter87/cicd.nvim",
  cmd = { "Cicd", "Actions" },
  opts = {},
}
```

## Authentication

The plugin looks for a token in this order:

1. `opts.providers.<name>.token` (rarely useful — see configuration).
2. `~/.netrc` (or `%USERPROFILE%\_netrc` on Windows) — host-keyed:
   ```
   machine gitlab.example.com
     login   <ignored>
     password glpat-XXXXXXXXXXXXXXXX
   ```
   For `github.com` use `machine api.github.com` (the API host, not the
   site host).
3. Environment variables `$GITLAB_TOKEN` / `$GITHUB_TOKEN`.

Required scopes:
- **GitLab**: `api` (the plugin needs to play / retry / cancel — `read_api`
  is not enough).
- **GitHub**: `repo` for private repos, `public_repo` for public.

## Configuration

Every key is optional; defaults are sensible.

```lua
require("cicd").setup({
  intervals = {
    single_monitor = 10000,  -- ms; per-job poll while watching one job
    batch_monitor  = 5000,   -- ms; act-all watcher
    auto_refresh   = 5000,   -- ms; poll rate while the window is open
    min            = 3000,
    background_watch = 15000,  -- ms; poll rate after the window closes
    watch_timeout  = 1800000,  -- ms; give up on a pipeline after 30 min
  },
  notify = {
    enabled  = true,   -- master switch
    job      = true,   -- job triggered with <CR> finished
    stage    = true,   -- stage triggered with `a` finished / failed / skipped
    pipeline = true,   -- watched pipeline finished (summary)
    per_job  = false,  -- every job transition in a watched pipeline (noisy)
    actions  = true,   -- "opened <url>" confirmations
    errors   = true,   -- API / auth / action failures
  },
  status = {
    enabled     = true,
    success_ttl = 15000,  -- ms a success badge lingers; failures wait for you
  },
  providers = {
    -- explicit token override (useful for scripted setups / tests)
    -- gitlab = { token = vim.env.MY_GITLAB_TOKEN },
  },
  host_providers = {
    -- override provider when hostname doesn't match the heuristics
    -- ["ci.internal"]      = "gitlab",
    -- ["ghes.example.com"] = "github",
  },
  host_schemes = {
    -- override the API URL scheme per host (e.g. SSH remote, HTTP-only API)
    -- ["gitlab.intranet"] = "http",
  },
  host_bases = {
    -- full base URL override; useful for GitHub Enterprise
    -- ["ghes.example.com"] = "https://ghes.example.com/api/v3",
  },
  -- What `:Cicd` with no argument targets; nil = current HEAD.
  -- function() -> { branch?, tag?, commit_sha?, mr_iid?, root?, label? } | nil
  default_target = nil,
})
```

`default_target` lets another plugin decide what "here" means — e.g. return
the branch, head commit and MR number of a code review open in the current
tab, and `:Cicd` / `:CicdWeb` show that review's pipeline. See
`:help cicd-default-target`.

## Lua API

`require("cicd.api")` gives other plugins pipeline data and job actions
without the floating window: `fetch(opts, cb)`, `run(opts, job, cb)`,
`log(opts, job)`, `open(opts)`, `web(opts)`. `opts` is the same table
`:Cicd` resolves (`branch` / `tag` / `commit_sha` / `mr_iid` / `root` /
`label`). `run` takes an optional fourth argument
`{ variables = { KEY = "value" } }` to play a GitLab manual job with
variables. See `:help cicd-api`.

## Status line

The plugin keeps one aggregate status entry per repository and emits `User`
autocmds when it changes, so a status line component never has to poll — and
never has to `require` the plugin, which keeps lazy-loading on `cmd` intact.

```lua
local M = { entries = {} }
-- Nerd Font (FontAwesome) cogs / check / times / warning, as escapes so the
-- Private Use Area glyphs survive copy-paste.
local ICON = {
  running  = "\u{f085}", success  = "\u{f00c}",
  failed   = "\u{f00d}", canceled = "\u{f071}",
}

vim.api.nvim_create_autocmd("User", {
  pattern = "CicdStatusChanged",           -- data = { root, entry }
  callback = function(ev)
    M.entries[ev.data.root] = ev.data.entry  -- entry == nil means "cleared"
    pcall(require("lualine").refresh)
  end,
})

function M.component()
  local out = {}
  for _, e in pairs(M.entries) do
    -- Counter in every state: passed jobs over jobs in the run, so a clean run
    -- ends at `n/n` and a failing one stops short.
    out[#out + 1] = string.format("%s %d/%d", ICON[e.state], e.succeeded, e.total)
  end
  return table.concat(out, " ")
end
```

An entry looks like `{ state, root, repo, provider, ref, running, succeeded,
failed, total, url, updated_at }` with `state` one of `running` / `success` /
`failed` / `canceled`. `CicdPipelineFinished` fires additionally on completion.

`total` counts only the jobs taking part in the run — running, queued (`created`
jobs start by themselves once their dependencies finish), and already finished.
`manual` jobs wait for a human indefinitely and `skipped` ones never execute, so
neither is counted: a stage with one running job among 65 manual ones has a
total of 1, not 66.

`succeeded` counts only the jobs that passed, so `succeeded/total` is honest
progress. Failed and canceled jobs are finished but not done — a run of four
ending in one failure reads `3/4` and stays there, never `4/4`.

Success and cancellation badges expire after `status.success_ttl`; failures
stay until acknowledged, and looking at the pipeline *is* the acknowledgement —
`:Cicd` clears the badge when the float opens, `:CicdWeb` when the page opens
in your browser. No dismiss command needed (`require("cicd").status().clear(root)`
is there for scripted use).

Pairing this with `notify = { job = false, stage = false, pipeline = false }`
gives you the outcome at a glance and no toasts — while `errors` stays on, so
a bad token or an unreachable host still speaks up.

## Provider detection

The `origin` remote URL is parsed into `{ host, path, scheme }` and the
provider is picked by:

1. `cfg.host_providers[host]` if set.
2. `host == "github.com"` or `host` matches `^ghes%.` → `github`.
3. `host` starts with `gitlab.` or contains `gitlab` → `gitlab`.
4. Fallback → `gitlab`.

For self-hosted forges with unusual hostnames, set `host_providers` /
`host_bases` accordingly.

## Help

After installation:

```vim
:help cicd
```

## License

MIT — see [LICENSE](./LICENSE).
